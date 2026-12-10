defmodule Escalated.Plugs.McpAuthenticate do
  @moduledoc """
  Authenticates the MCP endpoint (docs/mcp.md): an `Authorization: Bearer`
  Escalated API token (`Escalated.Schemas.ApiToken`) with the `agent`
  ability. Tokens made on the "Connect an AI assistant" page are such tokens
  (kind `mcp`), and so is any staff API token an admin issued.

  Unlike the JSON ticket API this does not need `api_tokens_enabled`: an
  admin turning the MCP server on is the opt-in. Nor does it fall back to the
  host's `:api_token_validator` or session: only Escalated tokens act here.

  Missing, unknown or expired token, or an owner who no longer exists: 401.
  A token without the `agent` ability: 403. The owner's tenant membership and
  ticket visibility are applied as `Escalated.Plugs.ApiAuthenticate` does;
  `Escalated.Plugs.EnsureAgent` then refuses an owner who is not an agent.
  """
  import Plug.Conn
  @behaviour Plug

  alias Escalated.Plugs.ApiAuthenticate
  alias Escalated.Schemas.ApiToken
  alias Escalated.Services.ApiTokenService

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with ["Bearer " <> plain | _] when plain != "" <- get_req_header(conn, "authorization"),
         %ApiToken{} = token <- ApiTokenService.find_by_plain_text(String.trim(plain)) do
      ApiAuthenticate.authenticate_token(conn, token)
    else
      _ ->
        conn
        |> put_status(401)
        |> Phoenix.Controller.json(%{error: "Authentication required"})
        |> halt()
    end
  end
end
