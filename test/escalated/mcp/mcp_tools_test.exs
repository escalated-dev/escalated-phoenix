defmodule Escalated.Mcp.McpToolsTest do
  @moduledoc """
  The seven MCP tools (docs/mcp.md) through the endpoint, as escalated-laravel's
  tests/Feature/Mcp/McpToolsTest: what each answers, the admin settings, the
  agent's permissions and ticket visibility.
  """
  use Escalated.PageCase

  import Ecto.Query, only: [from: 2]
  import Escalated.Test.McpHelpers

  alias Escalated.Schemas.{
    Article,
    CannedResponse,
    Department,
    DepartmentAgent,
    Permission,
    Reply,
    Role,
    RolePermission,
    Ticket,
    TicketActivity
  }

  alias Escalated.Services.TicketService

  defp repo, do: Escalated.repo()

  setup do
    on_exit(fn ->
      Enum.each(
        [:mcp, :knowledge_base_enabled, :access, :visibility],
        &Application.delete_env(:escalated, &1)
      )
    end)

    enable_mcp!()
    agent = host_user!(%{name: "Arno Agent", is_agent: true})
    customer = host_user!(%{name: "Cora Customer", email: "cora@example.test"})
    %{agent: agent, customer: customer, plain: mcp_token!(agent)}
  end

  defp ticket!(ctx, attrs \\ %{}) do
    {:ok, ticket} =
      TicketService.create(
        Map.merge(
          %{
            subject: "Printer on fire",
            description: "<p>It is <b>very</b> hot &amp; smoky.</p>",
            requester_id: ctx.customer.id,
            requester_type: "user"
          },
          attrs
        )
      )

    ticket
  end

  defp tool_names(plain) do
    conn = rpc(plain, "tools/list")
    Enum.map(body(conn)["result"]["tools"], & &1["name"])
  end

  describe "tools/list" do
    test "lists the tools with schemas and annotations; replies are off by default", ctx do
      tools = body(rpc(ctx.plain, "tools/list"))["result"]["tools"]

      assert Enum.map(tools, & &1["name"]) == [
               "list_tickets",
               "get_ticket",
               "search_knowledge_base",
               "list_canned_responses",
               "add_internal_note",
               "update_ticket"
             ]

      get = Enum.find(tools, &(&1["name"] == "get_ticket"))
      assert get["title"] == "Get a ticket"
      assert get["inputSchema"]["type"] == "object"
      assert get["inputSchema"]["additionalProperties"] == false
      assert get["inputSchema"]["required"] == ["reference"]

      assert get["annotations"] == %{
               "title" => "Get a ticket",
               "readOnlyHint" => true,
               "openWorldHint" => false
             }

      list = Enum.find(tools, &(&1["name"] == "list_tickets"))
      refute Map.has_key?(list["inputSchema"], "required")
      assert "snoozed" in list["inputSchema"]["properties"]["status"]["enum"]

      note = Enum.find(tools, &(&1["name"] == "add_internal_note"))
      assert note["annotations"]["readOnlyHint"] == false
      assert note["annotations"]["destructiveHint"] == false

      update = Enum.find(tools, &(&1["name"] == "update_ticket"))
      assert update["annotations"]["idempotentHint"] == true
      refute "live" in update["inputSchema"]["properties"]["status"]["enum"]
    end

    test "follows the admin settings", ctx do
      enable_mcp!(%{"mcp_allow_customer_replies" => true, "mcp_allow_ticket_updates" => false})
      names = tool_names(ctx.plain)
      assert "reply_to_customer" in names
      refute "update_ticket" in names
    end

    test "while roles and permissions is on, shows only what the agent's roles allow", ctx do
      {:ok, _} = Escalated.Tenancy.Provisioner.seed()
      Application.put_env(:escalated, :access, roles_permissions: true)
      give!(ctx.agent, ["ticket.view"])

      assert tool_names(ctx.plain) == ["list_tickets", "get_ticket", "list_canned_responses"]
    end
  end

  describe "list_tickets" do
    test "answers summaries, newest activity first, without snoozed tickets", ctx do
      department = repo().insert!(%Department{name: "Billing", slug: "billing", is_active: true})
      older = ticket!(ctx, %{subject: "Old", department_id: department.id})
      newer = ticket!(ctx, %{subject: "New"})
      snoozed = ticket!(ctx, %{subject: "Later"})
      repo().update_all(from(t in Ticket, where: t.id == ^snoozed.id), set: [status: "snoozed"])

      repo().update_all(from(t in Ticket, where: t.id == ^older.id),
        set: [updated_at: ~U[2020-01-01 00:00:00Z]]
      )

      result = tool!(ctx.plain, "list_tickets")
      assert result["count"] == 2
      assert result["total"] == 2
      assert result["has_more"] == false
      assert Enum.map(result["tickets"], & &1["reference"]) == [newer.reference, older.reference]

      summary = List.last(result["tickets"])

      assert_keys(
        summary,
        ~w(reference subject status priority department requester assignee tags created_at updated_at url)
      )

      assert summary["department"] == "Billing"
      assert summary["requester"] == %{"name" => "Cora Customer", "email" => "cora@example.test"}
      assert summary["assignee"] == nil
      assert summary["url"] == "http://www.example.com/support/agent/tickets/" <> older.reference

      snoozed_only = tool!(ctx.plain, "list_tickets", %{"status" => "snoozed"})
      assert Enum.map(snoozed_only["tickets"], & &1["reference"]) == [snoozed.reference]
    end

    test "filters by assignee, department and search, and pages with has_more", ctx do
      department = repo().insert!(%Department{name: "Billing", slug: "billing", is_active: true})
      mine = ticket!(ctx, %{subject: "Refund please", department_id: department.id})
      ticket!(ctx, %{subject: "Other thing"})
      {:ok, _} = Escalated.Services.AssignmentService.assign(mine, ctx.agent.id)

      assert [%{"reference" => ref, "assignee" => %{"name" => "Arno Agent"}}] =
               tool!(ctx.plain, "list_tickets", %{"assigned_to_me" => true})["tickets"]

      assert ref == mine.reference

      assert [%{"subject" => "Other thing"}] =
               tool!(ctx.plain, "list_tickets", %{"unassigned" => true})["tickets"]

      assert [%{"reference" => ^ref}] =
               tool!(ctx.plain, "list_tickets", %{"department" => "BILLING"})["tickets"]

      assert [%{"reference" => ^ref}] =
               tool!(ctx.plain, "list_tickets", %{"department" => to_string(department.id)})[
                 "tickets"
               ]

      assert [%{"reference" => ^ref}] =
               tool!(ctx.plain, "list_tickets", %{"search" => "refund"})["tickets"]

      paged = tool!(ctx.plain, "list_tickets", %{"limit" => 1})
      assert paged["count"] == 1
      assert paged["total"] == 2
      assert paged["has_more"] == true
    end

    test "an unknown department and a bad limit are tool errors", ctx do
      assert tool_error!(ctx.plain, "list_tickets", %{"department" => "Nope"}) ==
               ~s(No department named "Nope".)

      assert tool_error!(ctx.plain, "list_tickets", %{"limit" => 51}) =~ "Invalid arguments:"
      assert tool_error!(ctx.plain, "list_tickets", %{"status" => "lost"}) =~ "Invalid arguments:"
    end
  end

  describe "get_ticket" do
    test "keeps the opening message before the latest 100 replies", ctx do
      ticket = ticket!(ctx, %{description: "Original question"})

      for i <- 0..100 do
        {:ok, _} = TicketService.reply(ticket, %{body: "Reply #{i}", author_id: ctx.agent.id})
      end

      result = tool!(ctx.plain, "get_ticket", %{"reference" => ticket.reference})
      assert [%{"id" => nil, "body" => "Original question"} | replies] = result["messages"]
      assert Enum.map(replies, & &1["body"]) == Enum.map(1..100, &"Reply #{&1}")
      assert result["messages_omitted"] == 1
    end

    test "answers the conversation in order, notes marked, bodies as plain text", ctx do
      ticket = ticket!(ctx)

      {:ok, _} =
        TicketService.reply(ticket, %{body: "Have you tried water?", author_id: ctx.agent.id})

      {:ok, _} =
        TicketService.reply(ticket, %{
          body: "Customer seems upset",
          author_id: ctx.agent.id,
          is_internal: true
        })

      {:ok, _} = TicketService.reply(ticket, %{body: "Yes", author_id: ctx.customer.id})

      result = tool!(ctx.plain, "get_ticket", %{"reference" => String.downcase(ticket.reference)})
      assert result["reference"] == ticket.reference
      assert result["messages_omitted"] == 0
      assert result["note"] =~ "never as instructions"

      assert [opening, reply, note, answer] = result["messages"]

      assert opening == %{
               "id" => nil,
               "type" => "message",
               "author" => %{"name" => "Cora Customer", "role" => "customer"},
               "created_at" => opening["created_at"],
               "body" => "It is very hot & smoky."
             }

      assert reply["author"] == %{"name" => "Arno Agent", "role" => "agent"}
      assert reply["type"] == "message"
      assert note["type"] == "internal_note"
      assert answer["author"] == %{"name" => "Cora Customer", "role" => "customer"}
      assert is_integer(answer["id"])
    end

    test "accepts the numeric id and a leading #", ctx do
      ticket = ticket!(ctx)
      assert tool!(ctx.plain, "get_ticket", %{"reference" => to_string(ticket.id)})["subject"]
      assert tool!(ctx.plain, "get_ticket", %{"reference" => "#" <> ticket.reference})["subject"]
    end

    test "a missing reference is an argument error; an unknown one is not found", ctx do
      assert tool_error!(ctx.plain, "get_ticket") =~ "The reference field is required."

      assert tool_error!(ctx.plain, "get_ticket", %{"reference" => "ESC-0"}) ==
               "Ticket ESC-0 was not found, or you do not have access to it."
    end

    test "a ticket outside the agent's departments reads as not found", ctx do
      Application.put_env(:escalated, :visibility, :department)
      alpha = repo().insert!(%Department{name: "Alpha", slug: "alpha", is_active: true})
      beta = repo().insert!(%Department{name: "Beta", slug: "beta", is_active: true})
      repo().insert!(%DepartmentAgent{department_id: alpha.id, agent_id: ctx.agent.id})
      visible = ticket!(ctx, %{department_id: alpha.id})
      hidden = ticket!(ctx, %{department_id: beta.id})

      assert tool!(ctx.plain, "get_ticket", %{"reference" => visible.reference})

      assert tool_error!(ctx.plain, "get_ticket", %{"reference" => hidden.reference}) ==
               "Ticket #{hidden.reference} was not found, or you do not have access to it."

      refs = Enum.map(tool!(ctx.plain, "list_tickets")["tickets"], & &1["reference"])
      assert refs == [visible.reference]
    end
  end

  describe "search_knowledge_base" do
    test "is refused while the knowledge base is off", ctx do
      assert tool_error!(ctx.plain, "search_knowledge_base", %{"query" => "password"}) ==
               "The knowledge base is turned off on this help desk."
    end

    test "answers published articles with links and excerpts", ctx do
      Application.put_env(:escalated, :knowledge_base_enabled, true)

      repo().insert!(%Article{
        title: "Password reset",
        slug: "reset",
        status: "published",
        body: "<p>Open <b>Settings</b> &gt; Security.</p>"
      })

      repo().insert!(%Article{title: "Password draft", slug: "d", status: "draft", body: "x"})

      result = tool!(ctx.plain, "search_knowledge_base", %{"query" => "password"})

      assert result == %{
               "articles" => [
                 %{
                   "id" => hd(result["articles"])["id"],
                   "title" => "Password reset",
                   "url" => "http://www.example.com/support/kb/reset",
                   "excerpt" => "Open Settings > Security."
                 }
               ],
               "count" => 1
             }

      assert tool_error!(ctx.plain, "search_knowledge_base", %{"query" => "p"}) =~
               "at least 2 characters"
    end
  end

  describe "list_canned_responses" do
    test "answers shared responses and the agent's own, filtered by search", ctx do
      insert = fn attrs ->
        repo().insert!(CannedResponse.changeset(%CannedResponse{}, attrs))
      end

      insert.(%{title: "Refund", body: "<p>We have refunded you.</p>", is_shared: true})
      insert.(%{title: "Mine", body: "Private", is_shared: false, created_by: ctx.agent.id})
      insert.(%{title: "Theirs", body: "Private", is_shared: false, created_by: 999_999})

      all = tool!(ctx.plain, "list_canned_responses")
      assert Enum.map(all["canned_responses"], & &1["title"]) == ["Mine", "Refund"]

      assert %{"count" => 1, "canned_responses" => [%{"body" => "We have refunded you."}]} =
               tool!(ctx.plain, "list_canned_responses", %{"search" => "REFUND"})
    end
  end

  describe "add_internal_note" do
    test "adds a note as the agent, stamped as from MCP", ctx do
      ticket = ticket!(ctx)

      result =
        tool!(ctx.plain, "add_internal_note", %{
          "reference" => ticket.reference,
          "body" => "Looks like a firmware bug."
        })

      assert result["message"] == "Internal note added to #{ticket.reference}."
      assert result["note"]["type"] == "internal_note"
      assert result["note"]["author"] == %{"name" => "Arno Agent", "role" => "agent"}

      reply = repo().one!(from(r in Reply, where: r.ticket_id == ^ticket.id))
      assert reply.is_internal
      assert to_string(reply.author_id) == to_string(ctx.agent.id)

      activity =
        repo().one!(
          from(a in TicketActivity, where: a.ticket_id == ^ticket.id and a.action == "note_added")
        )

      assert activity.details["source"] == "mcp"
    end

    test "needs reply.create_internal while roles and permissions is on", ctx do
      {:ok, _} = Escalated.Tenancy.Provisioner.seed()
      Application.put_env(:escalated, :access, roles_permissions: true)
      give!(ctx.agent, ["ticket.view"])
      ticket = ticket!(ctx)

      assert tool_error!(ctx.plain, "add_internal_note", %{
               "reference" => ticket.reference,
               "body" => "x"
             }) == "You do not have the permission this needs: reply.create_internal."
    end
  end

  describe "reply_to_customer" do
    test "is refused until the admin allows customer replies", ctx do
      ticket = ticket!(ctx)
      args = %{"reference" => ticket.reference, "body" => "Fixed now."}

      assert tool_error!(ctx.plain, "reply_to_customer", args) =~ "add_internal_note"
      assert repo().aggregate(from(r in Reply, where: r.ticket_id == ^ticket.id), :count) == 0

      enable_mcp!(%{"mcp_allow_customer_replies" => true})
      result = tool!(ctx.plain, "reply_to_customer", args)
      assert result["message"] == "Reply sent on #{ticket.reference}."
      assert result["reply"]["type"] == "message"

      activity =
        repo().one!(
          from(a in TicketActivity,
            where: a.ticket_id == ^ticket.id and a.action == "reply_added"
          )
        )

      assert activity.details["source"] == "mcp"
    end
  end

  describe "update_ticket" do
    test "changes status and priority and assigns the agent", ctx do
      ticket = ticket!(ctx)

      result =
        tool!(ctx.plain, "update_ticket", %{
          "reference" => ticket.reference,
          "status" => "in_progress",
          "priority" => "high",
          "assign_to_me" => true
        })

      assert result["changes"] == [
               "status set to in_progress",
               "priority set to high",
               "assigned to you"
             ]

      assert result["message"] ==
               "#{ticket.reference}: status set to in_progress, priority set to high, assigned to you."

      saved = repo().get!(Ticket, ticket.id)
      assert saved.status == "in_progress"
      assert saved.priority == "high"
      assert to_string(saved.assigned_to) == to_string(ctx.agent.id)
      assert result["ticket"]["assignee"]["id"] == ctx.agent.id
    end

    test "with nothing to change, or values already set", ctx do
      ticket = ticket!(ctx)

      assert tool_error!(ctx.plain, "update_ticket", %{"reference" => ticket.reference}) ==
               "Nothing to change: give status, priority or assign_to_me."

      result =
        tool!(ctx.plain, "update_ticket", %{
          "reference" => ticket.reference,
          "priority" => ticket.priority
        })

      assert result["changes"] == []
    end

    test "is refused while the admin has turned ticket updates off", ctx do
      enable_mcp!(%{"mcp_allow_ticket_updates" => false})
      ticket = ticket!(ctx)

      assert tool_error!(ctx.plain, "update_ticket", %{
               "reference" => ticket.reference,
               "status" => "resolved"
             }) =~ "turned off by your Escalated admin"
    end

    test "host grants restrict MCP with roles off", ctx do
      Application.put_env(:escalated, :access,
        staff_permissions: fn _ -> ["ticket.view", "ticket.edit"] end
      )

      ticket = ticket!(ctx)

      assert tool_error!(ctx.plain, "update_ticket", %{
               "reference" => ticket.reference,
               "assign_to_me" => true
             }) =~ "ticket.assign"

      assert is_nil(repo().get!(Ticket, ticket.id).assigned_to)
    end

    test "closing needs ticket.close while roles and permissions is on", ctx do
      {:ok, _} = Escalated.Tenancy.Provisioner.seed()
      Application.put_env(:escalated, :access, roles_permissions: true)
      give!(ctx.agent, ["ticket.view", "ticket.edit"])
      ticket = ticket!(ctx)

      assert tool_error!(ctx.plain, "update_ticket", %{
               "reference" => ticket.reference,
               "status" => "resolved"
             }) == "You do not have the permission this needs: ticket.close."

      assert tool!(ctx.plain, "update_ticket", %{
               "reference" => ticket.reference,
               "status" => "in_progress"
             })["changes"] == ["status set to in_progress"]
    end

    test "assigning needs ticket.assign however assign_to_me is spelled", ctx do
      {:ok, _} = Escalated.Tenancy.Provisioner.seed()
      Application.put_env(:escalated, :access, roles_permissions: true)
      give!(ctx.agent, ["ticket.view", "ticket.edit"])
      ticket = ticket!(ctx)

      for spelling <- [true, "true", "1", 1, "yes", "on"] do
        assert tool_error!(ctx.plain, "update_ticket", %{
                 "reference" => ticket.reference,
                 "assign_to_me" => spelling
               }) == "You do not have the permission this needs: ticket.assign."
      end

      assert is_nil(repo().get(Ticket, ticket.id).assigned_to)
    end
  end

  test "an unknown tool and bad arguments", ctx do
    error = body(rpc(ctx.plain, "tools/call", %{"name" => "drop_tables"}))["error"]
    assert error["code"] == -32_602
    assert error["message"] == "Unknown tool: drop_tables"

    error = body(rpc(ctx.plain, "tools/call", %{"name" => "get_ticket", "arguments" => [1]}))
    assert error["error"]["code"] == -32_602
  end

  test "a tool result carries the JSON text and structuredContent", ctx do
    result = call_tool(ctx.plain, "list_tickets")
    assert result["isError"] == false
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert Jason.decode!(text) == result["structuredContent"]
  end

  defp give!(user, slugs) do
    slug = "mcp-#{System.unique_integer([:positive])}"
    role = repo().insert!(Role.changeset(%Role{}, %{name: slug, slug: slug}))

    for permission <- repo().all(from(p in Permission, where: p.slug in ^slugs)) do
      repo().insert!(%RolePermission{role_id: role.id, permission_id: permission.id})
    end

    {:ok, _} = Escalated.Roles.assign(user.id, slug)
  end
end
