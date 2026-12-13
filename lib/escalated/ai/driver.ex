defmodule Escalated.Ai.Driver do
  @moduledoc """
  A provider wire format, and the parts both drivers share: the HTTP call,
  the timeout and connection messages, the provider's error text with the key
  removed, and remembering models that refuse a `temperature`.

  Drivers raise `Escalated.Ai.ProviderError`; nothing else escapes them.
  """
  alias Escalated.Ai.{Http, ProviderError, Settings}
  alias Escalated.Schemas.AiConnection

  @doc "One completion: a system prompt and one user message, no tools."
  @callback complete(
              AiConnection.t(),
              system :: String.t(),
              user :: String.t(),
              max_tokens :: pos_integer(),
              temperature :: float()
            ) :: Escalated.Ai.Result.t()

  @doc "The model ids the provider lists, sorted."
  @callback models(AiConnection.t()) :: [String.t()]

  @temperature_ttl_seconds 24 * 60 * 60

  @doc "The driver module for a connection."
  def for(%AiConnection{driver: "anthropic"}), do: Escalated.Ai.Drivers.Anthropic
  def for(%AiConnection{}), do: Escalated.Ai.Drivers.OpenAiCompatible

  @doc """
  Sends a request with the driver's headers. Returns `%{status, body, json}`;
  raises a ProviderError when the provider cannot be reached or times out.
  """
  def send(%AiConnection{} = connection, method, url, headers, body \\ nil) do
    headers = [{"accept", "application/json"} | headers]
    encoded = if body, do: Jason.encode!(body)

    case Http.request(method, url, headers, encoded) do
      {:ok, %{status: status, body: raw}} ->
        %{status: status, body: raw || "", json: decode(raw)}

      {:error, :response_too_large} ->
        raise ProviderError, message: "The provider response exceeded the size limit."

      {:error, reason} ->
        message =
          if timeout?(reason),
            do: "The provider did not answer within #{Settings.config(:timeout)} seconds.",
            else: "Could not connect to the provider: " <> describe(reason)

        raise ProviderError, message: clean(connection, message)
    end
  end

  @doc "A failure for a response that was not a success."
  def failure(%AiConnection{} = connection, %{status: status} = response) do
    %ProviderError{message: error_message(connection, response), status: status}
  end

  @doc "Whether the status is a 2xx."
  def success?(%{status: status}), do: status >= 200 and status < 300

  @doc "The provider's own error text, or a plain description of the status."
  def error_message(connection, %{status: status, json: json}) do
    first =
      case json do
        [%{} = first | _] -> first
        %{} = map -> map
        _ -> %{}
      end

    candidates = [
      get_in_safe(first, ["error", "message"]),
      Map.get(first, "error"),
      Map.get(first, "message"),
      Map.get(first, "detail"),
      get_in_safe(first, ["detail", 0, "msg"])
    ]

    case Enum.find(candidates, &(is_binary(&1) and String.trim(&1) != "")) do
      nil -> status_message(status)
      text -> clean(connection, "The provider answered #{status}: " <> String.trim(text))
    end
  end

  defp status_message(status) when status in [401, 403],
    do: "The provider refused the API key (#{status})."

  defp status_message(404),
    do: "The provider answered 404. Check the base URL and the model name."

  defp status_message(429),
    do: "The provider is rate limiting this key (429). Try again shortly."

  defp status_message(status), do: "The provider answered #{status}."

  @doc "Shortens provider text and makes sure the key can never be echoed back."
  def clean(%AiConnection{api_key: key}, message) do
    message =
      if is_binary(key) and key != "",
        do: String.replace(message, key, "[api key]"),
        else: message

    message = String.replace(message, ~r/\s+/u, " ")

    if String.length(message) > 300,
      do: String.slice(message, 0, 300) <> "...",
      else: message
  end

  @doc """
  Whether a 400 says the model refuses `temperature` (reasoning models, the
  newest Claude models).
  """
  def refuses_temperature?(%{status: 400, body: body}),
    do: String.contains?(String.downcase(body), "temperature")

  def refuses_temperature?(_response), do: false

  @doc """
  Whether this connection's model refused a temperature in the last day. Kept
  in `:persistent_term` (node-local); it is written once per model a day.
  """
  def temperature_unsupported?(connection) do
    case :persistent_term.get(temperature_key(connection), nil) do
      expires when is_integer(expires) -> expires > System.system_time(:second)
      _ -> false
    end
  end

  @doc "Remembers for a day that this connection's model refuses a temperature."
  def remember_temperature_unsupported(connection) do
    :persistent_term.put(
      temperature_key(connection),
      System.system_time(:second) + @temperature_ttl_seconds
    )
  end

  @doc "Forgets every remembered model (tests)."
  def forget_temperature_refusals do
    for {{__MODULE__, :no_temperature, _} = key, _} <- :persistent_term.get() do
      :persistent_term.erase(key)
    end

    :ok
  end

  defp temperature_key(%AiConnection{driver: driver, base_url: base_url, model: model}) do
    hash =
      :crypto.hash(:sha, "#{driver}|#{base_url}|#{model}") |> Base.encode16(case: :lower)

    {__MODULE__, :no_temperature, hash}
  end

  @doc "Model ids from a provider's list, unique and sorted case-insensitively."
  def model_ids(data) when is_list(data) do
    data
    |> Enum.map(fn
      %{"id" => id} when is_binary(id) and id != "" -> id
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort_by(&{String.downcase(&1), &1})
  end

  def model_ids(_data), do: []

  @doc "An integer from a usage field, or nil."
  def int(value) when is_integer(value), do: value
  def int(value) when is_float(value), do: trunc(value)
  def int(_value), do: nil

  @doc "The host of a URL, lower case."
  def host(url) do
    case URI.parse(to_string(url)) do
      %URI{host: host} when is_binary(host) -> String.downcase(host)
      _ -> ""
    end
  end

  defp decode(raw) when is_binary(raw) and raw != "" do
    case Jason.decode(raw) do
      {:ok, json} -> json
      _ -> nil
    end
  end

  defp decode(_raw), do: nil

  defp get_in_safe(value, []), do: value

  defp get_in_safe(%{} = map, [key | rest]) when is_binary(key),
    do: get_in_safe(Map.get(map, key), rest)

  defp get_in_safe([_ | _] = list, [index | rest]) when is_integer(index),
    do: get_in_safe(Enum.at(list, index), rest)

  defp get_in_safe(_value, _path), do: nil

  defp timeout?(reason), do: reason |> inspect() |> String.contains?("timeout")

  defp describe({:failed_connect, details}) when is_list(details) do
    case List.keyfind(details, :inet, 0) do
      {:inet, _, reason} -> to_string_safe(reason)
      _ -> inspect(details)
    end
  end

  defp describe(reason), do: to_string_safe(reason)

  defp to_string_safe(reason) when is_binary(reason), do: reason
  defp to_string_safe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp to_string_safe(reason), do: inspect(reason)
end
