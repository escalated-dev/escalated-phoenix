defmodule Escalated.Mcp.ToolError do
  @moduledoc """
  A tool call that could not be carried out (a ticket the agent cannot see, a
  setting that is off, a refused change). Answered as a tool result with
  `isError: true` and this message, which the model reads.
  """
  defexception [:message]
end
