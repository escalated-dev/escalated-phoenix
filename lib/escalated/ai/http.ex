defmodule Escalated.Ai.Http do
  @moduledoc """
  The HTTP call AI assist makes to a provider: Erlang's `:httpc` (no HTTP
  library), the peer certificate verified for https, a 10-second connect
  timeout, `config :escalated, ai: [timeout: 60]` seconds for the answer, and
  no redirects followed.

  Hosts and tests can swap the client with `config :escalated,
  :ai_http_client`: a 4-arity function or `{module, function}` called with
  `(method, url, headers, body)`, where `body` is the JSON string or nil, and
  returning `{:ok, %{status: integer, body: binary}}` or `{:error, reason}`.
  """

  @connect_timeout_ms 10_000

  @doc "Sends one request. `headers` is a list of `{name, value}` strings."
  def request(method, url, headers, body) do
    case Escalated.config(:ai_http_client) do
      nil -> httpc(method, url, headers, body)
      fun when is_function(fun, 4) -> fun.(method, url, headers, body)
      {mod, fun} -> apply(mod, fun, [method, url, headers, body])
    end
  end

  defp httpc(method, url, headers, body) do
    _ = :application.ensure_all_started(:inets)
    _ = :application.ensure_all_started(:ssl)

    charlist_headers = Enum.map(headers, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)

    request =
      case body do
        nil -> {to_charlist(url), charlist_headers}
        body -> {to_charlist(url), charlist_headers, ~c"application/json", body}
      end

    timeout = Escalated.Ai.Settings.config(:timeout) * 1000

    http_opts =
      [timeout: timeout, connect_timeout: @connect_timeout_ms, autoredirect: false] ++ ssl(url)

    case :httpc.request(method, request, http_opts, body_format: :binary) do
      {:ok, {{_version, status, _reason}, _headers, resp_body}} ->
        {:ok, %{status: status, body: to_string(resp_body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ssl(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) ->
        [
          ssl:
            :httpc.ssl_verify_host_options(true) ++
              [server_name_indication: to_charlist(host)]
        ]

      _ ->
        []
    end
  end
end
