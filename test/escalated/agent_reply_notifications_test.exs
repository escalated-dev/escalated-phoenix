defmodule Escalated.AgentReplyNotificationsTest do
  @moduledoc """
  Which Reply-To each recipient's copy of a notification carries, and what
  the reply-by-email options add to the body. Ported from escalated-laravel's
  AgentReplyAddressNotificationTest.
  """
  use Escalated.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Escalated.{HostTestRepo, Notifications}
  alias Escalated.Schemas.{Reply, Ticket}
  alias Escalated.Services.{Email.MessageIdUtil, Followers, SettingsService}
  alias Escalated.Test.HostUser

  @domain "support.example.com"
  @secret "agent-reply-notification-secret"

  @keys [
    :user_repo,
    :user_schema,
    :agent_check,
    :email_domain,
    :email_inbound_secret,
    :notification_delivery,
    :notification_sync,
    :agent_replies,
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
    Application.put_env(:escalated, :notification_sync, true)
    Application.put_env(:escalated, :notification_delivery, &send(test_pid, {:mail, &1}))
    Application.delete_env(:escalated, :agent_replies)
    Application.delete_env(:escalated, :strip_quoted_requester_replies)

    on_exit(fn ->
      Sandbox.checkin(HostTestRepo)

      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:escalated, key, value)
        {key, :error} -> Application.delete_env(:escalated, key)
      end)
    end)

    customer = HostTestRepo.insert!(%HostUser{name: "Sam", email: "sam@customer.test"})

    agent =
      HostTestRepo.insert!(%HostUser{name: "Dana", email: "dana@example.com", is_agent: true})

    ticket =
      Escalated.repo().insert!(%Ticket{
        subject: "Printer on fire",
        description: "The printer is on fire.",
        status: "open",
        priority: "high",
        reference: "ESC-#{System.unique_integer([:positive])}",
        requester_id: customer.id,
        requester_type: "user",
        assigned_to: agent.id
      })

    reply =
      Escalated.repo().insert!(%Reply{
        ticket_id: ticket.id,
        body: "It is still smoking.",
        author_id: customer.id
      })

    %{customer: customer, agent: agent, ticket: ticket, reply: reply}
  end

  # Every notification that reaches the agent, and the ones that reach the
  # customer, for the same ticket.
  defp send_all(ctx) do
    ticket = ctx.ticket

    agent_events = [
      {"ticket.created", %{ticket: ticket}},
      {"reply.created", %{ticket: ticket, reply: ctx.reply}},
      {"ticket.assigned", %{ticket: ticket, agent_id: ctx.agent.id}},
      {"ticket.escalated", %{ticket: ticket}},
      {"sla.breached", %{ticket: ticket, breach_type: :first_response}}
    ]

    # ticket.created above reaches the customer too.
    customer_events = [
      {"reply.created", %{ticket: ticket, reply: %{ctx.reply | author_id: ctx.agent.id}}},
      {"ticket.status_changed", %{ticket: ticket, actor_id: ctx.agent.id, from: "open"}}
    ]

    for {event, context} <- agent_events ++ customer_events,
        do: Notifications.notify(event, context)

    mails()
  end

  defp mails(acc \\ []) do
    receive do
      {:mail, mail} -> mails([mail | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp to(mails, address), do: Enum.filter(mails, &(&1.to == address))
  defp ticket_reply_to(ticket), do: MessageIdUtil.build_reply_to(ticket.id, @secret, @domain)

  defp agent_reply_to(ticket, user),
    do: MessageIdUtil.build_agent_reply_to(ticket.id, user.id, @secret, @domain)

  test "every recipient gets today's Reply-To and body while agent replies are off", ctx do
    sent = send_all(ctx)

    assert length(to(sent, "dana@example.com")) == 5
    assert length(to(sent, "sam@customer.test")) == 3

    for mail <- sent do
      assert mail.reply_to == ticket_reply_to(ctx.ticket), mail.subject
      refute mail.text_body =~ "##-"
      refute mail.html_body =~ "##-"
      refute mail.text_body =~ "#note"
    end
  end

  test "a staff recipient gets their own Reply-To while agent replies are on", ctx do
    Application.put_env(:escalated, :agent_replies, enabled: true)

    sent = send_all(ctx)

    for mail <- to(sent, "dana@example.com") do
      assert mail.reply_to == agent_reply_to(ctx.ticket, ctx.agent), mail.subject
      assert mail.text_body =~ "##- Reply above this line -##"
      assert mail.text_body =~ "Reply to this email to answer the customer, or start with #note"
      assert mail.html_body =~ "##- Reply above this line -##"
      # Something to answer: the customer's words.
      assert mail.text_body =~ "The printer is on fire." or
               mail.text_body =~ "It is still smoking.",
             mail.subject
    end

    for mail <- to(sent, "sam@customer.test") do
      assert mail.reply_to == ticket_reply_to(ctx.ticket), mail.subject
      assert mail.text_body =~ "##- Reply above this line -##"
      refute mail.text_body =~ "#note"
    end
  end

  test "a staff member who is the requester keeps the ticket's Reply-To", ctx do
    Application.put_env(:escalated, :agent_replies, enabled: true)

    ticket =
      Escalated.repo().insert!(%Ticket{
        subject: "My own",
        description: "x",
        status: "open",
        priority: "low",
        reference: "ESC-#{System.unique_integer([:positive])}",
        requester_id: ctx.agent.id,
        requester_type: "user",
        assigned_to: ctx.agent.id
      })

    Notifications.notify("ticket.created", %{ticket: ticket})

    assert [mail] = mails()
    assert mail.to == "dana@example.com"
    assert mail.reply_to == ticket_reply_to(ticket)
    refute mail.text_body =~ "#note"
  end

  test "a follower who is not staff keeps the ticket's Reply-To", ctx do
    Application.put_env(:escalated, :agent_replies, enabled: true)
    follower = HostTestRepo.insert!(%HostUser{name: "Fay", email: "fay@customer.test"})
    {:ok, _} = Followers.add_follower(ctx.ticket.id, follower.id)

    Notifications.notify("reply.created", %{
      ticket: ctx.ticket,
      reply: %{ctx.reply | author_id: ctx.agent.id}
    })

    assert [mail] = to(mails(), "fay@customer.test")
    assert mail.reply_to == ticket_reply_to(ctx.ticket)
    refute mail.text_body =~ "#note"
  end

  test "no Reply-To at all without an inbound secret, even with agent replies on", ctx do
    Application.put_env(:escalated, :agent_replies, enabled: true)
    Application.put_env(:escalated, :email_inbound_secret, "")

    Notifications.notify("ticket.created", %{ticket: ctx.ticket})

    for mail <- mails() do
      assert mail.reply_to == nil
      refute mail.text_body =~ "#note"
    end
  end

  test "the admin setting turns agent replies on over config", ctx do
    SettingsService.set("agent_replies_enabled", "1")

    Notifications.notify("ticket.assigned", %{ticket: ctx.ticket, agent_id: ctx.agent.id})

    assert [mail] = mails()
    assert mail.reply_to == agent_reply_to(ctx.ticket, ctx.agent)
  end

  test "requesters get the marker when only requester stripping is on", ctx do
    SettingsService.set("strip_quoted_requester_replies", "1")

    Notifications.notify("ticket.created", %{ticket: ctx.ticket})

    for mail <- mails() do
      assert mail.text_body =~ "##- Reply above this line -##"
      assert mail.reply_to == ticket_reply_to(ctx.ticket)
      refute mail.text_body =~ "#note"
    end
  end
end
