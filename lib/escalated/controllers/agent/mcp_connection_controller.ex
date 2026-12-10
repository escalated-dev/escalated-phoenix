defmodule Escalated.Controllers.Agent.McpConnectionController do
  @moduledoc """
  "Connect an AI assistant": the agent's own MCP tokens (docs/mcp.md).

  Creating one answers JSON with the plain-text token, once: it is never
  stored or shown again (only its digest is kept). The tokens are API tokens
  of kind `mcp` with the `agent` ability, named "MCP: <name>", and work only
  on the MCP endpoint. Every action answers 404 while MCP is off.
  """
  use Phoenix.Controller, formats: [:html, :json]
  import Plug.Conn
  import Ecto.Query, only: [from: 2]

  alias Escalated.Controllers.{FormResponse, TicketDesk}
  alias Escalated.Mcp.Settings
  alias Escalated.Rendering.UIRenderer
  alias Escalated.Schemas.ApiToken
  alias Escalated.Services.ApiTokenService

  @name_max 64

  def index(conn, _params) do
    with_mcp(conn, fn ->
      UIRenderer.render_page(conn, "Escalated/Agent/ConnectAiAssistant", %{
        mcp_url: Settings.endpoint_url(conn),
        tokens: conn |> own_tokens() |> Enum.map(&present/1),
        create_url: page_path() <> "/tokens",
        revoke_url_template: page_path() <> "/tokens/__ID__",
        settings: %{
          allow_customer_replies: Settings.allow_customer_replies?(),
          allow_ticket_updates: Settings.allow_ticket_updates?()
        }
      })
    end)
  end

  def create(conn, params) do
    with_mcp(conn, fn ->
      case name(params["name"]) do
        {:ok, name} ->
          {:ok, %{token: token, plain_text_token: plain}} =
            ApiTokenService.create(
              conn.assigns.current_user.id,
              Settings.token_name_prefix() <> name,
              ["agent"],
              nil,
              Settings.token_kind()
            )

          conn
          |> put_resp_header("cache-control", "no-store")
          |> put_status(201)
          |> json(%{
            token: present(token),
            plain_text_token: plain,
            mcp_url: Settings.endpoint_url(conn)
          })

        {:error, message} ->
          conn
          |> put_status(422)
          |> json(%{message: message, errors: %{name: [message]}})
      end
    end)
  end

  @doc "Another user's token, or one that is not an MCP token, is a 404."
  def delete(conn, %{"id" => id}) do
    with_mcp(conn, fn ->
      case Enum.find(own_tokens(conn), &(to_string(&1.id) == to_string(id))) do
        nil ->
          conn |> put_status(404) |> json(%{error: "Not found"})

        token ->
          {:ok, _} = ApiTokenService.revoke(token)

          if FormResponse.inertia?(conn),
            do: conn |> put_status(303) |> redirect(to: page_path()),
            else: json(conn, %{message: "Token revoked."})
      end
    end)
  end

  defp with_mcp(conn, fun) do
    if Settings.enabled?(),
      do: fun.(),
      else: conn |> put_status(404) |> json(%{error: "Not found"})
  end

  defp name(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        {:error, "The name field is required."}

      String.length(value) > @name_max ->
        {:error, "The name field must not be greater than 64 characters."}

      true ->
        {:ok, trimmed}
    end
  end

  defp name(_value), do: {:error, "The name field is required."}

  defp own_tokens(conn) do
    user_id = conn.assigns.current_user.id
    kind = Settings.token_kind()

    from(t in ApiToken,
      where: t.user_id == ^user_id and t.kind == ^kind,
      order_by: [desc: t.inserted_at, desc: t.id]
    )
    |> Escalated.repo().all()
  end

  defp present(%ApiToken{} = token) do
    prefix = Settings.token_name_prefix()

    %{
      id: token.id,
      name:
        if(String.starts_with?(token.name, prefix),
          do: String.replace_prefix(token.name, prefix, ""),
          else: token.name
        ),
      created_at: iso8601(token.inserted_at),
      last_used_at: iso8601(token.last_used_at),
      expires_at: iso8601(token.expires_at)
    }
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp page_path, do: TicketDesk.prefix() <> "/agent/ai-assistants"
end
