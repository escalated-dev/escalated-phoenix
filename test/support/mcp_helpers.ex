defmodule Escalated.Test.McpHelpers do
  @moduledoc false

  # Requests to the MCP endpoint (docs/mcp.md) for the tests in test/escalated/mcp.
  import Plug.Conn
  import Plug.Test

  alias Escalated.Mcp.Settings
  alias Escalated.Services.ApiTokenService

  @endpoint "/support/api/v1/mcp"

  def endpoint, do: @endpoint

  @doc "Turns the MCP server on, with the other settings given (string keys)."
  def enable_mcp!(overrides \\ %{}) do
    Settings.save(
      Map.merge(
        %{
          "mcp_enabled" => true,
          "mcp_allow_customer_replies" => false,
          "mcp_allow_ticket_updates" => true
        },
        overrides
      )
    )
  end

  @doc "An MCP token for `user`, as the connect page makes one. Returns its plain text."
  def mcp_token!(user, expires_at \\ nil) do
    {:ok, %{plain_text_token: plain}} =
      ApiTokenService.create(
        user.id,
        Settings.token_name_prefix() <> "Laptop",
        ["agent"],
        expires_at,
        Settings.token_kind()
      )

    plain
  end

  @doc """
  A raw request to the endpoint. `router` is Escalated.Test.Router (body parsed
  by the host's pipeline) or Escalated.Test.McpRouter (no parser).
  """
  def raw(method, body, plain, opts \\ []) do
    router = Keyword.get(opts, :router, Escalated.Test.Router)

    conn =
      if is_nil(body),
        do: conn(method, Keyword.get(opts, :path, @endpoint)),
        else: conn(method, Keyword.get(opts, :path, @endpoint), body)

    conn
    |> init_test_session(%{})
    |> put_req_header("content-type", Keyword.get(opts, :content_type, "application/json"))
    |> put_req_header("accept", "application/json, text/event-stream")
    |> then(fn conn ->
      if plain, do: put_req_header(conn, "authorization", "Bearer " <> plain), else: conn
    end)
    |> then(fn conn ->
      Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {key, value}, conn ->
        put_req_header(conn, key, value)
      end)
    end)
    |> router.call(router.init([]))
  end

  @doc "A JSON-RPC request; returns the conn."
  def rpc(plain, method, params \\ %{}, opts \\ []) do
    message = %{"jsonrpc" => "2.0", "id" => Keyword.get(opts, :id, 1), "method" => method}
    message = if params == :none, do: message, else: Map.put(message, "params", params)
    raw(:post, Jason.encode!(message), plain, opts)
  end

  @doc "The decoded body of a JSON response."
  def body(conn), do: Jason.decode!(conn.resp_body)

  @doc "Calls a tool; returns the `result` member."
  def call_tool(plain, name, arguments \\ %{}) do
    conn = rpc(plain, "tools/call", %{"name" => name, "arguments" => arguments})

    case body(conn) do
      %{"result" => result} -> result
      other -> raise "tools/call #{name} answered #{conn.status}: #{inspect(other)}"
    end
  end

  @doc "Calls a tool that must succeed; returns its structuredContent."
  def tool!(plain, name, arguments \\ %{}) do
    result = call_tool(plain, name, arguments)

    unless result["isError"] == false do
      raise "#{name} failed: #{inspect(result)}"
    end

    result["structuredContent"]
  end

  @doc "Calls a tool that must fail; returns its error text."
  def tool_error!(plain, name, arguments \\ %{}) do
    result = call_tool(plain, name, arguments)

    unless result["isError"] == true and not Map.has_key?(result, "structuredContent") do
      raise "#{name} did not fail: #{inspect(result)}"
    end

    [%{"type" => "text", "text" => text}] = result["content"]
    text
  end
end
