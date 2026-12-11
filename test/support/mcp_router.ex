defmodule Escalated.Test.McpRouter do
  @moduledoc false

  # A host router that mounts the MCP endpoint the way docs/mcp.md recommends:
  # in an API pipeline of its own, with no session, CSRF check or body parser,
  # so the endpoint reads the body itself. Escalated.Test.Router covers the
  # default mount, behind a pipeline that has already parsed the body.
  use Phoenix.Router
  use Escalated.Router

  pipeline :mcp do
    plug :accepts, ["json"]
  end

  scope "/" do
    pipe_through :mcp
    escalated_mcp_routes("/support")
  end
end
