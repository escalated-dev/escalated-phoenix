defmodule Escalated.Ai.Drivers.OpenAiCompatible do
  @moduledoc """
  The OpenAI Chat Completions wire format at any base URL: OpenAI, OpenRouter,
  Gemini's OpenAI endpoint, Mistral, Groq, DeepSeek, xAI, Azure OpenAI, and
  local servers (Ollama, LM Studio) that need no key.

  The token limit goes as `max_completion_tokens` to api.openai.com and
  `max_tokens` elsewhere; a server that rejects one gets the other once. A
  model that rejects `temperature` is asked again without it, once, and
  remembered for a day.
  """
  @behaviour Escalated.Ai.Driver

  alias Escalated.Ai.{Driver, ProviderError, Result}

  @impl true
  def complete(connection, system, user, max_tokens, temperature) do
    url = url(connection, "chat/completions")
    tokens = if openai?(connection), do: "max_completion_tokens", else: "max_tokens"

    attempt(connection, url, %{
      system: system,
      user: user,
      max_tokens: max_tokens,
      temperature: temperature,
      tokens: tokens,
      with_temperature: not Driver.temperature_unsupported?(connection),
      swapped: false,
      tries: 0
    })
  end

  # At most one retry for each parameter a model may refuse.
  defp attempt(connection, url, %{tries: tries} = state) do
    body =
      %{
        "model" => connection.model,
        "messages" => [
          %{"role" => "system", "content" => state.system},
          %{"role" => "user", "content" => state.user}
        ],
        state.tokens => state.max_tokens
      }
      |> then(
        &if state.with_temperature, do: Map.put(&1, "temperature", state.temperature), else: &1
      )

    response = Driver.send(connection, :post, url, headers(connection), body)
    state = %{state | tries: tries + 1}

    cond do
      Driver.success?(response) ->
        result(connection, response.json)

      state.with_temperature and Driver.refuses_temperature?(response) ->
        Driver.remember_temperature_unsupported(connection)
        attempt(connection, url, %{state | with_temperature: false})

      not state.swapped and response.status == 400 and
          String.contains?(response.body, "max_completion_tokens") ->
        attempt(connection, url, %{state | tokens: other(state.tokens), swapped: true})

      true ->
        raise Driver.failure(connection, response)
    end
  end

  defp other("max_tokens"), do: "max_completion_tokens"
  defp other(_), do: "max_tokens"

  @impl true
  def models(connection) do
    response = Driver.send(connection, :get, url(connection, "models"), headers(connection))

    unless Driver.success?(response), do: raise(Driver.failure(connection, response))

    case response.json do
      %{"data" => data} -> Driver.model_ids(data)
      %{"models" => data} -> Driver.model_ids(data)
      _ -> []
    end
  end

  @doc false
  def headers(connection) do
    key = connection.api_key
    host = Driver.host(connection.base_url)

    auth =
      if is_binary(key) and key != "" do
        # Azure OpenAI authenticates with api-key instead.
        [{"authorization", "Bearer " <> key}] ++
          if String.contains?(host, ".openai.azure.com"), do: [{"api-key", key}], else: []
      else
        []
      end

    # OpenRouter attributes requests to the app that sends them.
    attribution =
      if host == "openrouter.ai" do
        referer =
          case Escalated.config(:app_url) do
            url when is_binary(url) and url != "" -> [{"http-referer", url}]
            _ -> []
          end

        referer ++ [{"x-title", app_name()}]
      else
        []
      end

    auth ++ attribution
  end

  defp app_name do
    case Escalated.config(:app_name) do
      name when is_binary(name) and name != "" -> name
      _ -> "Escalated"
    end
  end

  defp result(connection, json) do
    message = get_in_list(json, ["choices", 0, "message"])
    text = message |> content() |> String.trim()

    if text == "", do: raise(ProviderError, message: empty_message(connection, json, message))

    %Result{
      text: text,
      input_tokens: Driver.int(get_in_list(json, ["usage", "prompt_tokens"])),
      output_tokens: Driver.int(get_in_list(json, ["usage", "completion_tokens"])),
      model: if(is_map(json) and is_binary(json["model"]), do: json["model"])
    }
  end

  defp content(%{"content" => parts}) when is_list(parts),
    do: Enum.map_join(parts, "", &part_text/1)

  defp content(%{"content" => content}) when is_binary(content), do: content
  defp content(_message), do: ""

  # Why an answer came back without text.
  defp empty_message(connection, json, message) do
    refusal = if is_map(message), do: message["refusal"]

    cond do
      is_binary(refusal) and refusal != "" ->
        Driver.clean(connection, "The model declined: " <> refusal)

      get_in_list(json, ["choices", 0, "finish_reason"]) == "length" ->
        "The model used up the output token limit before answering. " <>
          ~s(Raise "Max output tokens" in AI assist settings.)

      true ->
        "The provider returned an empty answer."
    end
  end

  defp part_text(%{"text" => text}) when is_binary(text), do: text
  defp part_text(text) when is_binary(text), do: text
  defp part_text(_), do: ""

  defp get_in_list(value, []), do: value
  defp get_in_list(%{} = map, [key | rest]) when is_binary(key), do: get_in_list(map[key], rest)

  defp get_in_list(list, [index | rest]) when is_list(list) and is_integer(index),
    do: get_in_list(Enum.at(list, index), rest)

  defp get_in_list(_value, _path), do: nil

  defp url(connection, path), do: String.trim_trailing(connection.base_url, "/") <> "/" <> path

  defp openai?(connection), do: Driver.host(connection.base_url) == "api.openai.com"
end
