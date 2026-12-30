defmodule Escalated.Controllers.AgentEmailReplyTest do
  @moduledoc """
  Agent reply by email, end to end through the inbound controller, the real
  repo and the notification mailer: a staff member answers a notification
  from their own mailbox and the reply posts on the ticket as them, or is
  rejected. Ported from escalated-laravel's AgentEmailReplyTest and
  ReopenOnEmailReplyTest.
  """
  use Escalated.DataCase, async: false

  import Ecto.Query
  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test

  alias Ecto.Adapters.SQL.Sandbox
  alias Escalated.Controllers.InboundEmailController
  alias Escalated.HostTestRepo
  alias Escalated.Schemas.{Department, DepartmentAgent, Reply, Ticket}
  alias Escalated.Services.Email.{MessageIdUtil, SenderAuthentication}
  alias Escalated.Services.{SettingsService, TicketService}
  alias Escalated.Test.HostUser

  @secret "agent-reply-test-secret"
  @domain "support.example.com"
  @fixtures Path.expand("../../fixtures/email-replies", __DIR__)

  defmodule StubParser do
    @moduledoc false
    def name, do: "stub"
    def parse(_params), do: {:ok, Process.get(:agent_email_reply_message)}
  end

  # Counts in the calling process, so each test starts from zero.
  defmodule Limiter do
    @moduledoc false
    def check(bucket, key, max, _window_ms) do
      count = Process.get({__MODULE__, bucket, key}, 0)
      Process.put({__MODULE__, bucket, key}, count + 1)
      if count < max, do: :allow, else: {:deny, 1000}
    end
  end

  @keys [
    :user_repo,
    :user_schema,
    :agent_check,
    :access_user_resolver,
    :visibility,
    :email_domain,
    :email_inbound_secret,
    :inbound_parsers,
    :notification_delivery,
    :notification_sync,
    :rate_limit_backend,
    :agent_replies,
    :reopen_on_reply,
    :strip_quoted_requester_replies
  ]

  setup do
    previous = Map.new(@keys, &{&1, Application.fetch_env(:escalated, &1)})

    :ok = Sandbox.checkout(HostTestRepo)
    Sandbox.mode(HostTestRepo, {:shared, self()})

    test_pid = self()
    Application.put_env(:escalated, :user_repo, HostTestRepo)
    Application.put_env(:escalated, :user_schema, HostUser)
    Application.put_env(:escalated, :agent_check, &Map.get(&1, :is_agent, false))
    Application.put_env(:escalated, :email_domain, @domain)
    Application.put_env(:escalated, :email_inbound_secret, @secret)
    Application.put_env(:escalated, :inbound_parsers, [StubParser])
    Application.put_env(:escalated, :notification_sync, true)
    Application.put_env(:escalated, :notification_delivery, &send(test_pid, {:mail, &1}))
    Application.put_env(:escalated, :rate_limit_backend, Limiter)

    # The authserv-id dmarc_pass/0 writes: our own receiving server.
    Application.put_env(:escalated, :agent_replies,
      enabled: true,
      trusted_authserv_ids: ["mx.support.example.com"]
    )

    Application.delete_env(:escalated, :visibility)
    Application.delete_env(:escalated, :reopen_on_reply)
    Application.delete_env(:escalated, :strip_quoted_requester_replies)

    on_exit(fn ->
      Sandbox.checkin(HostTestRepo)

      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:escalated, key, value)
        {key, :error} -> Application.delete_env(:escalated, key)
      end)
    end)

    customer = HostTestRepo.insert!(%HostUser{name: "Sam Customer", email: "sam@customer.test"})

    agent =
      HostTestRepo.insert!(%HostUser{
        name: "Dana Agent",
        email: "dana@example.com",
        is_agent: true
      })

    {:ok, ticket} =
      TicketService.create(%{
        subject: "Printer on fire",
        description: "It is smoking.",
        requester_id: customer.id,
        requester_type: "user"
      })

    mails()
    %{customer: customer, agent: agent, ticket: ticket}
  end

  # ---------- helpers ----------

  defp dmarc_pass(domain \\ "example.com"),
    do:
      SenderAuthentication.from_authentication_results(
        "mx.support.example.com; dmarc=pass header.from=#{domain}"
      )

  defp agent_address(ticket, user),
    do: MessageIdUtil.build_agent_reply_to(ticket.id, user.id, @secret, @domain)

  defp agent_email(to, overrides \\ %{}) do
    Map.merge(
      %{
        from_email: "dana@example.com",
        from_name: "Dana Agent",
        to_email: to,
        subject: "RE: Printer on fire",
        body_text: "The replacement ships Monday.",
        body_html: nil,
        headers: %{},
        authentication: dmarc_pass()
      },
      overrides
    )
  end

  defp deliver(message) do
    Process.put(:agent_email_reply_message, message)

    conn =
      :post
      |> conn("/support/webhook/email/inbound", %{"adapter" => "stub"})
      |> put_req_header("x-escalated-inbound-secret", @secret)
      |> InboundEmailController.inbound(%{"adapter" => "stub"})

    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  defp replies(ticket),
    do: Escalated.repo().all(from(r in Reply, where: r.ticket_id == ^ticket.id))

  defp all_replies, do: Escalated.repo().all(Reply)
  defp ticket_count, do: Escalated.repo().aggregate(Ticket, :count)
  defp reload(ticket), do: Escalated.repo().get!(Ticket, ticket.id)

  defp mails(acc \\ []) do
    receive do
      {:mail, mail} -> mails([mail | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp notices(mails), do: Enum.filter(mails, &(&1.subject =~ "did not post"))

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  defp put_agent_replies(overrides) do
    Application.put_env(
      :escalated,
      :agent_replies,
      Keyword.merge(Application.get_env(:escalated, :agent_replies), overrides)
    )
  end

  defp with_status(ticket, status) do
    {:ok, ticket} = TicketService.transition_status(ticket, status)
    mails()
    ticket
  end

  # ---------- posting ----------

  test "posts an agent reply on the ticket and mails the customer once", ctx do
    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))

    assert body["status"] == "matched"
    assert body["ticket_id"] == ctx.ticket.id
    [reply] = all_replies()
    assert body["reply_id"] == reply.id
    assert reply.ticket_id == ctx.ticket.id
    assert to_string(reply.author_id) == to_string(ctx.agent.id)
    refute reply.is_internal
    assert reply.body == "The replacement ships Monday."
    assert ticket_count() == 1

    sent = mails()
    assert [%{to: "sam@customer.test"} = mail] = sent
    assert mail.text_body =~ "The replacement ships Monday."
    assert notices(sent) == []
  end

  test "finds the agent address in Delivered-To when the parser reports another recipient", ctx do
    body =
      deliver(
        agent_email("support@#{@domain}", %{
          headers: %{"Delivered-To" => agent_address(ctx.ticket, ctx.agent)}
        })
      )

    assert body["status"] == "matched"
    assert length(all_replies()) == 1
  end

  test "keeps today's behaviour for an agent writing to the requester address", ctx do
    requester_address = MessageIdUtil.build_reply_to(ctx.ticket.id, @secret, @domain)

    body = deliver(agent_email(requester_address))

    assert body["status"] == "created"
    assert body["ticket_id"] != ctx.ticket.id
    assert ticket_count() == 2
    assert replies(ctx.ticket) == []
  end

  # ---------- rejections ----------

  test "rejects a reply from another From address and tells the agent at their stored address",
       ctx do
    body =
      deliver(
        agent_email(agent_address(ctx.ticket, ctx.agent), %{from_email: "attacker@evil.test"})
      )

    assert body["status"] == "rejected"
    assert body["reason"] == "sender_mismatch"
    assert ticket_count() == 1
    assert all_replies() == []

    sent = mails()
    assert [notice] = notices(sent)
    assert notice.to == "dana@example.com"
    assert notice.headers["Auto-Submitted"] == "auto-generated"
    assert notice.reply_to == nil
    assert notice.text_body =~ "does not match your account"
    refute Enum.any?(sent, &(&1.to in ["sam@customer.test", "attacker@evil.test"]))
  end

  test "rejects a reply that fails DMARC while authentication is required", ctx do
    failed =
      SenderAuthentication.from_authentication_results(
        "mx.support.example.com; spf=fail smtp.mailfrom=example.com; dkim=none; dmarc=fail header.from=example.com"
      )

    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent), %{authentication: failed}))

    assert body["reason"] == "not_authenticated"
    assert all_replies() == []
    assert ticket_count() == 1
    assert [_] = notices(mails())
  end

  test "rejects a reply with no authentication results while authentication is required", ctx do
    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent), %{authentication: nil}))

    assert body["status"] == "rejected"
    assert body["reason"] == "not_authenticated"
  end

  test "rejects header results while no trusted authserv-id is configured, and says setup is unfinished",
       ctx do
    put_agent_replies(trusted_authserv_ids: [])

    # A passing header, as the sender could have written it themselves.
    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))

    assert body["reason"] == "authentication_not_configured"
    assert all_replies() == []
    assert ticket_count() == 1
    assert [notice] = notices(mails())
    assert notice.text_body =~ "An administrator needs to finish the setup"
  end

  test "accepts header results from a trusted authserv-id set on the admin settings page", ctx do
    put_agent_replies(trusted_authserv_ids: [])

    SettingsService.set(
      "agent_replies_trusted_authserv_ids",
      "mx.other.test, MX.Support.Example.com"
    )

    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["status"] == "matched"
    assert length(all_replies()) == 1
  end

  test "rejects header results from an authserv-id that is not trusted", ctx do
    forged =
      SenderAuthentication.from_authentication_results(
        "mx.attacker.test; dmarc=pass header.from=example.com"
      )

    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent), %{authentication: forged}))

    assert body["reason"] == "not_authenticated"
    assert all_replies() == []
  end

  test "accepts SES verdicts with no trusted authserv-id configured", ctx do
    put_agent_replies(trusted_authserv_ids: [])

    ses =
      SenderAuthentication.from_ses_receipt(
        %{
          "spfVerdict" => %{"status" => "PASS"},
          "dkimVerdict" => %{"status" => "PASS"},
          "dmarcVerdict" => %{"status" => "PASS"}
        },
        "dana@example.com"
      )

    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent), %{authentication: ses}))

    assert body["status"] == "matched"
    assert length(all_replies()) == 1
  end

  test "accepts an unauthenticated reply when authentication is not required", ctx do
    put_agent_replies(require_authentication: false)

    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent), %{authentication: nil}))

    assert body["status"] == "matched"
    assert length(all_replies()) == 1
  end

  test "rejects a tampered or re-pointed address without a notice", ctx do
    other =
      HostTestRepo.insert!(%HostUser{name: "Other", email: "other@example.com", is_agent: true})

    address = agent_address(ctx.ticket, ctx.agent)

    for forged <- [
          Regex.replace(~r/\.[a-f0-9]{16}@/, address, ".0123456789abcdef@"),
          String.replace(address, ".a#{ctx.agent.id}.", ".a#{other.id}."),
          String.replace(address, "reply+#{ctx.ticket.id}.", "reply+#{ctx.ticket.id + 1}.")
        ] do
      body = deliver(agent_email(forged))

      assert body["status"] == "rejected"
      assert body["reason"] == "invalid_address"
    end

    assert ticket_count() == 1
    assert all_replies() == []
    assert notices(mails()) == []
  end

  test "rejects an address naming a user who does not exist, without a notice", ctx do
    address = MessageIdUtil.build_agent_reply_to(ctx.ticket.id, 999_999, @secret, @domain)

    assert deliver(agent_email(address))["reason"] == "unknown_user"
    assert notices(mails()) == []
  end

  test "rejects a reply to a ticket that no longer exists, and says so", ctx do
    address =
      MessageIdUtil.build_agent_reply_to(ctx.ticket.id + 100, ctx.agent.id, @secret, @domain)

    body = deliver(agent_email(address))

    assert body["reason"] == "ticket_not_found"
    assert ticket_count() == 1
    assert [notice] = notices(mails())
    assert notice.subject == "Your reply to ##{ctx.ticket.id + 100} did not post"
  end

  test "rejects a reply from an agent who lost access to the ticket's department", ctx do
    Application.put_env(:escalated, :visibility, :department)
    department = Escalated.repo().insert!(Department.changeset(%Department{}, %{name: "Billing"}))

    ctx.ticket
    |> Ticket.changeset(%{department_id: department.id})
    |> Escalated.repo().update!()

    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))

    assert body["reason"] == "no_access"
    assert all_replies() == []
    assert [_] = notices(mails())

    # Back in the department, the same kind of reply posts.
    Escalated.repo().insert!(%DepartmentAgent{
      department_id: department.id,
      agent_id: ctx.agent.id
    })

    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["status"] == "matched"
  end

  test "a host's resolver gets the id in the address as the user schema has it", ctx do
    %{id: id} = agent = ctx.agent

    Application.put_env(:escalated, :access_user_resolver, fn
      ^id -> agent
      _ -> nil
    end)

    assert deliver(agent_email(agent_address(ctx.ticket, agent)))["status"] == "matched"
    assert [%{author_id: ^id}] = all_replies()
  end

  test "staff known from a resolver with only id and roles can answer their mail", ctx do
    id = ctx.agent.id
    Application.put_env(:escalated, :access_user_resolver, &%{id: &1, is_agent: true})

    Escalated.Notifications.notify("ticket.assigned", %{ticket: ctx.ticket, agent_id: id})
    assert [%{to: "dana@example.com", reply_to: address}] = mails()
    assert address == agent_address(ctx.ticket, ctx.agent)

    assert deliver(agent_email(address))["status"] == "matched"
    assert [%{author_id: ^id}] = all_replies()

    other = agent_email(address, %{from_email: "someone@example.com"})
    assert deliver(other)["reason"] == "sender_mismatch"
  end

  test "a resolver may return staff with string keys", ctx do
    id = ctx.agent.id
    Application.put_env(:escalated, :agent_check, &Map.get(&1, "is_agent", false))
    Application.put_env(:escalated, :access_user_resolver, &%{"id" => &1, "is_agent" => true})

    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["status"] == "matched"
    assert [%{author_id: ^id}] = all_replies()
  end

  test "rejects a reply from someone who is no longer staff", ctx do
    ctx.agent |> Ecto.Changeset.change(is_agent: false) |> HostTestRepo.update!()

    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["reason"] == "no_access"
  end

  test "rejects a reply from a domain that is not allowed", ctx do
    put_agent_replies(allowed_domains: ["corp.example.net"])

    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["reason"] ==
             "domain_not_allowed"

    SettingsService.set("agent_replies_allowed_domains", "example.com, corp.example.net")
    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["status"] == "matched"
  end

  # ---------- body ----------

  for {name, file, expected} <- [
        {"Gmail", "gmail.txt",
         "I've reset the printer queue. Can you try again and let me know?\n\nDana"},
        {"Outlook", "outlook.txt",
         "Hi Sam,\n\nThe replacement ships Monday.\n\nRegards,\nDana Agent"},
        {"Apple Mail", "apple-macos.txt", "Will do, I'll send the label today."}
      ] do
    test "saves only the new text of an agent reply with quoted history: #{name}", ctx do
      deliver(
        agent_email(agent_address(ctx.ticket, ctx.agent), %{body_text: fixture(unquote(file))})
      )

      assert [%Reply{body: unquote(expected)}] = all_replies()
    end
  end

  test "saves only the new markup of an HTML-only agent reply", ctx do
    deliver(
      agent_email(agent_address(ctx.ticket, ctx.agent), %{
        body_text: nil,
        body_html: fixture("outlook.html")
      })
    )

    [reply] = all_replies()
    assert reply.body =~ "<i>Monday</i>"
    refute reply.body =~ "From:"
    refute reply.body =~ "Reply above this line"
  end

  test "rejects an agent reply with nothing above the quote", ctx do
    body =
      deliver(
        agent_email(agent_address(ctx.ticket, ctx.agent), %{
          body_text:
            "On Tue, Dec 9, 2026 at 10:15 AM Acme <x@y.test> wrote:\n> ##- Reply above this line -##\n> old"
        })
      )

    assert body["reason"] == "empty_body"
    assert all_replies() == []
  end

  test "saves a #note reply as an internal note and does not mail the customer", ctx do
    deliver(
      agent_email(agent_address(ctx.ticket, ctx.agent), %{
        body_text:
          "\n#NOTE\nCustomer is on the legacy plan, check billing first.\n\n" <>
            "On Tue, Dec 9, 2026 at 10:15 AM Acme <x@y.test> wrote:\n> old"
      })
    )

    [reply] = all_replies()
    assert reply.is_internal
    assert reply.body == "Customer is on the legacy plan, check billing first."
    assert to_string(reply.author_id) == to_string(ctx.agent.id)
    refute Enum.any?(mails(), &(&1.to == "sam@customer.test"))
  end

  test "treats #note only as an exact first line", ctx do
    deliver(
      agent_email(agent_address(ctx.ticket, ctx.agent), %{body_text: "See #note below\n#note"})
    )

    assert [%Reply{is_internal: false}] = all_replies()
  end

  test "reads #note from the first line of an HTML-only reply", ctx do
    deliver(
      agent_email(agent_address(ctx.ticket, ctx.agent), %{
        body_text: nil,
        body_html: "<div>#note<br>Checked the <b>logs</b>.</div>"
      })
    )

    [reply] = all_replies()
    assert reply.is_internal
    assert reply.body == "<div>Checked the <b>logs</b>.</div>"
  end

  # ---------- automatic replies, notices, the switch ----------

  test "ignores an out-of-office reply from an agent without a notice", ctx do
    body =
      deliver(
        agent_email(agent_address(ctx.ticket, ctx.agent), %{
          headers: %{"Auto-Submitted" => "auto-replied"},
          body_text: "I am out of the office until Monday.",
          authentication: nil
        })
      )

    assert body["status"] == "ignored"
    assert all_replies() == []
    assert ticket_count() == 1
    assert notices(mails()) == []
  end

  test "rate-limits rejection notices per person", ctx do
    for i <- 1..5 do
      body =
        deliver(
          agent_email(agent_address(ctx.ticket, ctx.agent), %{from_email: "spoof#{i}@evil.test"})
        )

      assert body["status"] == "rejected"
    end

    assert length(notices(mails())) == 3
  end

  test "sends no rejection notice when notices are turned off", ctx do
    SettingsService.set("agent_replies_notify_on_rejection", "0")

    body =
      deliver(agent_email(agent_address(ctx.ticket, ctx.agent), %{from_email: "x@evil.test"}))

    assert body["status"] == "rejected"
    assert notices(mails()) == []
  end

  test "reserves agent addresses while the feature is off", ctx do
    put_agent_replies(enabled: false)

    body = deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))

    assert body["status"] == "rejected"
    assert body["reason"] == "invalid_address"
    assert ticket_count() == 1
    assert replies(ctx.ticket) == []
  end

  test "lets the admin setting switch agent replies on over config", ctx do
    put_agent_replies(enabled: false)
    SettingsService.set("agent_replies_enabled", "1")

    assert deliver(agent_email(agent_address(ctx.ticket, ctx.agent)))["status"] == "matched"
    assert length(all_replies()) == 1
  end

  # ---------- reopening ----------

  defp emailed_reply(kind, ticket, ctx) do
    message =
      if kind == :agent do
        agent_email(agent_address(ticket, ctx.agent), %{body_text: "One more thing."})
      else
        agent_email(MessageIdUtil.build_reply_to(ticket.id, @secret, @domain), %{
          from_email: "sam@customer.test",
          body_text: "One more thing.",
          authentication: dmarc_pass("customer.test")
        })
      end

    assert deliver(message)["status"] == "matched"
    assert length(replies(ticket)) == 1
  end

  for {kind, mode, from, expected} <- [
        {:requester, "always", "resolved", "reopened"},
        {:requester, "always", "closed", "reopened"},
        {:requester, "resolved_only", "resolved", "reopened"},
        {:requester, "resolved_only", "closed", "closed"},
        {:requester, "never", "resolved", "resolved"},
        {:requester, "never", "closed", "closed"},
        {:agent, "always", "resolved", "reopened"},
        {:agent, "always", "closed", "reopened"},
        {:agent, "resolved_only", "resolved", "reopened"},
        {:agent, "resolved_only", "closed", "closed"},
        {:agent, "never", "resolved", "resolved"},
        {:agent, "never", "closed", "closed"}
      ] do
    test "reopen_on_reply #{kind} #{mode}: a #{from} ticket ends #{expected}", ctx do
      Application.put_env(:escalated, :reopen_on_reply, [{unquote(kind), unquote(mode)}])
      ticket = with_status(ctx.ticket, unquote(from))

      emailed_reply(unquote(kind), ticket, ctx)

      assert reload(ticket).status == unquote(expected)
    end
  end

  test "reopens on requester replies and leaves agent replies alone by default", ctx do
    closed = with_status(ctx.ticket, "closed")
    emailed_reply(:requester, closed, ctx)
    assert reload(closed).status == "reopened"

    {:ok, other} =
      TicketService.create(%{
        subject: "Second",
        description: "x",
        requester_id: ctx.customer.id,
        requester_type: "user"
      })

    resolved = with_status(other, "resolved")
    emailed_reply(:agent, resolved, ctx)
    assert reload(resolved).status == "resolved"
  end

  test "falls back to the defaults when config holds an unknown value", ctx do
    Application.put_env(:escalated, :reopen_on_reply, requester: "sometimes", agent: "often")
    resolved = with_status(ctx.ticket, "resolved")

    emailed_reply(:requester, resolved, ctx)

    assert reload(resolved).status == "reopened"
  end

  for {kind, configured, saved, expected} <- [
        {:requester, "always", "never", "resolved"},
        {:agent, "never", "always", "reopened"}
      ] do
    test "the admin setting overrides config for #{kind} replies", ctx do
      Application.put_env(:escalated, :reopen_on_reply, [{unquote(kind), unquote(configured)}])
      SettingsService.set("reopen_on_#{unquote(kind)}_reply", unquote(saved))
      ticket = with_status(ctx.ticket, "resolved")

      emailed_reply(unquote(kind), ticket, ctx)

      assert reload(ticket).status == unquote(expected)
    end
  end

  test "does not reopen for an internal note sent by email", ctx do
    Application.put_env(:escalated, :reopen_on_reply, agent: "always")
    ticket = with_status(ctx.ticket, "resolved")

    deliver(
      agent_email(agent_address(ticket, ctx.agent), %{body_text: "#note\nChecked the logs."})
    )

    assert reload(ticket).status == "resolved"
    assert [%Reply{is_internal: true}] = replies(ticket)
  end

  # ---------- requester quoted history ----------

  test "keeps a requester's quoted history unless stripping is on", ctx do
    requester_reply = fn ->
      MessageIdUtil.build_reply_to(ctx.ticket.id, @secret, @domain)
      |> agent_email(%{from_email: "sam@customer.test", body_text: fixture("gmail.txt")})
      |> deliver()
    end

    requester_reply.()
    assert [%Reply{body: whole}] = replies(ctx.ticket)
    assert whole == fixture("gmail.txt")

    Application.put_env(:escalated, :strip_quoted_requester_replies, true)
    requester_reply.()

    assert Enum.any?(
             replies(ctx.ticket),
             &(&1.body ==
                 "I've reset the printer queue. Can you try again and let me know?\n\nDana")
           )
  end
end
