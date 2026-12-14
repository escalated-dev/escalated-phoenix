defmodule Escalated.StaffContract do
  @moduledoc false
  use Escalated.PageCase
  import Escalated.Test.McpHelpers
  alias Escalated.Schemas.{CannedResponse, Department, ExtensionCode, Macro, Ticket}
  alias Escalated.Services.ApiTokenService
  alias Escalated.TestRepo

  @extension String.duplicate("a", 32)
  @callback_uri "https://" <> @extension <> ".chromiumapp.org/"
  @verifier "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

  defmodule MailRouter do
    @moduledoc false
    use Phoenix.Router

    pipeline :api do
      plug Plug.Parsers, parsers: [:json], json_decoder: Jason
    end

    scope "/support/webhook/email", Escalated.Controllers do
      pipe_through :api
      post "/inbound", InboundEmailController, :inbound
    end
  end

  defmodule Host do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/support/webhook/email/inbound"} = conn, _) do
      MailRouter.call(conn, MailRouter.init([]))
    end

    def call(conn, {session, admin}) do
      conn = conn |> fetch_cookies() |> Plug.Test.init_test_session(%{})

      conn =
        if conn.cookies["staff_test"] == session,
          do: assign(conn, :current_user, admin),
          else: conn

      Escalated.Test.Router.call(conn, Escalated.Test.Router.init([]))
    end
  end

  defp token(user, grants) do
    {:ok, %{plain_text_token: plain}} = ApiTokenService.create(user.id, "Shared checks", grants)
    plain
  end

  defp secret, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp code(user) do
    plain = secret()

    TestRepo.insert!(%ExtensionCode{
      user_id: user.id,
      extension_id: @extension,
      redirect_uri: @callback_uri,
      client_name: "Shared checks",
      challenge: Base.url_encode64(:crypto.hash(:sha256, @verifier), padding: false),
      digest: ApiTokenService.digest(plain),
      expires_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(3600)
    })

    plain
  end

  defp seed(agent) do
    dept = TestRepo.insert!(%Department{name: "Support", slug: "support"})

    TestRepo.insert!(%Macro{
      name: "Raise priority",
      actions: [%{"type" => "change_priority", "value" => "high"}]
    })

    TestRepo.insert!(%CannedResponse{title: "Greeting", body: "Hello!"})

    for index <- 1..4 do
      TestRepo.insert!(%Ticket{
        reference: "ESC-100#{index}",
        subject: "Parcel #{index}",
        description: "Where is my parcel?",
        guest_name: "Pat",
        guest_email: "customer@example.test",
        department_id: dept.id,
        assigned_to: if(index == 1, do: agent.id)
      })
    end
  end

  defp run_suite(suite, env) do
    args = if suite == "staff", do: [], else: ["--config", "vitest.#{suite}.config.ts"]

    {output, status} =
      System.cmd("node", ["node_modules/vitest/vitest.mjs", "run" | args],
        cd: System.fetch_env!("ESCALATED_CONFORMANCE_DIR"),
        env:
          [{"NO_COLOR", "1"}] ++
            Enum.map(env, fn {key, value} -> {"ESCALATED_CONFORMANCE_" <> key, value} end),
        stderr_to_stdout: true
      )

    IO.puts(
      String.replace(
        output,
        env
        |> Map.take(
          ~w(TOKEN ADMIN_TOKEN REVOCABLE_TOKEN MCP_TOKEN WEB_SESSION POSTMARK_TOKEN CONNECT_CODE CONNECT_CODE_2)
        )
        |> Map.values(),
        "***"
      )
    )

    status == 0
  end

  @tag timeout: 180_000
  test "staff API, inbound mail, MCP and browser pages" do
    level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: level) end)
    session = secret()
    inbound = secret()
    Application.put_env(:escalated, :api_tokens_enabled, true)
    Application.put_env(:escalated, :email_inbound_secret, inbound)

    on_exit(fn ->
      Application.delete_env(:escalated, :api_tokens_enabled)
      Application.delete_env(:escalated, :email_inbound_secret)
    end)

    enable_mcp!()
    agent = host_user!(%{name: "Agent", is_agent: true})
    admin = host_user!(%{name: "Admin", is_agent: true, is_admin: true})
    host_user!(%{name: "Other", is_agent: true})
    seed(agent)
    pid = start_supervised!({Bandit, plug: {Host, {session, admin}}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    env = %{
      "URL" => "http://127.0.0.1:#{port}/support/api/v1",
      "TOKEN" => token(agent, ["agent"]),
      "ADMIN_TOKEN" => token(admin, ["admin", "agent"]),
      "REVOCABLE_TOKEN" => token(agent, ["agent"]),
      "MCP_TOKEN" => mcp_token!(agent),
      "WEB_SESSION" => "staff_test=" <> session,
      "INERTIA_VERSION" => inertia_version(),
      "PAGES" => Path.expand("test/fixtures/escalated-pages.json"),
      "POSTMARK_TOKEN" => inbound,
      "POSTMARK_AUTH" => "inbound-secret",
      "POSTMARK_PATH" => "/support/webhook/email/inbound?adapter=postmark",
      "CONNECT_CODE" => code(agent),
      "CONNECT_CODE_2" => code(agent),
      "CONNECT_REDIRECT_URI" => @callback_uri,
      "CONNECT_VERIFIER" => @verifier,
      "FORBIDDEN_TRANSITION" => "open:live"
    }

    assert [] == Enum.reject(~w(staff mail mcp ui), &run_suite(&1, env))
  end
end
