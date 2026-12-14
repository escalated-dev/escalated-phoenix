defmodule Escalated.Controllers.Agent.BrowserExtensionsController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html, :json]
  import Plug.Conn
  import Ecto.Query, only: [from: 2]
  alias Escalated.Controllers.TicketDesk
  alias Escalated.Rendering.UIRenderer
  alias Escalated.Schemas.{ApiToken, ExtensionCode}
  alias Escalated.Services.ApiTokenService

  def show(conn, _), do: consent(conn, conn.query_params, :show)
  def approve(conn, _), do: consent(conn, conn.body_params, :approve)
  def deny(conn, _), do: consent(conn, conn.body_params, :deny)

  defp consent(conn, params, action) do
    uri = params["redirect_uri"]
    state = params["state"]
    challenge = params["code_challenge"]

    name =
      if is_binary(params["client_name"]),
        do: String.slice(params["client_name"], 0, 64),
        else: ""

    id = binary_part(uri, 8, 32)

    cond do
      not is_binary(state) or state == "" or params["code_challenge_method"] != "S256" or
        not is_binary(challenge) or not Regex.match?(~r/\A[a-zA-Z0-9_-]{43}\z/, challenge) ->
        finish(conn, uri, {"error", "invalid_request"}, state)

      action == :deny ->
        finish(conn, uri, {"error", "access_denied"}, state)

      action == :show ->
        path = TicketDesk.prefix() <> "/agent/connect-extension"

        UIRenderer.render_page(conn, "Escalated/Agent/ConnectExtension", %{
          client_name: name,
          extension_id: id,
          origin_host: URI.parse(uri).host,
          approve_url: path <> "/approve",
          deny_url: path <> "/deny",
          params: %{
            redirect_uri: uri,
            state: state,
            client_name: name,
            code_challenge: challenge,
            code_challenge_method: "S256"
          }
        })

      action == :approve ->
        code = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        now = DateTime.utc_now() |> DateTime.truncate(:second)
        cutoff = DateTime.add(now, -60)
        Escalated.repo().delete_all(from c in ExtensionCode, where: c.expires_at < ^cutoff)

        Escalated.repo().insert!(%ExtensionCode{
          user_id: conn.assigns.current_user.id,
          extension_id: id,
          redirect_uri: uri,
          client_name: name,
          challenge: challenge,
          digest: ApiTokenService.digest(code),
          expires_at: DateTime.add(now, 60)
        })

        finish(conn, uri, {"code", code}, state)
    end
  end

  defp finish(conn, uri, result, state) do
    fields = if is_binary(state) and state != "", do: [result, {"state", state}], else: [result]
    target = uri <> "?" <> URI.encode_query(fields)

    if get_req_header(conn, "x-inertia") == ["true"] do
      conn |> put_resp_header("x-inertia-location", target) |> send_resp(409, "")
    else
      redirect(conn, external: target)
    end
  end

  def index(conn, _) do
    tokens = Escalated.repo().all(own(conn))

    UIRenderer.render_page(conn, "Escalated/Agent/BrowserExtensions", %{
      revoke_url_template: list_path() <> "/__ID__",
      tokens:
        Enum.map(tokens, fn t ->
          %{
            id: t.id,
            name: t.name,
            extension_id: t.extension_id,
            created_at: t.inserted_at,
            last_used_at: t.last_used_at,
            expires_at: t.expires_at
          }
        end)
    })
  end

  def delete(conn, %{"id" => value}) do
    with {id, ""} <- Integer.parse(value),
         {1, _} <- Escalated.repo().delete_all(from t in own(conn), where: t.id == ^id) do
      conn |> put_resp_header("location", list_path()) |> send_resp(303, "")
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  defp list_path, do: TicketDesk.prefix() <> "/agent/browser-extensions"

  defp own(conn) do
    user_id = conn.assigns.current_user.id
    from t in ApiToken, where: t.user_id == ^user_id and t.kind == "browser_extension"
  end
end
