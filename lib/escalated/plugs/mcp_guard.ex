defmodule Escalated.Plugs.McpGuard do
  @moduledoc """
  Runs first on the MCP endpoint (docs/mcp.md):

    * 404 while the admin has not turned the MCP server on, so an install that
      never enables it has no endpoint that answers;
    * 403 for a browser `Origin` that is neither the request's own nor listed
      in `config :escalated, mcp: [allowed_origins: [...]]` (the transport's
      DNS rebinding rule). Desktop and command-line clients send no Origin;
    * a 401 from the token check gets `WWW-Authenticate: Bearer realm="escalated"`.
  """
  import Plug.Conn
  @behaviour Plug

  alias Escalated.Mcp.Settings

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    cond do
      not Settings.enabled?() ->
        conn |> put_status(404) |> Phoenix.Controller.json(%{error: "Not found"}) |> halt()

      not origin_allowed?(conn) ->
        conn
        |> put_status(403)
        |> Phoenix.Controller.json(%{error: "This origin may not use the MCP endpoint."})
        |> halt()

      true ->
        register_before_send(conn, &challenge/1)
    end
  end

  defp challenge(%Plug.Conn{status: 401} = conn) do
    if get_resp_header(conn, "www-authenticate") == [],
      do: put_resp_header(conn, "www-authenticate", ~s(Bearer realm="escalated")),
      else: conn
  end

  defp challenge(conn), do: conn

  defp origin_allowed?(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        true

      [origin | _] ->
        origin = origin |> String.trim() |> String.trim_trailing("/") |> String.downcase()

        [Settings.origin(conn) | Settings.allowed_origins()]
        |> Enum.map(&normalise/1)
        |> Enum.member?(origin)
    end
  end

  defp normalise(candidate) when is_binary(candidate) do
    case URI.parse(String.trim(candidate)) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        base = String.downcase("#{scheme}://#{host}")
        if port && port != URI.default_port(scheme), do: "#{base}:#{port}", else: base

      _ ->
        nil
    end
  end

  defp normalise(_candidate), do: nil
end
