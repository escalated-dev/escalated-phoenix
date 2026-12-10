defmodule Escalated.Controllers.McpPagesTest do
  @moduledoc """
  The MCP pages (docs/mcp.md), through the router: the agent's "Connect an AI
  assistant" page and its token writes, Admin > Settings > MCP server, the
  link on Admin > Settings, and the `mcp_connect_url` shared prop. As
  escalated-laravel's McpConnectPageTest.
  """
  use Escalated.PageCase

  import Ecto.Query, only: [from: 2]
  import Escalated.Test.McpHelpers

  alias Escalated.Mcp.Settings
  alias Escalated.Schemas.ApiToken
  alias Escalated.Services.{ApiTokenService, SettingsService}

  @connect "/support/agent/ai-assistants"
  @admin "/support/admin/settings/mcp"

  defp repo, do: Escalated.repo()

  setup do
    on_exit(fn -> Application.delete_env(:escalated, :mcp) end)

    %{
      admin: host_user!(%{name: "Ada Admin", is_admin: true, is_agent: true}),
      agent: host_user!(%{name: "Arno Agent", is_agent: true}),
      other: host_user!(%{name: "Olga Other", is_agent: true}),
      customer: host_user!(%{name: "Cora Customer"})
    }
  end

  defp json(method, path, user, body \\ nil) do
    base =
      if body,
        do:
          conn(method, path, Jason.encode!(body))
          |> put_req_header("content-type", "application/json"),
        else: conn(method, path)

    base
    |> init_test_session(%{})
    |> assign(:current_user, user)
    |> put_req_header("accept", "application/json")
    |> Escalated.Test.Router.call(Escalated.Test.Router.init([]))
  end

  defp shared(path, user) do
    conn =
      conn(:get, path)
      |> init_test_session(%{})
      |> assign(:current_user, user)
      |> put_req_header("x-inertia", "true")
      |> put_req_header("x-inertia-version", inertia_version())
      |> Escalated.Test.SharedPropsRouter.call(Escalated.Test.SharedPropsRouter.init([]))

    assert conn.status == 200, "#{path} answered #{conn.status}"
    Jason.decode!(conn.resp_body)["props"]["escalated"]
  end

  describe "while MCP is off" do
    test "every connect page route answers 404", ctx do
      assert visit(:get, @connect, ctx.agent).status == 404
      assert json(:post, @connect <> "/tokens", ctx.agent, %{"name" => "Laptop"}).status == 404
      assert json(:delete, @connect <> "/tokens/1", ctx.agent).status == 404
      assert repo().aggregate(ApiToken, :count) == 0
    end

    test "the agent rail gets no link", ctx do
      refute Map.has_key?(shared("/support/agent/tickets", ctx.agent), "mcp_connect_url")
    end
  end

  describe "Agent/ConnectAiAssistant" do
    setup do
      enable_mcp!()
      :ok
    end

    test "sends the endpoint, the agent's own MCP tokens and the settings", ctx do
      mcp_token!(ctx.agent)
      mcp_token!(ctx.other)
      {:ok, _} = ApiTokenService.create(ctx.agent.id, "CI", ["agent"])

      props = page!(visit(:get, @connect, ctx.agent), "Escalated/Agent/ConnectAiAssistant")
      assert_keys(props, ~w(mcp_url tokens create_url revoke_url_template settings))

      assert props["mcp_url"] == "http://www.example.com/support/api/v1/mcp"
      assert props["create_url"] == "/support/agent/ai-assistants/tokens"
      assert props["revoke_url_template"] == "/support/agent/ai-assistants/tokens/__ID__"

      assert props["settings"] == %{
               "allow_customer_replies" => false,
               "allow_ticket_updates" => true
             }

      assert [token] = props["tokens"]
      assert_keys(token, ~w(id name created_at last_used_at expires_at), "token")
      assert token["name"] == "Laptop"
    end

    test "uses the configured endpoint URL", ctx do
      Application.put_env(:escalated, :mcp,
        endpoint_url: "https://help.example/support/api/v1/mcp"
      )

      props = page!(visit(:get, @connect, ctx.agent), "Escalated/Agent/ConnectAiAssistant")
      assert props["mcp_url"] == "https://help.example/support/api/v1/mcp"
    end

    test "is for agents only", ctx do
      assert visit(:get, @connect, ctx.customer).status in [302, 403]
    end

    test "creating a token answers it once, as an MCP token", ctx do
      conn = json(:post, @connect <> "/tokens", ctx.agent, %{"name" => "  Laptop  "})
      assert conn.status == 201
      assert get_resp_header(conn, "cache-control") |> hd() =~ "no-store"

      %{"token" => token, "plain_text_token" => plain, "mcp_url" => url} = body(conn)
      assert token["name"] == "Laptop"
      assert url == "http://www.example.com/support/api/v1/mcp"

      saved = repo().get!(ApiToken, token["id"])
      assert saved.name == "MCP: Laptop"
      assert saved.kind == "mcp"
      assert saved.abilities == ["agent"]
      assert to_string(saved.user_id) == to_string(ctx.agent.id)
      refute saved.token == plain

      assert rpc(plain, "ping").status == 200
    end

    test "a token needs a name of at most 64 characters", ctx do
      for name <- [nil, "   ", String.duplicate("x", 65)] do
        conn = json(:post, @connect <> "/tokens", ctx.agent, %{"name" => name})
        assert conn.status == 422, inspect(name)
        assert [_] = body(conn)["errors"]["name"]
      end

      assert repo().aggregate(ApiToken, :count) == 0
    end

    test "revoking removes the agent's own token only", ctx do
      mcp_token!(ctx.agent)
      mcp_token!(ctx.other)
      {:ok, _} = ApiTokenService.create(ctx.agent.id, "CI", ["agent"])

      [own] =
        repo().all(from(t in ApiToken, where: t.user_id == ^ctx.agent.id and t.kind == "mcp"))

      [theirs] = repo().all(from(t in ApiToken, where: t.user_id == ^ctx.other.id))
      [ci] = repo().all(from(t in ApiToken, where: t.name == "CI"))

      assert json(:delete, "#{@connect}/tokens/#{theirs.id}", ctx.agent).status == 404
      assert json(:delete, "#{@connect}/tokens/#{ci.id}", ctx.agent).status == 404

      conn = json(:delete, "#{@connect}/tokens/#{own.id}", ctx.agent)
      assert conn.status == 200
      assert body(conn) == %{"message" => "Token revoked."}
      refute repo().get(ApiToken, own.id)
      assert repo().get(ApiToken, theirs.id)

      mcp_token!(ctx.agent)

      [again] =
        repo().all(from(t in ApiToken, where: t.user_id == ^ctx.agent.id and t.kind == "mcp"))

      conn = visit(:delete, "#{@connect}/tokens/#{again.id}", ctx.agent)
      assert conn.status == 303
      assert location(conn) == @connect
    end

    test "the agent rail links to the page", ctx do
      assert shared("/support/agent/tickets", ctx.agent)["mcp_connect_url"] == @connect
    end
  end

  describe "Admin/Settings/Mcp" do
    test "sends the settings, endpoint and connect page", ctx do
      props = page!(visit(:get, @admin, ctx.admin), "Escalated/Admin/Settings/Mcp")
      assert_keys(props, ~w(settings mcp_url connect_url update_url))

      assert props["settings"] == %{
               "mcp_enabled" => false,
               "mcp_allow_customer_replies" => false,
               "mcp_allow_ticket_updates" => true
             }

      assert props["connect_url"] == @connect
      assert props["update_url"] == @admin
    end

    test "saves the three settings in the settings store", ctx do
      conn =
        visit(:post, @admin, ctx.admin, %{
          "mcp_enabled" => true,
          "mcp_allow_customer_replies" => true,
          "mcp_allow_ticket_updates" => false
        })

      assert conn.status in [302, 303]
      assert location(conn) == @admin
      assert Settings.enabled?()
      assert Settings.allow_customer_replies?()
      refute Settings.allow_ticket_updates?()
      assert SettingsService.get("mcp_enabled") == "1"
      assert SettingsService.get("mcp_allow_ticket_updates") == "0"
    end

    test "refuses values that are not booleans", ctx do
      conn = json(:post, @admin, ctx.admin, %{"mcp_enabled" => "maybe"})
      assert conn.status == 422
      assert Map.keys(body(conn)["errors"]) |> Enum.sort() == Settings.keys() |> Enum.sort()
      refute Settings.enabled?()
    end

    test "is for admins only", ctx do
      refute visit(:get, @admin, ctx.agent).status == 200
    end

    test "Admin > Settings links to it", ctx do
      props = page!(visit(:get, "/support/admin/settings", ctx.admin), "Escalated/Admin/Settings")

      assert [%{"key" => "mcp", "label" => "MCP server", "url" => @admin} = page] =
               props["setting_pages"]

      assert page["description"] =~ "AI assistants"
    end
  end
end
