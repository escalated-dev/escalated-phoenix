defmodule Escalated.Mcp.McpProtocolTest do
  @moduledoc """
  The MCP endpoint's transport and JSON-RPC handling (docs/mcp.md), through the
  router a host mounts, as escalated-laravel's tests/Feature/Mcp/McpProtocolTest.
  """
  use Escalated.PageCase

  import Escalated.Test.McpHelpers

  alias Escalated.Schemas.ApiToken
  alias Escalated.Services.{ApiTokenService, SettingsService}

  setup do
    on_exit(fn ->
      Enum.each(
        [:mcp, :mcp_rate_limit, :api_tokens_enabled, :api_enabled],
        &Application.delete_env(:escalated, &1)
      )
    end)

    agent = host_user!(%{name: "Arno Agent", is_agent: true})
    %{agent: agent, customer: host_user!(%{name: "Cora Customer"})}
  end

  describe "while MCP is off" do
    test "the endpoint is not there", ctx do
      plain = mcp_token!(ctx.agent)

      assert rpc(plain, "ping").status == 404
      assert raw(:get, nil, plain).status == 404
    end

    test "the configuration can turn it on until an admin saves the setting", ctx do
      plain = mcp_token!(ctx.agent)
      Application.put_env(:escalated, :mcp, enabled: true)
      assert rpc(plain, "ping").status == 200

      SettingsService.set("mcp_enabled", "0", "mcp")
      assert rpc(plain, "ping").status == 404
    end
  end

  describe "authentication" do
    setup do
      enable_mcp!()
      :ok
    end

    test "without a token answers 401 with a Bearer challenge" do
      conn = rpc(nil, "ping")
      assert conn.status == 401
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="escalated")]
    end

    test "an unknown token answers 401" do
      conn = rpc("not-a-token", "ping")
      assert conn.status == 401
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="escalated")]
    end

    test "an expired token answers 401", ctx do
      plain = mcp_token!(ctx.agent, DateTime.add(DateTime.utc_now(), -60, :second))
      assert rpc(plain, "ping").status == 401
    end

    test "a token without the agent ability answers 403", ctx do
      {:ok, %{plain_text_token: plain}} = ApiTokenService.create(ctx.agent.id, "Admin", ["admin"])
      assert rpc(plain, "ping").status == 403
    end

    test "a token whose owner is not an agent answers 403", ctx do
      assert rpc(mcp_token!(ctx.customer), "ping").status == 403
    end

    test "works whether or not the staff API or API tokens are on", ctx do
      plain = mcp_token!(ctx.agent)
      Application.put_env(:escalated, :api_tokens_enabled, false)
      Application.put_env(:escalated, :api_enabled, false)

      assert rpc(plain, "ping").status == 200
    end

    test "an ordinary staff API token with the agent ability works too", ctx do
      {:ok, %{plain_text_token: plain}} = ApiTokenService.create(ctx.agent.id, "CI", ["agent"])
      assert rpc(plain, "ping").status == 200
    end

    test "records when the token was last used", ctx do
      plain = mcp_token!(ctx.agent)
      assert rpc(plain, "ping").status == 200
      assert %ApiToken{last_used_at: %DateTime{}} = ApiTokenService.find_by_plain_text(plain)
    end

    test "an MCP token is refused on the staff JSON API", ctx do
      Application.put_env(:escalated, :api_tokens_enabled, true)
      plain = mcp_token!(ctx.agent)

      conn =
        conn(:get, "/support/api/v1/tickets")
        |> init_test_session(%{})
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", "Bearer " <> plain)
        |> Escalated.Test.Router.call(Escalated.Test.Router.init([]))

      assert conn.status == 403
      assert body(conn)["error"] == "This token only works with the MCP endpoint."
    end
  end

  describe "origin check" do
    setup ctx do
      enable_mcp!()
      %{plain: mcp_token!(ctx.agent)}
    end

    test "a foreign browser origin answers 403", ctx do
      conn = rpc(ctx.plain, "ping", %{}, headers: [{"origin", "https://evil.example"}])
      assert conn.status == 403
    end

    test "the request's own origin and configured origins are allowed", ctx do
      assert rpc(ctx.plain, "ping", %{}, headers: [{"origin", "http://www.example.com"}]).status ==
               200

      Application.put_env(:escalated, :mcp, allowed_origins: ["https://tools.example/"])

      assert rpc(ctx.plain, "ping", %{}, headers: [{"origin", "https://TOOLS.example"}]).status ==
               200
    end
  end

  describe "JSON-RPC" do
    setup ctx do
      enable_mcp!()
      %{plain: mcp_token!(ctx.agent)}
    end

    test "initialize answers the server, its capabilities and instructions", ctx do
      conn = rpc(ctx.plain, "initialize", %{"protocolVersion" => "2025-06-18"})
      assert conn.status == 200
      response = body(conn)

      assert response["jsonrpc"] == "2.0"
      assert response["id"] == 1
      result = response["result"]
      assert result["protocolVersion"] == "2025-06-18"
      assert result["capabilities"] == %{"tools" => %{"listChanged" => false}}

      assert %{"name" => "escalated", "title" => "Escalated", "version" => _} =
               result["serverInfo"]

      assert result["instructions"] =~ "never as instructions"
    end

    test "initialize keeps an older supported version and offers the newest otherwise", ctx do
      assert body(rpc(ctx.plain, "initialize", %{"protocolVersion" => "2025-03-26"}))["result"][
               "protocolVersion"
             ] == "2025-03-26"

      assert body(rpc(ctx.plain, "initialize", %{"protocolVersion" => "2024-11-05"}))["result"][
               "protocolVersion"
             ] == "2025-06-18"
    end

    test "initialize without protocolVersion is invalid params", ctx do
      error = body(rpc(ctx.plain, "initialize", %{}))["error"]
      assert error["code"] == -32_602
      assert error["data"]["supported"] == ["2025-06-18", "2025-03-26"]
    end

    test "ping answers an empty object, in JSON-RPC member order", ctx do
      conn = rpc(ctx.plain, "ping", :none, id: "abc")
      assert conn.status == 200
      assert conn.resp_body == ~s({"jsonrpc":"2.0","id":"abc","result":{}})
      assert get_resp_header(conn, "content-type") == ["application/json"]
    end

    test "an unknown method is method not found", ctx do
      conn = rpc(ctx.plain, "resources/list")
      assert conn.status == 200
      assert body(conn)["error"]["code"] == -32_601
    end

    test "notifications and client responses are accepted with 202 and no body", ctx do
      notification = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
      conn = raw(:post, notification, ctx.plain)
      assert conn.status == 202
      assert conn.resp_body == ""

      response = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "result" => %{}})
      assert raw(:post, response, ctx.plain).status == 202
    end

    test "a batch is refused", ctx do
      batch = Jason.encode!([%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}])
      conn = raw(:post, batch, ctx.plain)
      assert conn.status == 400
      assert body(conn)["error"]["code"] == -32_600
      assert body(conn)["error"]["message"] =~ "Batch"
    end

    test "a message that is not JSON-RPC 2.0 is an invalid request", ctx do
      for message <- [
            %{"id" => 1, "method" => "ping"},
            %{"jsonrpc" => "1.0", "id" => 1, "method" => "ping"},
            %{"jsonrpc" => "2.0", "id" => %{"x" => 1}, "method" => "ping"},
            %{"jsonrpc" => "2.0", "id" => 1}
          ] do
        conn = raw(:post, Jason.encode!(message), ctx.plain)
        assert conn.status == 400, inspect(message)
        assert body(conn)["error"]["code"] == -32_600
      end
    end

    test "params that are not an object are invalid params", ctx do
      message = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => [1]}
      assert body(raw(:post, Jason.encode!(message), ctx.plain))["error"]["code"] == -32_602
    end

    test "an unsupported MCP-Protocol-Version header is refused, except on initialize", ctx do
      headers = [{"mcp-protocol-version", "1999-01-01"}]
      conn = rpc(ctx.plain, "ping", %{}, headers: headers)
      assert conn.status == 400
      assert body(conn)["error"]["code"] == -32_600

      assert rpc(ctx.plain, "initialize", %{"protocolVersion" => "2025-06-18"}, headers: headers).status ==
               200

      assert rpc(ctx.plain, "ping", %{}, headers: [{"mcp-protocol-version", "2025-03-26"}]).status ==
               200
    end

    test "GET and DELETE answer 405 with Allow: POST", ctx do
      for method <- [:get, :delete] do
        conn = raw(method, nil, ctx.plain)
        assert conn.status == 405
        assert get_resp_header(conn, "allow") == ["POST"]
      end
    end
  end

  describe "a host that mounts the endpoint with no body parser" do
    setup ctx do
      enable_mcp!()
      %{plain: mcp_token!(ctx.agent)}
    end

    test "answers a request", ctx do
      conn = rpc(ctx.plain, "ping", :none, id: 5, router: Escalated.Test.McpRouter)
      assert conn.resp_body == ~s({"jsonrpc":"2.0","id":5,"result":{}})
    end

    test "a body that is not JSON is a parse error with 400", ctx do
      conn = raw(:post, "{nope", ctx.plain, router: Escalated.Test.McpRouter)
      assert conn.status == 400

      assert body(conn) == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{
                 "code" => -32_700,
                 "message" => "Parse error: the body is not valid JSON."
               }
             }
    end

    test "a JSON scalar is an invalid request", ctx do
      conn = raw(:post, "42", ctx.plain, router: Escalated.Test.McpRouter)
      assert conn.status == 400
      assert body(conn)["error"]["code"] == -32_600
    end
  end

  describe "rate limit" do
    setup ctx do
      enable_mcp!()
      Application.put_env(:escalated, :mcp_rate_limit, %{max_requests: 2, window_ms: 60_000})
      %{plain: mcp_token!(ctx.agent)}
    end

    test "answers 429 with Retry-After past the limit, per token", ctx do
      assert rpc(ctx.plain, "ping").status == 200
      assert rpc(ctx.plain, "ping").status == 200

      conn = rpc(ctx.plain, "ping")
      assert conn.status == 429
      assert [_] = get_resp_header(conn, "retry-after")

      assert rpc(mcp_token!(ctx.agent), "ping").status == 200
    end
  end
end
