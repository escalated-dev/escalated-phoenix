defmodule Escalated.Controllers.ExtensionConnectTest do
  use Escalated.PageCase
  import Escalated.Test.McpHelpers
  alias Escalated.Services.ApiTokenService

  @api "/support/api/v1"
  @page "/support/agent/connect-extension"
  @list "/support/agent/browser-extensions"
  @id String.duplicate("a", 32)
  @uri "https://" <> @id <> ".chromiumapp.org/"
  @verifier "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
  @data %{
    "redirect_uri" => @uri,
    "code_challenge" => "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
    "code_challenge_method" => "S256",
    "state" => "state",
    "client_name" => String.duplicate("x", 70)
  }
  @path @page <> "?" <> URI.encode_query(@data)

  setup do
    Application.put_env(:escalated, :api_tokens_enabled, true)
    on_exit(fn -> Application.delete_env(:escalated, :api_tokens_enabled) end)

    %{
      agent: host_user!(%{name: "Agent", is_agent: true}),
      other: host_user!(%{name: "Other", is_agent: true})
    }
  end

  defp dispatch(conn), do: Escalated.Test.Router.call(conn, Escalated.Test.Router.init([]))

  defp submit(user, action) do
    page = visit(:get, @path, user)
    props = page!(page, "Escalated/Agent/ConnectExtension")
    assert props["extension_id"] == @id
    assert String.length(props["client_name"]) == 64
    assert get_resp_header(page, "x-frame-options") == ["DENY"]

    conn(:post, @page <> "/" <> action, Jason.encode!(@data))
    |> init_test_session(get_session(page))
    |> assign(:current_user, user)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-inertia", "true")
    |> put_req_header("x-xsrf-token", page.resp_cookies["XSRF-TOKEN"].value)
    |> dispatch()
  end

  defp approve(agent) do
    result = submit(agent, "approve")
    assert result.status == 409
    [target] = get_resp_header(result, "x-inertia-location")
    assert String.starts_with?(target, @uri <> "?")
    %{"state" => "state", "code" => code} = URI.decode_query(URI.parse(target).query)
    code
  end

  defp exchange(code, verifier \\ @verifier) do
    conn(
      :post,
      @api <> "/auth/exchange",
      Jason.encode!(%{code: code, code_verifier: verifier, redirect_uri: @uri})
    )
    |> init_test_session(%{})
    |> put_req_header("content-type", "application/json")
    |> dispatch()
  end

  test "does not offer connections when API tokens are disabled", %{agent: agent} do
    Application.put_env(:escalated, :api_tokens_enabled, false)
    meta = conn(:get, @api <> "/meta") |> init_test_session(%{}) |> dispatch()
    assert meta.status == 200
    refute Jason.decode!(meta.resp_body)["connect_url"]
    assert visit(:get, @path, agent).status == 404
  end

  test "discovery is public and denial never issues a code", %{agent: agent} do
    info =
      conn(:get, @api <> "/meta")
      |> init_test_session(%{})
      |> put_req_header("authorization", "Bearer unknown")
      |> dispatch()

    assert info.status == 200
    data = Jason.decode!(info.resp_body)
    assert data["backend"] == "phoenix"
    assert String.ends_with?(data["connect_url"], @page)
    refute Map.has_key?(data, "backend_version")
    denied = submit(agent, "deny")

    assert get_resp_header(denied, "x-inertia-location") == [
             @uri <> "?error=access_denied&state=state"
           ]
  end

  test "validates callbacks before login and checks staff and CSRF", %{agent: agent} do
    for suffix <- ["\n", "extra", "?a"] do
      bad = visit(:get, @page <> "?redirect_uri=" <> URI.encode_www_form(@uri <> suffix), nil)
      assert bad.status == 400
      assert get_resp_header(bad, "location") == []
    end

    assert visit(:get, @path, nil).status == 302
    assert visit(:get, @path, host_user!(%{name: "Customer"})).status == 403
    assert visit(:post, @page <> "/approve", agent, @data).status == 403
  end

  test "replays revoke the issued token", %{agent: agent, other: other} do
    code = approve(agent)
    assert exchange(code, nil).status == 422
    response = exchange(code)
    assert response.status == 200
    plain = Jason.decode!(response.resp_body)["token"]
    record = ApiTokenService.find_by_plain_text(plain)
    assert record.kind == "browser_extension"
    refute record.token == plain
    props = visit(:get, @list, agent) |> page!("Escalated/Agent/BrowserExtensions")
    assert [%{"extension_id" => @id}] = props["tokens"]

    assert (visit(:get, @list, other) |> page!("Escalated/Agent/BrowserExtensions"))["tokens"] ==
             []

    assert exchange(code).status == 400
    refute ApiTokenService.find_by_plain_text(plain)
  end

  test "wrong verifiers consume codes and clients can disconnect", %{agent: agent} do
    code = approve(agent)
    assert exchange(code, String.duplicate("x", 43)).status == 400
    assert exchange(code).status == 400
    response = exchange(approve(agent))
    plain = Jason.decode!(response.resp_body)["token"]

    revoke = fn ->
      conn(:post, @api <> "/auth/revoke")
      |> init_test_session(%{})
      |> put_req_header("authorization", "Bearer " <> plain)
      |> dispatch()
    end

    assert revoke.().status == 204
    assert revoke.().status == 401
  end
end
