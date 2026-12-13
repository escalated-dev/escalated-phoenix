defmodule Escalated.Ai.Http do
  @moduledoc """
  Streams at most 8 MiB from a provider using Finch. HTTPS verifies the peer
  certificate. Connecting times out after 10 seconds and the answer uses
  `config :escalated, ai: [timeout: 60]` seconds. Redirects are returned to the caller.

  Hosts and tests can swap the client with `config :escalated,
  :ai_http_client`: a 4-arity function or `{module, function}` called with
  `(method, url, headers, body)`, where `body` is the JSON string or nil, and
  returning `{:ok, %{status: integer, body: binary}}` or `{:error, reason}`.
  """

  @max_bytes 8 * 1024 * 1024

  @doc "Sends one request. `headers` is a list of `{name, value}` strings."
  def request(method, url, headers, body) do
    result =
      case Escalated.config(:ai_http_client) do
        nil -> stream(method, url, headers, body)
        fun when is_function(fun, 4) -> fun.(method, url, headers, body)
        {mod, fun} -> apply(mod, fun, [method, url, headers, body])
      end

    case result do
      {:ok, %{body: answer}} when byte_size(answer) > @max_bytes -> {:error, :response_too_large}
      other -> other
    end
  end

  defp stream(method, url, headers, body) do
    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers
    request = Finch.build(method, url, headers, body)
    timeout = Escalated.Ai.Settings.config(:timeout) * 1000
    opts = [request_timeout: timeout, receive_timeout: timeout, pool_timeout: timeout]

    case Finch.stream_while(request, Escalated.Ai.Finch, {nil, 0, []}, &collect/2, opts) do
      {:ok, :response_too_large} ->
        {:error, :response_too_large}

      {:ok, {status, _bytes, chunks}} ->
        {:ok, %{status: status, body: chunks |> Enum.reverse() |> IO.iodata_to_binary()}}

      {:error, reason, _partial_response} ->
        {:error, reason}
    end
  rescue
    # Finch raises on a pool checkout timeout or an invalid request URI.
    error in [RuntimeError, ArgumentError] -> {:error, Exception.message(error)}
  end

  defp collect({:status, status}, {_previous, bytes, chunks}),
    do: {:cont, {status, bytes, chunks}}

  defp collect({:data, chunk}, {status, bytes, chunks}) do
    size = bytes + byte_size(chunk)

    if size > @max_bytes,
      do: {:halt, :response_too_large},
      else: {:cont, {status, size, [chunk | chunks]}}
  end

  defp collect(_headers_or_trailers, acc), do: {:cont, acc}
end
