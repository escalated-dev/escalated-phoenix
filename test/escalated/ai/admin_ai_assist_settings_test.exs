defmodule Escalated.Ai.AdminAiAssistSettingsTest do
  @moduledoc """
  Admin > Settings > AI assist (docs/ai-assist.md): settings, provider
  connections, Test connection, Fetch models and the usage log. API keys go
  in and never come back out.
  """
  use Escalated.PageCase

  import Ecto.Query, only: [from: 2]
  import Escalated.AiHelpers

  alias Escalated.Ai.Settings
  alias Escalated.Schemas.{AiConnection, AiRequest}

  @key Escalated.AiHelpers.key()

  setup do
    setup_ai()
    %{admin: host_user!(%{name: "Ada Admin", is_admin: true})}
  end

  # A non-Inertia request: a failed form answers a JSON 422 with `errors`.
  defp send_json(method, path, user, body \\ nil) do
    base =
      if body,
        do:
          conn(method, path, Jason.encode!(body))
          |> put_req_header("content-type", "application/json"),
        else: conn(method, path)

    base
    |> put_req_header("accept", "application/json")
    |> init_test_session(%{})
    |> assign(:current_user, user)
    |> Escalated.Test.Router.call(Escalated.Test.Router.init([]))
  end

  defp errors(conn) do
    assert conn.status == 422, "expected 422, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)["errors"]
  end

  defp json!(conn, status \\ 200) do
    assert conn.status == status, "expected #{status}, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp connections, do: Escalated.repo().all(from(c in AiConnection, order_by: [asc: c.id]))
  defp reload(connection), do: Escalated.repo().get!(AiConnection, connection.id)

  @base "/support/admin/settings/ai"

  test "renders the page with every setting at its default and no key", ctx do
    connection = connection!()

    conn = visit(:get, @base, ctx.admin)
    props = page!(conn, "Escalated/Admin/Settings/AiAssist")

    assert props["settings"] == %{
             "ai_enabled" => false,
             "ai_default_connection_id" => nil,
             "ai_feature_suggest_reply" => true,
             "ai_feature_summarize" => true,
             "ai_feature_rewrite" => true,
             "ai_instructions" => "",
             "ai_include_internal_notes" => false,
             "ai_include_customer_email" => false,
             "ai_knowledge_base" => true,
             "ai_max_output_tokens" => 800,
             "ai_temperature" => 0.3,
             "ai_requests_per_minute" => 10,
             "ai_log_content" => false
           }

    assert props["connections"] == [
             %{
               "id" => connection.id,
               "name" => "OpenAI",
               "driver" => "openai_compatible",
               "base_url" => "https://api.openai.com/v1",
               "model" => "gpt-test",
               "is_active" => true,
               "api_key_set" => true
             }
           ]

    assert props["drivers"] == ["openai_compatible", "anthropic"]
    assert props["usage"] == []
    refute conn.resp_body =~ @key
  end

  test "reads config as the fallback until a setting is saved" do
    Application.put_env(:escalated, :ai, requests_per_minute: 25, instructions: "From config")

    assert Settings.get("ai_requests_per_minute") == 25
    assert Settings.get("ai_instructions") == "From config"

    Settings.save(%{"ai_requests_per_minute" => 5, "ai_instructions" => ""})
    assert Settings.get("ai_requests_per_minute") == 5
    # A cleared field stays cleared rather than falling back to config.
    assert Settings.get("ai_instructions") == ""
  end

  test "saves settings", ctx do
    connection = connection!()

    conn =
      visit(:post, @base, ctx.admin, %{
        ai_enabled: true,
        ai_default_connection_id: connection.id,
        ai_feature_suggest_reply: true,
        ai_feature_summarize: false,
        ai_feature_rewrite: true,
        ai_instructions: "Sign off as Support.",
        ai_include_internal_notes: true,
        ai_include_customer_email: false,
        ai_knowledge_base: false,
        ai_max_output_tokens: 1200,
        ai_temperature: 0.7,
        ai_requests_per_minute: 30,
        ai_log_content: true
      })

    assert conn.status == 302

    settings = Settings.all()
    assert settings["ai_enabled"] == true
    assert settings["ai_default_connection_id"] == connection.id
    assert settings["ai_feature_summarize"] == false
    assert settings["ai_instructions"] == "Sign off as Support."
    assert settings["ai_include_internal_notes"] == true
    assert settings["ai_knowledge_base"] == false
    assert settings["ai_max_output_tokens"] == 1200
    assert settings["ai_temperature"] == 0.7
    assert settings["ai_requests_per_minute"] == 30
    assert settings["ai_log_content"] == true
  end

  test "saves form-encoded values too", ctx do
    connection!()

    conn =
      conn(:post, @base, %{"ai_enabled" => "1", "ai_temperature" => "1.5"})
      |> init_test_session(%{})
      |> assign(:current_user, ctx.admin)
      |> Escalated.Test.Router.call(Escalated.Test.Router.init([]))

    assert conn.status == 302
    assert Settings.get("ai_enabled") == true
    assert Settings.get("ai_temperature") == 1.5
  end

  test "refuses to turn AI assist on without an active connection, or with an unknown default",
       ctx do
    assert %{"ai_enabled" => _} = errors(send_json(:post, @base, ctx.admin, %{ai_enabled: true}))
    assert Escalated.Services.SettingsService.get("ai_enabled") == nil

    assert %{"ai_default_connection_id" => _} =
             errors(send_json(:post, @base, ctx.admin, %{ai_default_connection_id: 999}))

    assert %{"ai_temperature" => _, "ai_requests_per_minute" => _} =
             errors(
               send_json(:post, @base, ctx.admin, %{ai_temperature: 5, ai_requests_per_minute: 0})
             )

    assert %{"ai_max_output_tokens" => _, "ai_instructions" => _} =
             errors(
               send_json(:post, @base, ctx.admin, %{
                 ai_max_output_tokens: 10,
                 ai_instructions: String.duplicate("x", 5001)
               })
             )
  end

  test "an Inertia form gets the errors back on the page", ctx do
    conn = visit(:post, @base, ctx.admin, %{ai_enabled: true})
    assert conn.status in [302, 303]
    assert Settings.get("ai_enabled") == false
  end

  test "adds a connection with the key encrypted at rest", ctx do
    conn =
      visit(:post, @base <> "/connections", ctx.admin, %{
        name: "OpenRouter",
        driver: "openai_compatible",
        base_url: "https://openrouter.ai/api/v1/",
        api_key: @key,
        model: "openai/gpt-test"
      })

    assert conn.status == 302

    [connection] = connections()
    assert connection.base_url == "https://openrouter.ai/api/v1"
    assert connection.is_active == true
    assert connection.api_key == @key

    [raw] =
      Escalated.TestRepo.all(
        from(c in Escalated.table_name("ai_connections"),
          where: c.id == ^connection.id,
          select: c.api_key
        )
      )

    refute raw == @key
    refute raw =~ @key
    refute inspect(connection) =~ @key
    refute Map.has_key?(AiConnection.to_admin_map(connection), :api_key)
  end

  test "adds a local connection without a key", ctx do
    conn =
      visit(:post, @base <> "/connections", ctx.admin, %{
        name: "Ollama",
        driver: "openai_compatible",
        base_url: "http://localhost:11434/v1",
        model: "llama3.2"
      })

    assert conn.status == 302
    assert [connection] = connections()
    refute AiConnection.api_key?(connection)
  end

  test "refuses to store a key when no encryption secret is configured", ctx do
    Application.delete_env(:escalated, :guest_access_secret)

    assert %{"api_key" => [message]} =
             errors(
               send_json(:post, @base <> "/connections", ctx.admin, %{
                 name: "OpenAI",
                 driver: "openai_compatible",
                 base_url: "https://api.openai.com/v1",
                 api_key: "sk-x",
                 model: "gpt-test"
               })
             )

    assert message =~ "guest_access_secret"
    assert connections() == []
  end

  test "validates connections", ctx do
    errors =
      errors(
        send_json(:post, @base <> "/connections", ctx.admin, %{
          name: "",
          driver: "gemini_native",
          base_url: "ftp://example.com",
          model: ""
        })
      )

    assert Map.keys(errors) |> Enum.sort() == ["base_url", "driver", "model", "name"]
    assert connections() == []
  end

  test "keeps the stored key when the edit leaves it blank or masked, and replaces or clears it on request",
       ctx do
    connection = connection!()
    path = @base <> "/connections/#{connection.id}"

    fields = %{
      name: "Renamed",
      driver: "openai_compatible",
      base_url: "https://api.openai.com/v1",
      model: "gpt-new",
      is_active: true
    }

    assert visit(:put, path, ctx.admin, Map.put(fields, :api_key, "")).status in [302, 303]
    saved = reload(connection)
    assert saved.name == "Renamed"
    assert saved.model == "gpt-new"
    assert saved.api_key == @key

    visit(:put, path, ctx.admin, Map.put(fields, :api_key, "********"))
    assert reload(connection).api_key == @key

    visit(:put, path, ctx.admin, Map.put(fields, :api_key, "sk-new-key"))
    assert reload(connection).api_key == "sk-new-key"

    visit(:put, path, ctx.admin, Map.put(fields, :clear_api_key, true))
    refute AiConnection.api_key?(reload(connection))
  end

  test "deletes a connection and clears it as the default", ctx do
    connection = connection!()
    Settings.save(%{"ai_default_connection_id" => connection.id})

    assert visit(:delete, @base <> "/connections/#{connection.id}", ctx.admin).status in [
             302,
             303
           ]

    assert connections() == []
    assert Settings.get("ai_default_connection_id") == nil
  end

  test "tests a saved connection with a one-line prompt and never returns the key", ctx do
    fake_always(
      {200, %{"model" => "gpt-test", "choices" => [%{"message" => %{"content" => "OK"}}]}}
    )

    connection = connection!()

    conn = send_json(:post, @base <> "/test", ctx.admin, %{connection_id: connection.id})
    body = json!(conn)

    assert body["ok"] == true
    assert body["model"] == "gpt-test"
    assert body["message"] =~ ~r/^Connected\. The model answered in \d+ ms\.$/
    refute conn.resp_body =~ @key

    [request] = requests()
    assert request.headers["authorization"] == "Bearer " <> @key
    assert Enum.at(request.body["messages"], 1)["content"] =~ "OK"
    assert Escalated.repo().aggregate(AiRequest, :count) == 0
  end

  test "tests unsaved form values, using the saved key when the form leaves it blank", ctx do
    fake_always({200, %{"content" => [%{"type" => "text", "text" => "OK"}]}})

    connection =
      connection!(%{
        name: "Anthropic",
        driver: "anthropic",
        base_url: "https://api.anthropic.com",
        model: "claude-old"
      })

    body =
      send_json(:post, @base <> "/test", ctx.admin, %{
        connection_id: connection.id,
        driver: "anthropic",
        base_url: "https://api.anthropic.com/v1",
        model: "claude-test",
        api_key: ""
      })
      |> json!()

    assert body["ok"] == true

    [request] = requests()
    assert request.url == "https://api.anthropic.com/v1/messages"
    assert request.headers["x-api-key"] == @key
    assert request.body["model"] == "claude-test"

    # The saved connection itself did not change.
    assert reload(connection).model == "claude-old"
  end

  test "reports the provider error from a test", ctx do
    fake_always({404, %{"error" => %{"message" => "The model `gpt-nope` does not exist"}}})

    body =
      send_json(:post, @base <> "/test", ctx.admin, %{
        driver: "openai_compatible",
        base_url: "https://api.openai.com/v1",
        model: "gpt-nope",
        api_key: "sk-x"
      })
      |> json!()

    assert body == %{
             "ok" => false,
             "message" => "The provider answered 404: The model `gpt-nope` does not exist"
           }
  end

  test "asks for a model before testing", ctx do
    conn =
      send_json(:post, @base <> "/test", ctx.admin, %{
        driver: "openai_compatible",
        base_url: "https://api.openai.com/v1"
      })

    assert json!(conn, 422)["message"] =~ "model"
    assert requests() == []
  end

  test "fetches the model list from either driver", ctx do
    fake_always(fn request ->
      body =
        if String.starts_with?(request.url, "https://api.anthropic.com/v1/models"),
          do: %{"data" => [%{"id" => "claude-z"}, %{"id" => "claude-a"}]},
          else: %{"data" => [%{"id" => "gpt-b"}, %{"id" => "gpt-a"}, %{"id" => "gpt-a"}]}

      {:ok, %{status: 200, body: Jason.encode!(body)}}
    end)

    connection = connection!()

    assert :post
           |> send_json(@base <> "/models", ctx.admin, %{connection_id: connection.id})
           |> json!() == %{"models" => ["gpt-a", "gpt-b"]}

    assert :post
           |> send_json(@base <> "/models", ctx.admin, %{
             driver: "anthropic",
             base_url: "https://api.anthropic.com",
             api_key: "sk-ant-x"
           })
           |> json!() == %{"models" => ["claude-a", "claude-z"]}

    [openai, anthropic] = requests()
    assert openai.method == :get
    assert openai.url == "https://api.openai.com/v1/models"
    assert anthropic.method == :get
    assert anthropic.url == "https://api.anthropic.com/v1/models?limit=1000"
    assert anthropic.headers["x-api-key"] == "sk-ant-x"
    assert anthropic.headers["anthropic-version"] == "2023-06-01"
  end

  test "answers 422 when the model list cannot be fetched", ctx do
    fake_always({502, "<html>Bad gateway</html>"})

    conn =
      send_json(:post, @base <> "/models", ctx.admin, %{
        driver: "openai_compatible",
        base_url: "https://example.test/v1"
      })

    assert json!(conn, 422) == %{"message" => "The provider answered 502."}
  end

  test "lists the last 100 requests without their content", ctx do
    connection = connection!()
    agent = host_user!(%{name: "Agent Smith", is_agent: true})

    for _ <- 1..101 do
      Escalated.repo().insert!(%AiRequest{
        user_id: agent.id,
        ai_connection_id: connection.id,
        feature: "summarize",
        model: "gpt-test",
        input_tokens: 10,
        output_tokens: 5,
        duration_ms: 400,
        status: "success",
        prompt: "PROMPT TEXT",
        response: "RESPONSE TEXT"
      })
    end

    conn = send_json(:get, @base <> "/usage", ctx.admin)
    %{"data" => rows} = json!(conn)

    assert length(rows) == 100

    assert Map.take(hd(rows), ~w(agent feature connection model input_tokens output_tokens
                                  duration_ms status error)) == %{
             "agent" => "Agent Smith",
             "feature" => "summarize",
             "connection" => "OpenAI",
             "model" => "gpt-test",
             "input_tokens" => 10,
             "output_tokens" => 5,
             "duration_ms" => 400,
             "status" => "success",
             "error" => nil
           }

    refute conn.resp_body =~ "PROMPT TEXT"
    refute conn.resp_body =~ "RESPONSE TEXT"
  end

  test "keeps agents out of the admin AI routes", _ctx do
    agent = host_user!(%{name: "Agent", is_agent: true})
    connection = connection!()

    assert visit(:get, @base, agent).status == 403
    assert send_json(:post, @base, agent, %{ai_enabled: true}).status == 403

    assert send_json(:post, @base <> "/test", agent, %{connection_id: connection.id}).status ==
             403

    assert send_json(:post, @base <> "/models", agent, %{connection_id: connection.id}).status ==
             403

    assert send_json(:get, @base <> "/usage", agent).status == 403
    assert send_json(:delete, @base <> "/connections/#{connection.id}", agent).status == 403

    assert requests() == []
    assert length(connections()) == 1
  end

  test "never sends a saved key to a different server without the key being typed again",
       ctx do
    connection = connection!()
    path = @base <> "/connections/#{connection.id}"
    fields = %{name: "OpenAI", driver: "openai_compatible", model: "gpt-test", is_active: true}

    conn =
      send_json(:post, @base <> "/test", ctx.admin, %{
        connection_id: connection.id,
        base_url: "https://attacker.example/v1"
      })

    assert json!(conn, 422) == %{
             "message" => "Enter the API key again when you change the server it is sent to."
           }

    conn =
      send_json(:post, @base <> "/models", ctx.admin, %{
        connection_id: connection.id,
        base_url: "https://attacker.example/v1"
      })

    assert conn.status == 422

    assert %{"api_key" => _} =
             errors(
               send_json(
                 :put,
                 path,
                 ctx.admin,
                 Map.put(fields, :base_url, "https://attacker.example/v1")
               )
             )

    assert reload(connection).base_url == "https://api.openai.com/v1"
    assert requests() == []

    # A new path on the same server keeps the key, and so does a new key on a new server.
    assert visit(:put, path, ctx.admin, Map.put(fields, :base_url, "https://api.openai.com/v2")).status in [
             302,
             303
           ]

    assert reload(connection).api_key == @key

    assert visit(
             :put,
             path,
             ctx.admin,
             Map.merge(fields, %{base_url: "https://other.example/v1", api_key: "sk-other"})
           ).status in [302, 303]

    assert reload(connection).api_key == "sk-other"
  end
end
