defmodule Escalated.Notifications do
  @moduledoc """
  Outbound ticket notification emails, sent through the host's mailer.

  `Escalated.Events.emit/2` hands every event here. The recipients follow
  escalated-laravel's notification listeners:

    * `ticket.created`: the requester (the thread's first message) and the
      assignee, if the ticket was created assigned.
    * `reply.created` (public replies only): the requester, unless they wrote
      it; the assignee, unless they wrote it; and every follower except the
      author, the requester and the assignee.
    * `ticket.assigned`: the new assignee, unless they assigned themselves.
    * `ticket.status_changed`: the requester and the followers, except whoever
      changed the status.
    * `ticket.escalated`: the assignee.
    * `sla.breached`: the assignee.

  Internal notes, live chat messages and the other events email nobody, and
  nobody is emailed about their own action.

  Agents (the assignee and followers) are host users, looked up through
  `:user_schema` on `Escalated.user_repo/0` and filtered with
  `Escalated.TicketVisibility.recipients/2`. An assignee who is no
  longer staff is not emailed. A follower need not be staff: followers are only
  told about public replies and status changes. The requester is the host user
  for a user ticket, and the guest address (or the ticket's contact) for a
  guest ticket.

  Each message carries the threading headers of `Escalated.Emails.TicketEmail`
  (`Message-ID`, `In-Reply-To`, `References`) and, when
  `:email_inbound_secret` is set, a signed `Reply-To`, so replies by email
  thread back onto the ticket.

  While agent replies by email are on (`Escalated.Services.InboundEmailSettings`),
  a staff recipient who is not the ticket's requester gets a Reply-To bound to
  them, so their reply posts on the ticket as them
  (`Escalated.Services.Email.Inbound.AgentReply`). Everyone else, and everyone
  while the option is off, gets the ticket's Reply-To as before. See
  `docs/agent-email-replies.md`.

  ## Configuration

  Nothing is sent until the host names how to send it:

      # a Swoosh mailer (`use Swoosh.Mailer`); Escalated calls deliver/1
      config :escalated, mailer: MyApp.Mailer

      # or any function, given a map with :to, :from, :subject, :headers,
      # :reply_to, :html_body and :text_body
      config :escalated, notification_delivery: &MyApp.SupportMail.deliver/1

  Email is sent only while `:notification_channels` includes `:email` (the
  default). Delivery runs in a separate process so a slow mail server never
  holds up the request; `config :escalated, notification_sync: true` sends
  inline instead. A failing mailer is logged and never breaks the ticket
  operation.
  """

  require Logger

  alias Escalated.Emails.TicketEmail
  alias Escalated.Schemas.{Contact, Ticket}
  alias Escalated.Services.{Followers, InboundEmailSettings}

  @swoosh_email Swoosh.Email

  @doc "Send the notification emails for `event`. Always returns `:ok`."
  def notify(event, context) when is_binary(event) and is_map(context) do
    case delivery() do
      nil ->
        :ok

      delivery ->
        if email_channel?() and not active_chat_message?(event, context) do
          event
          |> messages(context)
          |> Enum.each(&deliver(delivery, &1))
        end

        :ok
    end
  rescue
    error ->
      Logger.warning("Escalated notification for #{event} failed: #{Exception.message(error)}")
      :ok
  end

  @doc "True when emails will be sent: a mailer is configured and :email is a channel."
  def enabled?, do: not is_nil(delivery()) and email_channel?()

  @doc """
  Send one already-built message (a map with :to, :from, :subject, :headers,
  :html_body and :text_body) the way notifications are sent: only while
  `enabled?/0`, inline or in a separate process as `:notification_sync`
  says, and never raising. Always returns `:ok`.
  """
  def deliver_message(message) when is_map(message) do
    case delivery() do
      nil -> :ok
      delivery -> if email_channel?(), do: deliver(delivery, message)
    end

    :ok
  rescue
    error ->
      Logger.warning(
        "Escalated email \"#{message[:subject]}\" failed: #{Exception.message(error)}"
      )

      :ok
  end

  # --- Who gets what ---

  defp active_chat_message?(event, %{ticket: %Ticket{} = ticket})
       when event in ["ticket.created", "reply.created"],
       do: Ticket.chat_active?(ticket)

  defp active_chat_message?(_, _), do: false

  defp messages("ticket.created", %{ticket: %Ticket{} = ticket}) do
    subject = "[#{ticket.reference}] New Ticket: #{ticket.subject}"
    options = reply_options()

    [requester_address(ticket) | agent_addresses(ticket, [ticket.assigned_to])]
    |> addresses()
    |> Enum.map(fn recipient ->
      TicketEmail.new_ticket_email(
        ticket,
        recipient.email,
        [subject: subject] ++ email_options(ticket, recipient, options)
      )
    end)
  end

  defp messages("reply.created", %{ticket: %Ticket{} = ticket, reply: reply} = context) do
    if Map.get(context, :notify, true) == false or reply.is_internal do
      []
    else
      author = reply.author_id && to_string(reply.author_id)

      requester =
        if requester_wrote?(ticket, reply, context), do: [], else: [requester_address(ticket)]

      assignee = if same_id?(ticket.assigned_to, author), do: [], else: [ticket.assigned_to]

      followers =
        ticket.id
        |> Followers.follower_user_ids(author)
        |> Enum.reject(
          &(same_id?(&1, user_requester_id(ticket)) or same_id?(&1, ticket.assigned_to))
        )

      options = reply_options()

      (requester ++ agent_addresses(ticket, assignee) ++ follower_addresses(ticket, followers))
      |> addresses()
      |> Enum.map(fn recipient ->
        TicketEmail.reply_email(
          ticket,
          reply,
          recipient.email,
          email_options(ticket, recipient, options)
        )
      end)
    end
  end

  defp messages("ticket.assigned", %{ticket: %Ticket{} = ticket, agent_id: agent_id} = context) do
    # Assigning a ticket to yourself tells you nothing.
    recipients = if same_id?(agent_id, Map.get(context, :actor_id)), do: [], else: [agent_id]

    notice(
      ticket,
      agent_addresses(ticket, recipients),
      "[#{ticket.reference}] Ticket Assigned to You",
      [
        "A ticket has been assigned to you.",
        "Subject: #{ticket.subject}",
        "Priority: #{label(ticket.priority)}"
      ]
    )
  end

  defp messages("ticket.status_changed", %{ticket: %Ticket{} = ticket} = context) do
    actor = Map.get(context, :actor_id)

    requester =
      if same_id?(user_requester_id(ticket), actor), do: [], else: [requester_address(ticket)]

    followers =
      ticket.id
      |> Followers.follower_user_ids(actor)
      |> Enum.reject(&same_id?(&1, user_requester_id(ticket)))

    from = Map.get(context, :from)

    notice(
      ticket,
      requester ++ follower_addresses(ticket, followers),
      "[#{ticket.reference}] Status Updated: #{label(ticket.status)}",
      [
        "The status of your ticket has been updated.",
        if(from, do: "From: #{label(from)}"),
        "To: #{label(ticket.status)}"
      ]
    )
  end

  defp messages("ticket.escalated", %{ticket: %Ticket{} = ticket}) do
    subject = "[Escalated] [#{ticket.reference}] #{ticket.subject}"

    notice(ticket, agent_addresses(ticket, [ticket.assigned_to]), subject, [
      "A ticket has been escalated.",
      "Subject: #{ticket.subject}",
      "Priority: #{label(ticket.priority)}"
    ])
  end

  defp messages("sla.breached", %{ticket: %Ticket{} = ticket} = context) do
    type = sla_type(Map.get(context, :breach_type))

    subject = "[SLA Breach] [#{ticket.reference}] #{type} SLA Breached"

    notice(ticket, agent_addresses(ticket, [ticket.assigned_to]), subject, [
      "An SLA has been breached on ticket #{ticket.reference}.",
      "Type: #{type} SLA",
      "Subject: #{ticket.subject}",
      "Priority: #{label(ticket.priority)}"
    ])
  end

  defp messages(_event, _context), do: []

  defp notice(ticket, recipients, subject, lines) do
    lines = Enum.reject(lines, &is_nil/1)
    options = reply_options()

    recipients
    |> addresses()
    |> Enum.map(fn recipient ->
      TicketEmail.notice_email(
        ticket,
        recipient.email,
        subject,
        lines,
        email_options(ticket, recipient, options)
      )
    end)
  end

  # Read once per event: whether the marker goes on every copy, and whether
  # staff copies get their own Reply-To.
  defp reply_options do
    current = InboundEmailSettings.current()

    %{
      marker: InboundEmailSettings.reply_marker_enabled?(current),
      agent_replies: current.agent_replies.enabled
    }
  rescue
    error ->
      Logger.warning("Escalated reply-by-email settings unavailable: #{Exception.message(error)}")
      %{marker: false, agent_replies: false}
  end

  # A staff recipient who is not the ticket's requester gets their own
  # Reply-To while agent replies are on; everyone else the ticket's.
  defp email_options(ticket, recipient, options) do
    agent_id =
      if options.agent_replies and recipient.staff? and
           not same_id?(recipient.user_id, user_requester_id(ticket)),
         do: recipient.user_id

    [reply_marker: options.marker, agent_reply_to: agent_id]
  end

  # A reply was written by the requester when its author is the requesting
  # user, or when it has no author and is not the system's own (a guest
  # replying through the widget, the guest page or email).
  defp requester_wrote?(ticket, reply, context) do
    cond do
      Map.get(context, :author) == :system -> false
      reply.is_system -> false
      is_nil(reply.author_id) -> true
      true -> same_id?(user_requester_id(ticket), reply.author_id)
    end
  end

  # --- Addresses ---

  defp user_requester_id(%Ticket{requester_type: "guest"}), do: nil
  defp user_requester_id(%Ticket{requester_id: id}), do: id

  # A recipient: the address, and for staff their user id. The requester
  # never counts as staff here, so their copy keeps the ticket's Reply-To.
  defp requester_address(%Ticket{} = ticket) do
    email =
      case user_requester_id(ticket) do
        nil -> present(ticket.guest_email) || contact_email(ticket)
        id -> user_email(id) || present(ticket.guest_email)
      end

    email && %{email: email, user_id: nil, staff?: false}
  end

  # Assignees, who may have left the staff since.
  defp agent_addresses(ticket, ids),
    do: ticket |> follower_addresses(ids) |> Enum.filter(& &1.staff?)

  defp follower_addresses(ticket, ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1) |> Enum.uniq()
    users = ids |> Enum.map(&load_user/1) |> Enum.reject(&is_nil/1)

    # The host's resolver is asked with the id as the user schema has it, here
    # and in staff?/1.
    user_ids = Enum.map(users, &Escalated.TicketAccess.user_id/1)
    visible = Escalated.TicketVisibility.recipients(ticket, user_ids)

    for user <- users,
        id = Escalated.TicketAccess.user_id(user),
        id in visible,
        email = present(Map.get(user, :email)) do
      %{email: email, user_id: to_string(id), staff?: staff?(user)}
    end
  end

  # The agent or the admin gate. A host's own resolver, when set, has the
  # current roles; the user schema then only supplies the address.
  defp staff?(user) do
    user =
      if is_function(Escalated.config(:access_user_resolver), 1),
        do: Escalated.TicketVisibility.load_user(Escalated.TicketAccess.user_id(user)),
        else: user

    Escalated.Permissions.agent?(user) or Escalated.Permissions.admin?(user)
  end

  @doc false
  def user_email(id) do
    case load_user(id) do
      %{email: email} -> present(email)
      _ -> nil
    end
  end

  defp load_user(id) do
    case Escalated.config(:user_schema) do
      nil -> nil
      schema -> Escalated.user_repo().get(schema, id)
    end
  rescue
    Ecto.Query.CastError -> nil
  end

  defp contact_email(%Ticket{contact_id: nil}), do: nil

  defp contact_email(%Ticket{contact_id: id}) do
    case Escalated.repo().get(Contact, id) do
      %Contact{email: email} -> present(email)
      _ -> nil
    end
  end

  # One message per address, compared case-insensitively; the first
  # recipient with an address wins (the requester comes first).
  defp addresses(list) do
    list
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&String.downcase(&1.email))
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_), do: nil

  defp same_id?(nil, _), do: false
  defp same_id?(_, nil), do: false
  defp same_id?(a, b), do: to_string(a) == to_string(b)

  defp label(nil), do: ""

  defp label(value) do
    value
    |> to_string()
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp sla_type(type) when type in [:resolution, "resolution"], do: "Resolution"
  defp sla_type(_), do: "First Response"

  # --- Sending ---

  defp email_channel? do
    :notification_channels
    |> Escalated.config([:email])
    |> List.wrap()
    |> Enum.any?(&(to_string(&1) in ["email", "mail"]))
  end

  defp delivery do
    fun = Escalated.config(:notification_delivery)
    mailer = Escalated.config(:mailer)

    cond do
      is_function(fun, 1) -> {:fun, fun}
      is_atom(mailer) and not is_nil(mailer) -> {:mailer, mailer}
      true -> nil
    end
  end

  defp deliver(delivery, message) do
    message = split_reply_to(message)

    if Escalated.config(:notification_sync, false) do
      send_one(delivery, message)
    else
      Task.start(fn -> send_one(delivery, message) end)
    end
  end

  defp send_one({:fun, fun}, message), do: guarded(message, fn -> fun.(message) end)

  defp send_one({:mailer, mailer}, message),
    do: guarded(message, fn -> mailer.deliver(swoosh_email(message)) end)

  defp guarded(message, fun) do
    case fun.() do
      {:error, reason} -> log_failure(message, inspect(reason))
      _ -> :ok
    end
  rescue
    error -> log_failure(message, Exception.message(error))
  catch
    kind, reason -> log_failure(message, "#{kind}: #{inspect(reason)}")
  end

  defp log_failure(message, reason) do
    Logger.warning("Escalated notification email \"#{message.subject}\" was not sent: #{reason}")
  end

  # Mailers set Reply-To from its own field, not a raw header.
  defp split_reply_to(message) do
    {reply_to, headers} = Map.pop(message.headers, "Reply-To")
    message |> Map.put(:headers, headers) |> Map.put(:reply_to, reply_to)
  end

  # Built at runtime: Swoosh is the host's dependency, not this package's.
  defp swoosh_email(message) do
    struct(@swoosh_email, %{
      to: [{"", message.to}],
      from: message.from,
      subject: message.subject,
      headers: message.headers,
      reply_to: message.reply_to && {"", message.reply_to},
      html_body: message.html_body,
      text_body: message.text_body
    })
  end
end
