defmodule Escalated.Controllers.InboundEmailController do
  @moduledoc """
  Single ingress point for inbound-email webhooks.

  Dispatches the raw payload to the matching parser (selected via
  the `?adapter=...` query parameter or `x-escalated-adapter`
  header), then resolves the parsed message to a ticket via
  `Escalated.Services.Email.Inbound.Router`.

  ## Threading

  Because the shared secret is required here, outbound mail carries the
  signed Reply-To and only that address links an inbound email to a
  ticket. A linked email becomes a reply only when it comes from the
  ticket's requester (the guest email, the Contact's email, or the
  requester user's email) and is posted as that requester; anything
  else opens a new ticket. Lookups run through `Escalated.repo/0` and
  `Escalated.user_repo/0`, so with tenancy enabled they are scoped to
  the tenant the host's pipeline resolved for this request.

  ## Agent replies by email

  While switched on (`Escalated.Services.InboundEmailSettings`), a message
  sent to a staff member's own Reply-To posts on the ticket as them, or is
  rejected (`Escalated.Services.Email.Inbound.AgentReply`). It never opens a
  ticket. See `docs/agent-email-replies.md`.

  ## Authentication

  Guarded by a constant-time shared-secret check on the
  `x-escalated-inbound-secret` header — hosts configure this via
  `config :escalated, email_inbound_secret: "..."` (reused for
  signed Reply-To verification, so the key pair is symmetric).

  ## Parser discovery

  Host apps wire parsers via application config:

      config :escalated, inbound_parsers: [
        Escalated.Services.Email.Inbound.PostmarkParser
      ]

  Defaults to `[PostmarkParser]` when unset.

  ## Attachments

  Inline attachments (Postmark content, the raw MIME of SES mail, inline or
  read from S3) are handed to `config :escalated, save_inbound_attachments:
  &MyApp.InboundFiles.save/2` with the message and routing result, inside the
  delivery. It must return `:ok`; anything else answers 500 and, for mail with
  a Message-ID, rolls the delivery back so the provider retries it. Without a
  callback they are dropped, with a warning.
  Provider-hosted files come back in `pending_attachment_downloads`.

  ## Responses

    * `200 OK` — `%{"status" => "matched" | "created" | "skipped" | "rejected" | "ignored",
      "ticket_id" => id | nil}`, plus `"reason"` for a rejected or ignored
      agent reply
    * `401 Unauthorized` — secret mismatch
    * `400 Bad Request` — unknown adapter / invalid payload
  """
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn
  require Logger

  alias Escalated.Schemas.{Contact, Ticket}
  alias Escalated.Services.Email.AgentReplyRejection
  alias Escalated.Services.Email.Inbound.{Delivery, Service}
  alias Escalated.Services.{InboundEmailSettings, TicketService}

  @default_parsers [Escalated.Services.Email.Inbound.PostmarkParser]

  def inbound(conn, params) do
    case verify_secret(conn) do
      :ok ->
        handle_authorized(conn, params)

      :error ->
        conn
        |> put_status(401)
        |> json(%{error: "missing or invalid inbound secret"})
    end
  end

  # ---------- private ----------

  defp handle_authorized(conn, params) do
    adapter =
      Map.get(params, "adapter") ||
        get_req_header(conn, "x-escalated-adapter") |> List.first()

    if adapter in [nil, ""] do
      conn
      |> put_status(400)
      |> json(%{error: "missing adapter"})
    else
      case Enum.find(parsers(), &(&1.name() == adapter)) do
        nil ->
          conn
          |> put_status(400)
          |> json(%{error: "unknown adapter: #{adapter}"})

        parser ->
          dispatch_to_parser(conn, parser, params)
      end
    end
  end

  defp dispatch_to_parser(conn, parser, params) do
    # Phoenix has already JSON-decoded the body into params; we
    # pass it straight through for the parser to map.
    case parser.parse(params) do
      {:ok, message} ->
        case process_message(message, &save_inline_attachments/2) do
          {:ok, result} ->
            json(conn, %{
              "status" => status_string(result.outcome),
              "outcome" => Atom.to_string(result.outcome),
              "ticket_id" => result.ticket_id,
              "reply_id" => result.reply_id,
              "pending_attachment_downloads" => result.pending_attachment_downloads,
              "reason" => Map.get(result, :reason)
            })

          {:error, _reason} ->
            conn
            |> put_status(500)
            |> json(%{error: "processing failed"})
        end

      {:error, :ses_storage} ->
        conn
        |> put_status(500)
        |> json(%{error: "stored message unavailable"})

      {:error, _reason} ->
        conn
        |> put_status(400)
        |> json(%{error: "invalid payload"})
    end
  end

  @doc false
  # `store` runs inside the delivery, after the ticket or reply is written, so
  # a failure rolls the delivery back and the provider retries it.
  def process_message(message, store \\ fn _message, _result -> :ok end) do
    options = Map.put(InboundEmailSettings.current(), :inbound_secret, inbound_secret())

    Delivery.once(message, fn ->
      with {:ok, result} <- route(message, options),
           :ok <- store.(message, result) do
        {:ok, result}
      end
    end)
  end

  defp route(message, options),
    do: Service.process(message, default_lookup(), default_writer(), options)

  # Inline attachments (Postmark content, the raw MIME of SES mail) go to the
  # host's `:save_inbound_attachments` callback, as the IMAP poller's
  # `:save_attachments` option does. Provider-hosted files are returned in
  # `pending_attachment_downloads` instead. Without a callback they are
  # dropped, as before, and a warning says so.
  defp save_inline_attachments(message, result) do
    files = Enum.filter(Map.get(message, :attachments) || [], &inline_attachment?/1)
    save = Escalated.config(:save_inbound_attachments)

    cond do
      files == [] or result.outcome in [:ignored, :rejected, :skipped] ->
        :ok

      is_function(save, 2) ->
        case save.(%{message | attachments: files}, result) do
          :ok -> :ok
          _ -> {:error, :attachments_not_saved}
        end

      true ->
        Logger.warning(
          "[InboundEmailController] dropped #{length(files)} inline attachment(s); " <>
            "set :save_inbound_attachments to keep them"
        )

        :ok
    end
  end

  defp inline_attachment?(attachment) do
    content = Map.get(attachment, :content)
    is_binary(content) and content != ""
  end

  defp status_string(:replied_to_existing), do: "matched"
  defp status_string(:created_new), do: "created"
  defp status_string(:skipped), do: "skipped"
  defp status_string(:rejected), do: "rejected"
  defp status_string(:ignored), do: "ignored"

  defp default_lookup do
    repo = Escalated.repo()

    %{
      get_ticket_by_id: fn id -> repo.get(Ticket, id) end,
      get_ticket_by_reference: fn ref -> repo.get_by(Ticket, reference: ref) end,
      requester_emails: &requester_emails(repo, &1),
      get_user: &agent_user/1,
      can_reply?: &agent_can_reply?/3
    }
  end

  # The staff member an agent reply address names, through the same lookup
  # ticket access uses (tenant-scoped with tenancy on), with the email their
  # notifications went to: a host's resolver may return only the id and roles,
  # and with string keys.
  defp agent_user(user_id) do
    user = if Escalated.config(:user_schema), do: Escalated.TicketVisibility.load_user(user_id)

    user &&
      Map.merge(user, %{
        id: Escalated.TicketAccess.user_id(user),
        email: Escalated.Notifications.user_email(user_id)
      })
  rescue
    Ecto.Query.CastError -> nil
  end

  # Staff (the agent or admin gate), able to see this ticket (department and
  # account scoping), and, while roles and permissions are on, holding
  # reply.create (reply.create_internal for a #note).
  defp agent_can_reply?(user, ticket, kind) do
    permission = if kind == :note, do: "reply.create_internal", else: "reply.create"

    (Escalated.Permissions.agent?(user) or Escalated.Permissions.admin?(user)) and
      Escalated.TicketVisibility.can_view?(ticket, user) and
      Escalated.Permissions.allows?(user, permission)
  end

  # Every address that identifies the ticket's requester: the inline guest
  # email, the Contact's email (verified guest tickets carry only a
  # contact), and the requester user's email.
  defp requester_emails(repo, ticket) do
    [ticket.guest_email, contact_email(repo, ticket), requester_user_email(ticket)]
  end

  defp contact_email(_repo, %{contact_id: nil}), do: nil

  defp contact_email(repo, %{contact_id: contact_id}) do
    case repo.get(Contact, contact_id) do
      %Contact{email: email} -> email
      _ -> nil
    end
  end

  defp requester_user_email(%{requester_id: nil}), do: nil
  defp requester_user_email(%{requester_type: "guest"}), do: nil

  defp requester_user_email(%{requester_id: requester_id}) do
    case Escalated.config(:user_schema) do
      nil ->
        nil

      user_schema ->
        case Escalated.user_repo().get(user_schema, requester_id) do
          %{email: email} -> email
          _ -> nil
        end
    end
  end

  defp default_writer do
    %{
      create: fn attrs -> TicketService.create(attrs) end,
      add_reply: fn ticket, attrs -> TicketService.reply(ticket, attrs) end,
      reopen: fn ticket, actor_id ->
        TicketService.transition_status(ticket, "reopened", actor_id: actor_id)
      end,
      add_agent_reply: fn ticket, user, attrs ->
        TicketService.reply(ticket, %{
          body: attrs.body,
          author_id: user.id,
          is_internal: attrs.is_internal
        })
      end,
      notify_rejection: &AgentReplyRejection.notify/1
    }
  end

  defp parsers, do: Application.get_env(:escalated, :inbound_parsers, @default_parsers)

  defp inbound_secret, do: Application.get_env(:escalated, :email_inbound_secret, "") || ""

  defp verify_secret(conn) do
    expected = inbound_secret()
    provided = conn |> get_req_header("x-escalated-inbound-secret") |> List.first()

    cond do
      expected == "" ->
        :error

      is_nil(provided) ->
        :error

      Plug.Crypto.secure_compare(expected, provided) ->
        :ok

      true ->
        :error
    end
  end
end
