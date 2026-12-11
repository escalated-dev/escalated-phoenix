defmodule Escalated.Ai.Drivers.Anthropic do
  @moduledoc """
  Anthropic's native Messages API (https://api.anthropic.com, version
  2023-06-01). A base URL with or without the trailing /v1 both work. Only
  `text` blocks of the answer are used.
  """
  @behaviour Escalated.Ai.Driver

  alias Escalated.Ai.{Driver, ProviderError, Result}

  @version "2023-06-01"
  @default_base_url "https://api.anthropic.com"

  @impl true
  def complete(connection, system, user, max_tokens, temperature) do
    attempt(connection, url(connection, "messages"), %{
      system: system,
      user: user,
      max_tokens: max_tokens,
      temperature: temperature,
      with_temperature: not Driver.temperature_unsupported?(connection),
      tries: 0
    })
  end

  defp attempt(connection, url, %{tries: tries} = state) do
    body =
      %{
        "model" => connection.model,
        "max_tokens" => state.max_tokens,
        "system" => state.system,
        "messages" => [%{"role" => "user", "content" => state.user}]
      }
      |> then(
        &if state.with_temperature, do: Map.put(&1, "temperature", state.temperature), else: &1
      )

    response = Driver.send(connection, :post, url, headers(connection), body)
    state = %{state | tries: tries + 1}

    cond do
      Driver.success?(response) ->
        result(response.json)

      state.with_temperature and Driver.refuses_temperature?(response) ->
        Driver.remember_temperature_unsupported(connection)
        attempt(connection, url, %{state | with_temperature: false})

      true ->
        raise Driver.failure(connection, response)
    end
  end

  @impl true
  def models(connection) do
    response =
      Driver.send(
        connection,
        :get,
        url(connection, "models") <> "?limit=1000",
        headers(connection)
      )

    unless Driver.success?(response), do: raise(Driver.failure(connection, response))

    case response.json do
      %{"data" => data} -> Driver.model_ids(data)
      _ -> []
    end
  end

  @doc false
  def headers(connection) do
    key = connection.api_key
    version = [{"anthropic-version", @version}]

    if is_binary(key) and key != "", do: version ++ [{"x-api-key", key}], else: version
  end

  defp result(json) do
    json = if is_map(json), do: json, else: %{}

    # Thinking blocks and any other non-text blocks are skipped.
    text =
      json
      |> Map.get("content", [])
      |> List.wrap()
      |> Enum.filter(&match?(%{"type" => "text"}, &1))
      |> Enum.map_join("", &to_string(&1["text"] || ""))
      |> String.trim()

    if text == "", do: raise(ProviderError, message: empty_message(json["stop_reason"]))

    usage = if is_map(json["usage"]), do: json["usage"], else: %{}

    %Result{
      text: text,
      input_tokens: Driver.int(usage["input_tokens"]),
      output_tokens: Driver.int(usage["output_tokens"]),
      model: if(is_binary(json["model"]), do: json["model"])
    }
  end

  defp empty_message("refusal"), do: "The model declined to answer this request."

  defp empty_message("max_tokens"),
    do:
      "The model used up the output token limit before answering. " <>
        ~s(Raise "Max output tokens" in AI assist settings.)

  defp empty_message(_stop_reason), do: "The provider returned an empty answer."

  defp url(connection, path) do
    base =
      case connection.base_url do
        url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
        _ -> @default_base_url
      end

    base = if String.ends_with?(base, "/v1"), do: base, else: base <> "/v1"
    base <> "/" <> path
  end
end
