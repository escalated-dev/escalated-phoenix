defmodule Escalated.Mcp.JsonRpcError do
  @moduledoc """
  A JSON-RPC 2.0 error answered in place of a result: an unknown method or
  tool, or params the method cannot use. Tool failures are not this: they are
  results with `isError`, so the model can read them and try again.
  """
  defexception [:code, :message, :data]

  def parse_error, do: -32_700
  def invalid_request, do: -32_600
  def method_not_found, do: -32_601
  def invalid_params, do: -32_602
  def internal_error, do: -32_603

  @doc "A new error."
  def new(code, message, data \\ nil), do: %__MODULE__{code: code, message: message, data: data}

  @doc "The `error` member of a JSON-RPC response."
  def to_error(%__MODULE__{code: code, message: message, data: nil}),
    do: %{code: code, message: message}

  def to_error(%__MODULE__{code: code, message: message, data: data}),
    do: %{code: code, message: message, data: data}
end
