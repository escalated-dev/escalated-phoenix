defmodule Escalated.Mcp.Settings do
  @moduledoc """
  The MCP server's admin settings (Admin > Settings > MCP server, docs/mcp.md),
  read from the settings store (`Escalated.Services.SettingsService`, stored
  as `"1"` / `"0"`) with the host's configuration as the fallback until an
  admin saves them:

      config :escalated,
        mcp: [
          enabled: false,
          allow_customer_replies: false,
          allow_ticket_updates: true,
          # Extra browser origins (scheme://host[:port]) allowed to call the
          # endpoint. Requests without an Origin header (desktop and
          # command-line clients) and from the request's own origin always are.
          allowed_origins: [],
          # The endpoint URL shown to agents. Defaults to the request's own
          # scheme, host and port plus the route prefix; set it when a proxy
          # in front of the app changes them.
          endpoint_url: nil
        ]

  Every setting is off-safe: an install that cannot read the settings table
  (not migrated yet) gets the configured values.
  """

  alias Escalated.Services.SettingsService

  @enabled "mcp_enabled"
  @allow_customer_replies "mcp_allow_customer_replies"
  @allow_ticket_updates "mcp_allow_ticket_updates"

  @defaults %{
    @enabled => {:enabled, false},
    @allow_customer_replies => {:allow_customer_replies, false},
    @allow_ticket_updates => {:allow_ticket_updates, true}
  }

  @doc "The setting keys, in the order the admin page shows them."
  def keys, do: [@enabled, @allow_customer_replies, @allow_ticket_updates]

  @doc "The kind (`api_tokens.kind`) of tokens made on the connect page."
  def token_kind, do: "mcp"

  @doc "The prefix of the names of those tokens."
  def token_name_prefix, do: "MCP: "

  def enabled?, do: get(@enabled)
  def allow_customer_replies?, do: get(@allow_customer_replies)
  def allow_ticket_updates?, do: get(@allow_ticket_updates)

  @doc "Every setting, as booleans."
  def all, do: Map.new(keys(), &{&1, get(&1)})

  @doc "Saves the settings (each a boolean)."
  def save(values) when is_map(values) do
    Enum.each(values, fn {key, value}
                         when key in [@enabled, @allow_customer_replies, @allow_ticket_updates] ->
      {:ok, _} = SettingsService.set(key, if(value, do: "1", else: "0"), "mcp")
    end)
  end

  @doc "The configured `allowed_origins`."
  def allowed_origins, do: config() |> Keyword.get(:allowed_origins, []) |> List.wrap()

  @doc """
  The endpoint URL an MCP client connects to: `endpoint_url` from the
  configuration, else the request's origin plus `{route_prefix}/api/v1/mcp`.
  """
  def endpoint_url(conn) do
    case Keyword.get(config(), :endpoint_url) do
      url when is_binary(url) and url != "" ->
        url

      _ ->
        origin(conn) <> Escalated.Controllers.TicketDesk.prefix() <> "/api/v1/mcp"
    end
  end

  @doc """
  The origin links in tool results (the agent panel, the knowledge base) use:
  the configured `endpoint_url`'s when one is set, else the request's.
  """
  def base_url(conn) do
    with url when is_binary(url) and url != "" <- Keyword.get(config(), :endpoint_url),
         %URI{scheme: scheme, host: host, port: port} when is_binary(host) <- URI.parse(url) do
      origin(%{scheme: scheme, host: host, port: port})
    else
      _ -> origin(conn)
    end
  end

  @doc "`scheme://host[:port]` of the request (the port only when not the default)."
  def origin(%{scheme: scheme, host: host, port: port}) do
    scheme = to_string(scheme)

    if port == URI.default_port(scheme),
      do: "#{scheme}://#{host}",
      else: "#{scheme}://#{host}:#{port}"
  end

  defp get(key) do
    {config_key, default} = Map.fetch!(@defaults, key)
    fallback = boolean(Keyword.get(config(), config_key), default)

    case stored(key) do
      nil -> fallback
      value -> boolean(value, fallback)
    end
  end

  defp stored(key) do
    SettingsService.get(key)
  rescue
    # The settings table may not exist yet.
    _ -> nil
  end

  defp config do
    case Escalated.config(:mcp, []) do
      config when is_list(config) -> config
      config when is_map(config) -> Map.to_list(config)
      _ -> []
    end
  end

  @doc false
  def boolean(value, _default) when value in [true, "true", "1", 1, "on", "yes"], do: true
  def boolean(value, _default) when value in [false, "false", "0", 0, "off", "no"], do: false
  def boolean(_value, default), do: default
end
