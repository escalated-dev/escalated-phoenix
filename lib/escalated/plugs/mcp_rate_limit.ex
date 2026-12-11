defmodule Escalated.Plugs.McpRateLimit do
  @moduledoc """
  Throttles the MCP endpoint per API token: 60 requests a minute by default,
  answering 429 with `Retry-After` beyond that. Override with

      config :escalated, mcp_rate_limit: %{max_requests: 60, window_ms: 60_000}

  Uses `Escalated.RateLimiter` (or the host's `:rate_limit_backend`). Runs after
  `Escalated.Plugs.McpAuthenticate`, so the token is known.
  """
  @behaviour Plug

  alias Escalated.Plugs.PublicRateLimit

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    config = PublicRateLimit.config(:mcp_rate_limit, %{max_requests: 60, window_ms: 60_000})

    if PublicRateLimit.valid_config?(config) do
      PublicRateLimit.enforce(conn, [{:mcp, key(conn), config.max_requests, config.window_ms}])
    else
      PublicRateLimit.unavailable(conn)
    end
  end

  # The token's digest, not its id: ids can be reused once a token is deleted.
  defp key(conn) do
    case conn.assigns[:escalated_api_token] do
      %{token: digest} when is_binary(digest) -> {:token, digest}
      _ -> {:ip, Escalated.RateLimiter.client_key(conn.remote_ip)}
    end
  end
end
