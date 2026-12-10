defmodule Escalated.Emails.TicketEmail do
  @moduledoc """
  Builds Swoosh email structs for ticket notifications with RFC 5322
  threading headers (Message-ID, In-Reply-To, References) plus a signed
  Reply-To that lets inbound provider webhooks verify ticket identity
  even when clients strip the Message-ID chain.

  Delegates Message-ID / Reply-To generation to
  `Escalated.Services.Email.MessageIdUtil` so the format matches the
  canonical NestJS reference across frameworks.

  ## Threading

  Each ticket gets a stable anchor Message-ID `<ticket-{id}@{domain}>`;
  replies include `In-Reply-To` + `References` pointing at the anchor
  plus their own Message-ID `<ticket-{id}-reply-{reply_id}@{domain}>`.

  ## Branding

  Branding is read from application config:

      config :escalated,
        email_branding: %{
          company_name: "Acme Support",
          logo_url: "https://example.com/logo.png",
          accent_color: "#4F46E5",
          footer_text: "Powered by Escalated"
        }

  ## Signed Reply-To config

      config :escalated,
        email_domain: "support.example.com",
        email_inbound_secret: "hmac-key"  # empty → Reply-To skipped

  ## Agent reply by email

  The builders take two options, both off by default so the mail is exactly
  what it was before (`Escalated.Notifications` sets them from
  `Escalated.Services.InboundEmailSettings`):

    * `agent_reply_to: user_id` gives this copy a Reply-To bound to that staff
      member (`MessageIdUtil.build_agent_reply_to/4`) and a line telling them
      they can answer by replying or write `#note` for an internal note. A
      notice also gets the ticket's description, so there is something to
      answer. Ignored without an inbound secret, or for a user id that cannot
      be written into an address (that copy keeps the ticket's Reply-To).
    * `reply_marker: true` starts the body with `##- Reply above this line -##`,
      where the inbound side cuts quoted history.
  """

  alias Escalated.Services.Email.{MessageIdUtil, QuotedReply}

  @agent_hint "Reply to this email to answer the customer, or start with #note for an internal note."

  @doc """
  Returns the configured email branding settings merged with defaults.
  """
  def branding do
    defaults = %{
      company_name: "Support",
      logo_url: nil,
      accent_color: "#4F46E5",
      footer_text: "Powered by Escalated"
    }

    configured = Escalated.config(:email_branding, %{})

    Map.merge(defaults, configured)
  end

  @doc """
  Generates a stable Message-ID for a ticket.

  Format: `<ticket-{id}@{domain}>`
  """
  def message_id_for_ticket(ticket) do
    MessageIdUtil.build_message_id(ticket.id, nil, email_domain())
  end

  @doc """
  Generates a Message-ID for a specific reply on a ticket.

  Format: `<ticket-{id}-reply-{reply_id}@{domain}>`
  """
  def message_id_for_reply(ticket, reply) do
    MessageIdUtil.build_message_id(ticket.id, reply.id, email_domain())
  end

  @doc """
  Returns a signed Reply-To address for a ticket, or `nil` when the
  `email_inbound_secret` config is empty.
  """
  def signed_reply_to(ticket) do
    secret = email_inbound_secret()

    if secret == "" do
      nil
    else
      MessageIdUtil.build_reply_to(ticket.id, secret, email_domain())
    end
  end

  @doc """
  The Reply-To for one recipient's copy: the agent address for `user_id`
  when given (see the moduledoc), else `signed_reply_to/1`.
  """
  def signed_reply_to(ticket, nil), do: signed_reply_to(ticket)

  def signed_reply_to(ticket, user_id) do
    agent_reply_to(ticket, user_id) || signed_reply_to(ticket)
  end

  defp agent_reply_to(_ticket, nil), do: nil

  defp agent_reply_to(ticket, user_id) do
    case email_inbound_secret() do
      "" -> nil
      secret -> MessageIdUtil.build_agent_reply_to(ticket.id, user_id, secret, email_domain())
    end
  end

  @doc """
  Returns threading headers for a new ticket notification email.

  Sets `Message-ID` (and `Reply-To` when the inbound secret is set).
  """
  def threading_headers_for_ticket(ticket, recipient_id \\ nil) do
    headers = [{"Message-ID", message_id_for_ticket(ticket)}]
    with_reply_to(headers, ticket, recipient_id)
  end

  @doc """
  Returns threading headers for a reply notification email.

  Sets `Message-ID`, `In-Reply-To`, `References`, and — when the inbound
  secret is configured — `Reply-To`.
  """
  def threading_headers_for_reply(ticket, reply, recipient_id \\ nil) do
    ticket_mid = message_id_for_ticket(ticket)
    reply_mid = message_id_for_reply(ticket, reply)

    headers = [
      {"Message-ID", reply_mid},
      {"In-Reply-To", ticket_mid},
      {"References", ticket_mid}
    ]

    with_reply_to(headers, ticket, recipient_id)
  end

  @doc """
  Returns threading headers for any other notification about a ticket
  (assignment, status change, escalation, SLA breach).

  Sets `In-Reply-To` and `References` to the ticket's anchor so the message
  joins the thread, and `Reply-To` when the inbound secret is configured. The
  message keeps the Message-ID its mailer gives it.
  """
  def threading_headers_for_notice(ticket, recipient_id \\ nil) do
    ticket_mid = message_id_for_ticket(ticket)

    with_reply_to(
      [{"In-Reply-To", ticket_mid}, {"References", ticket_mid}],
      ticket,
      recipient_id
    )
  end

  defp with_reply_to(headers, ticket, recipient_id) do
    case signed_reply_to(ticket, recipient_id) do
      nil -> headers
      reply_to -> headers ++ [{"Reply-To", reply_to}]
    end
  end

  # What the reply-by-email options add to this copy.
  defp reply_extras(ticket, opts) do
    agent_id = Keyword.get(opts, :agent_reply_to)

    %{
      agent_id: agent_id,
      marker: Keyword.get(opts, :reply_marker, false) == true,
      hint: not is_nil(agent_reply_to(ticket, agent_id))
    }
  end

  @doc """
  Builds a base Swoosh.Email struct with branding and threading for a new ticket.
  """
  def new_ticket_email(ticket, to, opts \\ []) do
    brand = branding()
    subject = Keyword.get(opts, :subject, "[#{ticket.reference}] #{ticket.subject}")
    extras = reply_extras(ticket, opts)
    assigns = %{ticket: ticket, branding: brand, extras: extras}

    %{
      to: to,
      from: from_address(brand),
      subject: subject,
      headers: threading_headers_for_ticket(ticket, extras.agent_id) |> Map.new(),
      html_body: render_html(:new_ticket, assigns),
      text_body: render_text(:new_ticket, assigns)
    }
  end

  @doc """
  Builds a base Swoosh.Email struct with branding and threading for a reply.
  """
  def reply_email(ticket, reply, to, opts \\ []) do
    brand = branding()
    subject = Keyword.get(opts, :subject, "Re: [#{ticket.reference}] #{ticket.subject}")
    extras = reply_extras(ticket, opts)
    assigns = %{ticket: ticket, reply: reply, branding: brand, extras: extras}

    %{
      to: to,
      from: from_address(brand),
      subject: subject,
      headers: threading_headers_for_reply(ticket, reply, extras.agent_id) |> Map.new(),
      html_body: render_html(:reply, assigns),
      text_body: render_text(:reply, assigns)
    }
  end

  @doc """
  Builds a branded notice about a ticket: `lines` are the paragraphs of the
  body. Threaded with `threading_headers_for_notice/1`.
  """
  def notice_email(ticket, to, subject, lines, opts \\ []) when is_list(lines) do
    brand = branding()
    extras = reply_extras(ticket, opts)

    # A staff copy that can be answered by email shows what to answer.
    lines =
      if extras.hint and is_binary(ticket.description) and String.trim(ticket.description) != "",
        do: lines ++ [ticket.description],
        else: lines

    assigns = %{ticket: ticket, lines: lines, subject: subject, branding: brand, extras: extras}

    %{
      to: to,
      from: from_address(brand),
      subject: subject,
      headers: threading_headers_for_notice(ticket, extras.agent_id) |> Map.new(),
      html_body: render_html(:notice, assigns),
      text_body: render_text(:notice, assigns)
    }
  end

  @doc """
  The notice a staff member gets when their emailed reply did not post
  (`Escalated.Services.Email.AgentReplyRejection`). Marked
  `Auto-Submitted: auto-generated`, with no Reply-To and no threading, so
  replying to it cannot post on a ticket.
  """
  def agent_reply_rejected_email(to, reference, reason_text) do
    brand = branding()
    subject = "Your reply to #{reference} did not post"

    lines = [
      "Your emailed reply to ticket #{reference} did not post: #{reason_text}",
      "Open the ticket to reply there instead."
    ]

    assigns = %{
      lines: lines,
      subject: subject,
      branding: brand,
      extras: %{marker: false, hint: false}
    }

    %{
      to: to,
      from: from_address(brand),
      subject: subject,
      headers: %{"Auto-Submitted" => "auto-generated"},
      html_body: render_html(:notice, assigns),
      text_body: render_text(:notice, assigns)
    }
  end

  # Private

  defp email_domain do
    Escalated.config(:email_domain, "escalated.localhost")
  end

  defp email_inbound_secret do
    Escalated.config(:email_inbound_secret, "") || ""
  end

  defp from_address(brand) do
    from_email = Escalated.config(:from_email, "support@#{email_domain()}")
    {brand.company_name, from_email}
  end

  defp render_html(:new_ticket, assigns) do
    reference = html_escape(assigns.ticket.reference)
    subject = html_escape(assigns.ticket.subject)
    description = html_escape(assigns.ticket.description)
    accent_color = html_escape(assigns.branding.accent_color)
    footer_text = html_escape(assigns.branding.footer_text)

    """
    <!DOCTYPE html>
    <html>
    <head><meta charset="utf-8"></head>
    <body style="font-family: -apple-system, sans-serif; margin: 0; padding: 0;">
      <div style="max-width: 600px; margin: 0 auto; padding: 20px;">
        #{logo_html(assigns.branding)}#{preamble_html(assigns)}
        <h2 style="color: #{accent_color};">[#{reference}] #{subject}</h2>
        <div style="padding: 16px; background: #f9fafb; border-radius: 8px; margin: 16px 0;">
          #{description}
        </div>
        <p style="color: #6b7280; font-size: 12px;">#{footer_text}</p>
      </div>
    </body>
    </html>
    """
  end

  defp render_html(:reply, assigns) do
    reference = html_escape(assigns.ticket.reference)
    subject = html_escape(assigns.ticket.subject)
    body = html_escape(assigns.reply.body)
    accent_color = html_escape(assigns.branding.accent_color)
    footer_text = html_escape(assigns.branding.footer_text)

    """
    <!DOCTYPE html>
    <html>
    <head><meta charset="utf-8"></head>
    <body style="font-family: -apple-system, sans-serif; margin: 0; padding: 0;">
      <div style="max-width: 600px; margin: 0 auto; padding: 20px;">
        #{logo_html(assigns.branding)}#{preamble_html(assigns)}
        <h2 style="color: #{accent_color};">Re: [#{reference}] #{subject}</h2>
        <div style="padding: 16px; background: #f9fafb; border-radius: 8px; margin: 16px 0;">
          #{body}
        </div>
        <p style="color: #6b7280; font-size: 12px;">#{footer_text}</p>
      </div>
    </body>
    </html>
    """
  end

  defp render_html(:notice, assigns) do
    subject = html_escape(assigns.subject)
    accent_color = html_escape(assigns.branding.accent_color)
    footer_text = html_escape(assigns.branding.footer_text)
    paragraphs = Enum.map_join(assigns.lines, "\n", &"<p>#{html_escape(&1)}</p>")

    """
    <!DOCTYPE html>
    <html>
    <head><meta charset="utf-8"></head>
    <body style="font-family: -apple-system, sans-serif; margin: 0; padding: 0;">
      <div style="max-width: 600px; margin: 0 auto; padding: 20px;">
        #{logo_html(assigns.branding)}#{preamble_html(assigns)}
        <h2 style="color: #{accent_color};">#{subject}</h2>
        <div style="padding: 16px; background: #f9fafb; border-radius: 8px; margin: 16px 0;">
          #{paragraphs}
        </div>
        <p style="color: #6b7280; font-size: 12px;">#{footer_text}</p>
      </div>
    </body>
    </html>
    """
  end

  defp render_text(:notice, assigns) do
    preamble_text(assigns) <>
      """
      #{assigns.subject}

      #{Enum.join(assigns.lines, "\n\n")}

      --
      #{assigns.branding.footer_text}
      """
  end

  defp render_text(:new_ticket, assigns) do
    preamble_text(assigns) <>
      """
      [#{assigns.ticket.reference}] #{assigns.ticket.subject}

      #{assigns.ticket.description}

      --
      #{assigns.branding.footer_text}
      """
  end

  defp render_text(:reply, assigns) do
    preamble_text(assigns) <>
      """
      Re: [#{assigns.ticket.reference}] #{assigns.ticket.subject}

      #{assigns.reply.body}

      --
      #{assigns.branding.footer_text}
      """
  end

  # The marker line and the staff hint, above everything else. Empty while
  # the reply-by-email options are off.
  defp preamble_text(assigns) do
    extras = Map.get(assigns, :extras, %{})

    [
      if(Map.get(extras, :marker), do: QuotedReply.marker_line() <> "\n\n", else: ""),
      if(Map.get(extras, :hint), do: @agent_hint <> "\n\n", else: "")
    ]
    |> IO.iodata_to_binary()
  end

  defp preamble_html(assigns) do
    extras = Map.get(assigns, :extras, %{})

    [
      if(Map.get(extras, :marker),
        do:
          ~s(\n        <p style="color: #9ca3af; font-size: 12px;">#{QuotedReply.marker_line()}</p>),
        else: ""
      ),
      if(Map.get(extras, :hint),
        do:
          ~s(\n        <p style="color: #6b7280; font-size: 13px;">#{html_escape(@agent_hint)}</p>),
        else: ""
      )
    ]
    |> IO.iodata_to_binary()
  end

  defp logo_html(%{logo_url: nil}), do: ""

  defp logo_html(%{logo_url: url}) do
    ~s(<img src="#{html_escape(url)}" alt="Logo" style="max-height: 40px; margin-bottom: 16px;" />)
  end

  defp html_escape(nil), do: ""

  defp html_escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace(~s("), "&quot;")
    |> String.replace("'", "&#39;")
  end
end
