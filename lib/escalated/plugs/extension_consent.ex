defmodule Escalated.Plugs.ExtensionConsent do
  @moduledoc false
  import Plug.Conn
  alias Escalated.Mcp.Settings
  alias Escalated.Plugs.ApiAuthenticate

  def init(opts), do: opts

  def call(conn, _) do
    conn =
      conn
      |> put_resp_header("x-frame-options", "DENY")
      |> put_resp_header("content-security-policy", "frame-ancestors 'none'")
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("referrer-policy", "no-referrer")

    cond do
      not ApiAuthenticate.tokens_enabled?() ->
        reject(conn, 404)

      invalid_redirect?(conn) ->
        reject(conn, 400)

      conn.method == "GET" and is_nil(conn.assigns[:current_user]) ->
        path =
          conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

        conn
        |> put_resp_header("location", "/login?return_to=" <> URI.encode_www_form(path))
        |> send_resp(302, "")
        |> halt()

      conn.method == "GET" ->
        csrf = Plug.CSRFProtection.get_csrf_token()

        conn
        |> put_session(:extension_csrf, Plug.CSRFProtection.dump_state())
        |> put_resp_cookie("XSRF-TOKEN", csrf,
          http_only: false,
          same_site: "Lax",
          secure: conn.scheme == :https
        )

      valid_csrf?(conn) ->
        conn

      true ->
        reject(conn, 403)
    end
  end

  defp invalid_redirect?(conn) do
    if conn.method == "DELETE" or List.last(conn.path_info) == "browser-extensions" do
      false
    else
      fields = if conn.method == "GET", do: conn.query_params, else: conn.body_params
      uri = fields["redirect_uri"]
      not (is_binary(uri) and Regex.match?(~r|\Ahttps://[a-p]{32}\.chromiumapp\.org/\z|, uri))
    end
  end

  defp valid_csrf?(conn) do
    token = get_session(conn, :extension_csrf)

    sent =
      List.first(get_req_header(conn, "x-csrf-token") ++ get_req_header(conn, "x-xsrf-token"))

    is_binary(token) and is_binary(sent) and
      Plug.CSRFProtection.valid_state_and_csrf_token?(token, sent) and
      get_req_header(conn, "origin") in [[], [Settings.origin(conn)]]
  end

  defp reject(conn, status), do: conn |> send_resp(status, "Invalid extension request.") |> halt()
end
