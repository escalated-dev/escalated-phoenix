defmodule Escalated.Services.Email.Inbound.AgentReply do
  @moduledoc """
  Agent reply by email: a staff member answers a ticket notification from
  their own mailbox, and the reply posts on the ticket as them.

  `Escalated.Services.Email.Inbound.Service.process/4` hands a message here
  when it was sent to an agent Reply-To
  (`Escalated.Services.Email.MessageIdUtil.build_agent_reply_to/4`) while
  `agent_replies.enabled` is on and an inbound secret is set. Such a message
  never opens a ticket: it posts, or it is rejected.

  Identity comes from the signed address alone. `From` and sender
  authentication only confirm it. Every one of these must hold, in this
  order, or the message is rejected with the reason shown:

      1. the address MAC verifies                   invalid_address (no notice)
      2. the user it names exists                   unknown_user (no notice)
      3. the ticket it names exists                 ticket_not_found
      4. From equals the user's stored email        sender_mismatch
      5. the user is staff and may reply to the
         ticket (department / account scoping, and
         reply.create or reply.create_internal
         while roles and permissions are on)        no_access
      6. From's domain is allowed, when a list is
         set (agent_replies.allowed_domains)        domain_not_allowed
      7. sender authentication passes, when
         agent_replies.require_authentication       not_authenticated, or
         (header results with no trusted
         authserv-id configured)                    authentication_not_configured
      8. text is left after cutting quoted history  empty_body

  An automatic reply (out of office) is ignored before any check, with no
  notice. A first non-empty line of `#note` (any case) makes the reply an
  internal note: the line is removed, no customer is emailed, and the ticket
  is never reopened. Otherwise the ticket's status follows
  `reopen_on_reply.agent` (`never` by default).

  ## Lookup and writer entries

      lookup: %{
        get_ticket_by_id: fn id -> ticket | nil end,
        get_user: fn user_id_string -> user | nil end,
        # staff gate, ticket visibility and the reply / note permission
        can_reply?: fn user, ticket, :reply | :note -> boolean end
      }

      writer: %{
        add_agent_reply: fn ticket, user, %{body:, is_internal:} -> {:ok, reply} | {:error, any} end,
        reopen: fn ticket, actor_id -> {:ok, ticket} | {:error, any} end,
        # called for a rejection that tells the agent, while notices are on
        notify_rejection: fn %{user:, ticket:, ticket_id:, reason:} -> any end
      }

  The controller's defaults are in `Escalated.Controllers.InboundEmailController`.
  """

  require Logger

  alias Escalated.Services.Email.Inbound.{Message, Service}
  alias Escalated.Services.Email.{MessageIdUtil, QuotedReply, SenderAuthentication}

  @silent_rejections ~w(invalid_address unknown_user)

  @note_command "#note"

  @doc "Rejection reasons that never send the agent a notice."
  def silent_rejections, do: @silent_rejections

  @doc """
  The agent Reply-To a message was sent to, if any. Only looked for while
  agent replies are on and an inbound secret is set; otherwise such a
  message takes the requester path, as before. The shape is enough to claim
  the message: whether its MAC is valid is decided in `process/5`, so a
  forged address is rejected rather than opening a ticket.
  """
  @spec address(map(), map()) :: String.t() | nil
  def address(message, options) do
    agent_replies = Map.get(options, :agent_replies) || %{}

    if secret(options) != "" and Map.get(agent_replies, :enabled) == true do
      message
      |> Message.recipient_addresses()
      |> Enum.find(&MessageIdUtil.agent_reply_to?/1)
    end
  end

  @doc "Post the reply, or reject it. See the module doc for the checks."
  @spec process(map(), String.t(), map(), map(), map()) :: {:ok, map()} | {:error, any()}
  def process(message, address, lookup, writer, options) do
    if auto_reply?(message) do
      Logger.info("[Inbound.AgentReply] ignored an automatic reply to an agent address")
      {:ok, result(:ignored, nil, nil, reason: "auto_reply")}
    else
      check_and_post(message, address, lookup, writer, options)
    end
  end

  defp check_and_post(message, address, lookup, writer, options) do
    settings = Map.get(options, :agent_replies) || %{}
    {body, note?} = body(message)

    with {:ok, ticket_id, user_id} <- verify(address, secret(options)),
         {:ok, user} <- find_user(lookup, user_id, ticket_id),
         {:ok, ticket} <- find_ticket(lookup, ticket_id, user),
         :ok <- check(sender_matches?(message, user), "sender_mismatch", user, ticket),
         :ok <- check(can_reply?(lookup, user, ticket, note?), "no_access", user, ticket),
         :ok <- check(domain_allowed?(message, settings), "domain_not_allowed", user, ticket),
         :ok <- authenticated(message, settings, user, ticket),
         :ok <- check(QuotedReply.visible_text(body) != "", "empty_body", user, ticket) do
      post(message, ticket, user, body, note?, writer, options)
    else
      {:reject, reason, user, ticket, ticket_id} ->
        reject(reason, user, ticket, ticket_id, writer, settings)
    end
  end

  # ---------- checks ----------

  defp verify(address, secret) do
    case MessageIdUtil.verify_agent_reply_to(address, secret) do
      {ticket_id, user_id} -> {:ok, ticket_id, user_id}
      nil -> {:reject, "invalid_address", nil, nil, nil}
    end
  end

  defp find_user(lookup, user_id, ticket_id) do
    user =
      case Map.get(lookup, :get_user) do
        fun when is_function(fun, 1) -> fun.(user_id)
        _ -> nil
      end

    if is_map(user), do: {:ok, user}, else: {:reject, "unknown_user", nil, nil, ticket_id}
  end

  defp find_ticket(lookup, ticket_id, user) do
    case lookup.get_ticket_by_id.(ticket_id) do
      nil -> {:reject, "ticket_not_found", user, nil, ticket_id}
      ticket -> {:ok, ticket}
    end
  end

  defp check(true, _reason, _user, _ticket), do: :ok
  defp check(_failed, reason, user, ticket), do: {:reject, reason, user, ticket, ticket.id}

  defp sender_matches?(message, user) do
    stored = normalize_email(Map.get(user, :email))
    stored != "" and normalize_email(field(message, :from_email)) == stored
  end

  defp can_reply?(lookup, user, ticket, note?) do
    case Map.get(lookup, :can_reply?) do
      fun when is_function(fun, 3) ->
        fun.(user, ticket, if(note?, do: :note, else: :reply)) == true

      _ ->
        false
    end
  end

  defp domain_allowed?(message, settings) do
    case List.wrap(Map.get(settings, :allowed_domains)) do
      [] -> true
      allowed -> Message.from_domain(message) in allowed
    end
  end

  defp authenticated(message, settings, user, ticket) do
    if Map.get(settings, :require_authentication, true) == false do
      :ok
    else
      trusted = List.wrap(Map.get(settings, :trusted_authserv_ids))

      case SenderAuthentication.evaluate(
             field(message, :authentication),
             Message.from_domain(message),
             trusted
           ) do
        :pass -> :ok
        :not_configured -> {:reject, "authentication_not_configured", user, ticket, ticket.id}
        :fail -> {:reject, "not_authenticated", user, ticket, ticket.id}
      end
    end
  end

  # ---------- outcomes ----------

  defp post(message, ticket, user, body, note?, writer, options) do
    attrs = %{body: body, is_internal: note?}

    with {:ok, reply} <- writer.add_agent_reply.(ticket, user, attrs),
         :ok <- reopen_after(ticket, user, note?, writer, options) do
      Logger.info(
        "[Inbound.AgentReply] agent email reply posted on ticket ##{ticket.id}" <>
          if(note?, do: " as an internal note", else: "")
      )

      {:ok,
       result(:replied_to_existing, ticket.id, Map.get(reply, :id),
         internal_note: note?,
         pending_attachment_downloads: Service.pending_downloads(message)
       )}
    end
  end

  # An internal note never reopens.
  defp reopen_after(_ticket, _user, true, _writer, _options), do: :ok

  defp reopen_after(ticket, user, false, writer, options),
    do:
      Service.maybe_reopen(
        ticket,
        writer,
        Service.reopen_mode(options, :agent),
        Map.get(user, :id)
      )

  defp reject(reason, user, ticket, ticket_id, writer, settings) do
    Logger.warning(
      "[Inbound.AgentReply] agent email reply rejected: #{reason}" <>
        " (ticket #{inspect(ticket_id)}, user #{inspect(user && Map.get(user, :id))})"
    )

    notify? =
      not is_nil(user) and reason not in @silent_rejections and
        Map.get(settings, :notify_on_rejection, true) != false and
        is_function(Map.get(writer, :notify_rejection), 1)

    if notify? do
      writer.notify_rejection.(%{
        user: user,
        ticket: ticket,
        ticket_id: ticket_id,
        reason: reason
      })
    end

    {:ok, result(:rejected, ticket && ticket.id, nil, reason: reason)}
  end

  defp result(outcome, ticket_id, reply_id, extra) do
    Map.merge(
      %{
        outcome: outcome,
        ticket_id: ticket_id,
        reply_id: reply_id,
        pending_attachment_downloads: []
      },
      Map.new(extra)
    )
  end

  # ---------- body ----------

  @doc """
  The text to post for an agent's emailed reply, with quoted history cut, and
  whether it is an internal note: `{body, note?}`.
  """
  @spec body(map()) :: {String.t(), boolean()}
  def body(message) do
    text = field(message, :body_text)
    html = field(message, :body_html)

    cond do
      is_binary(text) and text != "" ->
        text |> QuotedReply.strip_text(false) |> extract_note()

      is_binary(html) and html != "" ->
        html |> QuotedReply.strip_html(false) |> extract_note_from_html()

      true ->
        {"", false}
    end
  end

  @doc """
  `{text, true}` with the line removed when the first non-empty line is
  exactly `#note` (any case), else `{text, false}`.
  """
  @spec extract_note(String.t()) :: {String.t(), boolean()}
  def extract_note(text) do
    lines = String.split(text, ~r/\r\n|\r|\n/)

    case Enum.find_index(lines, &(String.trim(&1) != "")) do
      nil ->
        {text, false}

      index ->
        if String.downcase(String.trim(Enum.at(lines, index))) == @note_command do
          {lines |> List.delete_at(index) |> Enum.join("\n") |> String.trim(), true}
        else
          {text, false}
        end
    end
  end

  defp extract_note_from_html(html) do
    plain =
      ~r/<br\s*\/?>|<\/(p|div|li|h[1-6])>/i
      |> Regex.replace(html, "\n")
      |> QuotedReply.plain_text()

    case extract_note(plain) do
      {_, true} -> {Regex.replace(~r/#note\s*(<br\s*\/?>)?/i, html, "", global: false), true}
      {_, false} -> {html, false}
    end
  end

  # ---------- helpers ----------

  @doc """
  An out-of-office or other automatic reply: RFC 3834 `Auto-Submitted` (other
  than `no`), `Precedence: bulk | junk | auto_reply`, or `X-Autoreply` /
  `X-Autorespond`.
  """
  @spec auto_reply?(map()) :: boolean()
  def auto_reply?(message) do
    header = fn name ->
      message |> Message.header(name) |> to_string() |> String.trim() |> String.downcase()
    end

    auto_submitted = header.("auto-submitted") |> String.split(";") |> hd() |> String.trim()

    (auto_submitted != "" and auto_submitted != "no") or
      header.("precedence") in ~w(bulk junk auto_reply) or
      header.("x-autoreply") != "" or header.("x-autorespond") != ""
  end

  defp secret(options), do: Map.get(options, :inbound_secret) || ""

  defp normalize_email(email) when is_binary(email),
    do: email |> String.trim() |> String.downcase()

  defp normalize_email(_), do: ""

  defp field(message, key), do: Map.get(message, key) || Map.get(message, Atom.to_string(key))
end
