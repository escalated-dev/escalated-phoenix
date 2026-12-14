defmodule Escalated.Services.TicketService do
  @moduledoc """
  Core service for ticket operations: create, reply, status transitions, etc.
  """

  alias Escalated.Events
  alias Escalated.Plugins.Hooks
  alias Escalated.Schemas.{Contact, Reply, Ticket, TicketActivity, TicketStatus}

  alias Escalated.Services.{
    CustomFieldService,
    GuestAccess,
    MentionService,
    TicketStatusService
  }

  import Ecto.Query
  require Logger

  # Statuses a ticket is not open in: resolved, closed, or snoozed.
  @not_open_statuses ~w(resolved closed snoozed)

  # How close a due SLA target has to be for the ticket to be "at risk".
  @sla_at_risk_minutes 60

  @doc """
  Creates a new ticket.

  When the attrs carry a `:guest_email` (or `"guest_email"`) and no
  `:contact_id`, a Contact is resolved/created (Pattern B dedupe)
  and `:contact_id` is injected into the changeset attrs.
  """
  def create(attrs), do: create(attrs, [])

  @doc """
  Creates a ticket with custom field values.

  ## Options

    * `:custom_fields` - the checked changes from
      `Escalated.Services.CustomFieldService.validate/2`, stored with the
      ticket in the same transaction, before the created events fire.
  """
  def create(attrs, opts) do
    changes = Keyword.get(opts, :custom_fields, [])

    if changes != [] or Escalated.TicketVisibility.enabled?() or
         Escalated.TicketVisibility.accounts?() do
      Escalated.repo().transaction(fn ->
        case do_create(attrs, changes) do
          {:ok, ticket} -> ticket
          {:error, reason} -> Escalated.repo().rollback(reason)
        end
      end)
    else
      do_create(attrs, changes)
    end
  end

  defp do_create(attrs, changes) do
    repo = Escalated.repo()
    attrs = resolve_contact(attrs, repo)

    attrs
    |> insert()
    |> case do
      {:ok, ticket} ->
        CustomFieldService.save(ticket.id, changes)
        created(ticket)
        {:ok, ticket}

      error ->
        error
    end
  end

  @doc """
  Checks and stores the `custom_fields` a ticket update sent (keyed by slug).
  Only the keys sent are checked and written. Returns `:ok` or
  `{:error, %{"custom_fields.<slug>" => [message]}}`.
  """
  def save_custom_fields(%Ticket{} = ticket, sent) do
    with {:ok, changes} <- CustomFieldService.validate(sent, :update) do
      CustomFieldService.save(ticket.id, changes)
    end
  end

  @doc """
  Updates a ticket's subject and description (escalated-laravel's agent
  `tickets.update`) and the `custom_fields` it sent, together. Everything is
  checked before anything is written. Emits `ticket.updated`.
  """
  def update_details(%Ticket{} = ticket, params, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    attrs = Map.take(params, ["subject", "description"])
    changeset = Ticket.changeset(ticket, attrs)

    with {:ok, changes} <- CustomFieldService.validate(CustomFieldService.param(params), :update),
         true <- changeset.valid? || {:error, changeset},
         {:ok, updated} <-
           Escalated.repo().transaction(fn ->
             updated = Escalated.repo().update!(changeset)
             CustomFieldService.save(ticket.id, changes)
             updated
           end) do
      log_activity(updated, "updated", Keyword.get(opts, :actor_id), %{
        fields: Map.keys(attrs) ++ Enum.map(changes, fn {f, _} -> "custom_fields.#{f.slug}" end)
      })

      Events.emit("ticket.updated", %{ticket: updated})
      {:ok, updated}
    end
  end

  @doc "Consumes mailbox proof and creates the guest ticket atomically."
  def create_guest(params, attrs) do
    address = GuestAccess.email(attrs[:guest_email])

    attrs =
      Map.merge(attrs, %{
        guest_email: address,
        guest_token: nil,
        requester_id: nil,
        requester_type: "guest"
      })

    case GuestAccess.consume(Map.put(params, "email", address), "ticket", attrs, fn ->
           with {:ok, ticket} <- attrs |> resolve_contact(Escalated.repo()) |> insert() do
             {:ok, GuestAccess.issue(ticket, "ticket", address)}
           end
         end) do
      {:ok, result} ->
        ticket = Escalated.repo().get!(Ticket, result["ticket_id"])
        if not result["_replayed"], do: created(ticket)
        {:ok, ticket, result}

      error ->
        error
    end
  end

  defp created(ticket) do
    log_activity(ticket, "created", nil, %{})
    maybe_attach_sla(ticket)
    Hooks.do_action("ticket_created", [ticket])
    Events.emit("ticket.created", %{ticket: ticket})
  end

  # A 40-bit reference collides about once in 2^40 draws, so two collisions in
  # a row will not happen on a real site. The bound only stops a broken
  # generator from looping.
  @reference_attempts 3

  @doc """
  Inserts a ticket built from `attrs`, and nothing else: no activity, SLA,
  hooks, webhooks or workflows. `create/1`, `split_ticket/3` and
  `Escalated.Services.ChatSessionService.start_session/1` all insert through it.

  The reference is random, so it can already be taken. When the insert fails on
  the unique index on `reference`, the same ticket is inserted again under a
  fresh reference, up to three attempts in all. Any other error is returned at
  once.

  Inside a transaction (the guest proof, a split, a chat session) the insert
  runs in a savepoint, so a PostgreSQL reference collision does not abort the
  surrounding transaction before the reference can be retried. Outside one it
  is a plain insert: PostgreSQL refuses a savepoint when no transaction is
  open, and a failed statement there aborts nothing.
  """
  def insert(attrs, account_source \\ nil) do
    %Ticket{}
    |> Ticket.changeset(attrs)
    |> customer_activity()
    |> Escalated.TicketAccounts.resolve(account_source)
    |> insert_with_fresh_reference(Escalated.repo(), @reference_attempts)
  end

  # A new ticket is customer activity for the agents' unread markers (ADR
  # 2026-11-05-agent-panel-data); an imported one is not.
  defp customer_activity(changeset) do
    if Escalated.Import.Context.importing?(),
      do: changeset,
      else:
        Ecto.Changeset.put_change(
          changeset,
          :last_customer_activity_at,
          DateTime.utc_now() |> DateTime.truncate(:second)
        )
  end

  # Retries with the changeset as it was before the insert: the failed one
  # carries the constraint error and would never reach the database again.
  defp insert_with_fresh_reference(changeset, repo, attempts_left) do
    case insert_recoverably(repo, changeset) do
      {:error, %Ecto.Changeset{} = failed} when attempts_left > 1 ->
        if Ticket.reference_taken?(failed) do
          changeset
          |> Ticket.put_new_reference()
          |> insert_with_fresh_reference(repo, attempts_left - 1)
        else
          {:error, failed}
        end

      result ->
        result
    end
  end

  # An insert whose constraint error the caller recovers from. The savepoint is
  # only valid, and only needed, when a transaction is already open.
  defp insert_recoverably(repo, changeset) do
    if repo.in_transaction?(),
      do: repo.insert(changeset, mode: :savepoint),
      else: repo.insert(changeset)
  end

  # Resolve/create a Contact when guest_email is in attrs and contact_id is not
  # already set. Returns attrs with :contact_id injected. Inline guest_*
  # fields remain for backwards-compat dual-read.
  defp resolve_contact(attrs, repo) do
    guest_email = Map.get(attrs, :guest_email) || Map.get(attrs, "guest_email")
    existing_contact_id = Map.get(attrs, :contact_id) || Map.get(attrs, "contact_id")

    cond do
      not is_nil(existing_contact_id) ->
        attrs

      is_binary(guest_email) and guest_email != "" ->
        guest_name = Map.get(attrs, :guest_name) || Map.get(attrs, "guest_name")

        case find_or_create_contact(guest_email, guest_name, repo) do
          {:ok, %Contact{id: id}} -> Map.put(attrs, :contact_id, id)
          _ -> attrs
        end

      true ->
        attrs
    end
  end

  defp find_or_create_contact(email, name, repo) do
    normalized = Contact.normalize_email(email)
    existing = repo.get_by(Contact, email: normalized)

    case existing do
      %Contact{} ->
        {:ok, existing}

      nil ->
        %Contact{}
        |> Contact.changeset(%{email: normalized, name: name, metadata: %{}})
        |> then(&insert_recoverably(repo, &1))
        |> case do
          {:error, changeset} ->
            case repo.get_by(Contact, email: normalized) do
              %Contact{} = winner -> {:ok, winner}
              _ -> {:error, changeset}
            end

          result ->
            result
        end
    end
  end

  @doc """
  Adds a reply (or internal note) to a ticket.

  The reply, its activity entry and the ticket's first response time are saved
  in one transaction; if any of them fails, none is kept. Hooks, mentions,
  webhooks, notification emails and workflows run only after that transaction
  commits.

  ## Options

    * `:notify` - `false` sends no notification email for this reply (live
      chat messages). Defaults to `true`.
    * `:author` - `:system` marks a reply with no `author_id` as written by
      Escalated itself (a workflow's canned reply), so it is emailed to the
      requester. Otherwise a reply with no author is the requester's own (a
      guest writing through the widget, the guest page or email).
    * `:source` - where the reply came from, e.g. `"mcp"` for one an AI
      assistant made through the MCP server (docs/mcp.md). Recorded as
      `source` in the `reply_added` / `note_added` activity details and in
      the `reply.created` / `note.created` event context. Replies have no
      metadata column, so the activity is where it is kept.
  """
  def reply(ticket, attrs, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()

    reply_attrs =
      attrs
      |> Map.put(:ticket_id, ticket.id)

    repo.transaction(fn ->
      with {:ok, reply} <- repo.insert(Reply.changeset(%Reply{}, reply_attrs)),
           {:ok, _} <- record_reply(repo, ticket, reply, Keyword.get(opts, :source)) do
        reply
      else
        {:error, error} -> repo.rollback(error)
      end
    end)
    |> case do
      {:ok, reply} ->
        reply_hook = if reply.is_internal, do: "internal_note_added", else: "ticket_replied"
        Hooks.do_action(reply_hook, [reply, ticket])

        # @mentions only apply to internal notes — an agent naming a colleague
        # in a private note. Public replies never mention (they go to the
        # requester, not other agents). Mirrors the Laravel reference.
        if reply.is_internal, do: process_mentions(reply, ticket)

        # Replies and notes a workflow writes run no workflows (see
        # WorkflowRunner.without_workflows/1), so neither event can recurse.
        event = if reply.is_internal, do: "note.created", else: "reply.created"

        context = %{
          ticket: ticket,
          reply: reply,
          notify: Keyword.get(opts, :notify, true),
          author: Keyword.get(opts, :author)
        }

        Events.emit(event, put_source(context, Keyword.get(opts, :source)))

        {:ok, reply}

      error ->
        error
    end
  end

  defp put_source(map, nil), do: map
  defp put_source(map, source), do: Map.put(map, :source, source)

  defp record_reply(repo, ticket, reply, source) do
    action = if reply.is_internal, do: "note_added", else: "reply_added"
    details = put_source(%{reply_id: reply.id}, source)

    with {:ok, _} <- log_activity(ticket, action, reply.author_id, details) do
      # Track first response
      if !reply.is_internal && is_nil(ticket.first_response_at) &&
           reply.author_id != ticket.requester_id do
        ticket
        |> Ticket.changeset(%{first_response_at: DateTime.utc_now()})
        |> repo.update()
      else
        {:ok, ticket}
      end
    end
  end

  @doc """
  Transitions a ticket to a new status: a built-in status, or a custom
  status's slug (`Escalated.Schemas.TicketStatus`). A custom status sets the
  built-in status to its category's anchor and records itself in
  `ticket_status_id`; a built-in status clears `ticket_status_id`.
  """
  def transition_status(ticket, new_status, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)
    note = Keyword.get(opts, :note)

    {new_status, custom} = status_target(new_status)

    # A move between custom statuses with the same anchor keeps the
    # lifecycle stamps and does not repeat ticket.resolved and the like.
    sub_status_move? = custom != nil and new_status == ticket.status

    updates =
      if sub_status_move?,
        do: %{status: new_status},
        else: Map.merge(%{status: new_status}, status_stamps(new_status))

    ticket
    |> Ticket.changeset(updates)
    |> Ecto.Changeset.put_change(:ticket_status_id, custom && custom.id)
    |> repo.update()
    |> case do
      {:ok, updated} ->
        announce_status_change(ticket, updated,
          actor_id: actor_id,
          note: note,
          custom_status: custom && custom.slug,
          sub_status_move: sub_status_move?
        )

        {:ok, updated}

      error ->
        error
    end
  end

  # A custom status's slug sets the built-in status to its category's anchor
  # and records the custom status; a built-in status clears it. An unknown
  # value is passed on for the changeset to reject.
  defp status_target(value) do
    case TicketStatusService.resolve(value) do
      {:custom, status} -> {TicketStatus.anchor(status.category), status}
      {:builtin, status} -> {status, nil}
      :unknown -> {value, nil}
    end
  end

  defp status_stamps("resolved"), do: %{resolved_at: DateTime.utc_now()}
  defp status_stamps("closed"), do: %{closed_at: DateTime.utc_now()}
  defp status_stamps("reopened"), do: %{resolved_at: nil, closed_at: nil}
  defp status_stamps(_status), do: %{}

  @doc """
  Records and announces a status change that has already been saved:
  the activity row, the plugin hooks, and the `ticket.updated`,
  `ticket.status_changed` and specific (`ticket.closed`, ...) events.

  `transition_status/3` calls it after its update; a service that changes the
  status as part of a larger transaction (a merge) calls it after the commit.
  `previous` is the ticket as it was before the change.
  """
  def announce_status_change(%Ticket{} = previous, %Ticket{} = updated, opts \\ []) do
    actor_id = Keyword.get(opts, :actor_id)
    note = Keyword.get(opts, :note)
    new_status = updated.status

    details = %{from: previous.status, to: new_status}
    details = if note, do: Map.put(details, :note, note), else: details

    details =
      case Keyword.get(opts, :custom_status) do
        nil -> details
        slug -> Map.put(details, :custom_status, slug)
      end

    log_activity(updated, "status_changed", actor_id, details)
    Hooks.do_action("ticket_status_changed", [updated, previous.status, new_status])
    Events.emit("ticket.updated", %{ticket: updated})

    Events.emit("ticket.status_changed", %{
      ticket: updated,
      from: previous.status,
      actor_id: actor_id
    })

    unless Keyword.get(opts, :sub_status_move, false) do
      maybe_dispatch_status_hook(updated, new_status)
      maybe_dispatch_status_webhook(updated, new_status)
    end

    :ok
  end

  @doc """
  Changes a ticket's priority.
  """
  def change_priority(ticket, new_priority, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)

    ticket
    |> Ticket.changeset(%{priority: new_priority})
    |> repo.update()
    |> case do
      {:ok, updated} ->
        log_activity(updated, "priority_changed", actor_id, %{
          from: ticket.priority,
          to: new_priority
        })

        Hooks.do_action("ticket_priority_changed", [updated, ticket.priority, new_priority])
        Events.emit("ticket.updated", %{ticket: updated})
        Events.emit("ticket.priority_changed", %{ticket: updated})
        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Changes a ticket's department.
  """
  def change_department(ticket, department, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)

    Escalated.TicketVisibility.with_user(nil, fn ->
      do_change_department(ticket, department, opts)
    end)
  end

  defp do_change_department(ticket, department, opts) do
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)

    ticket
    |> Ticket.changeset(%{department_id: department.id})
    |> repo.update()
    |> case do
      {:ok, updated} ->
        log_activity(updated, "department_changed", actor_id, %{
          from_id: ticket.department_id,
          to_id: department.id,
          to_name: department.name
        })

        Events.emit("ticket.updated", %{ticket: updated})
        Events.emit("ticket.department_changed", %{ticket: updated})
        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Adds tags to a ticket.
  """
  def add_tags(ticket, tag_ids, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)
    tags = repo.all(from(t in Escalated.Schemas.Tag, where: t.id in ^tag_ids))

    ticket = repo.preload(ticket, :tags)
    existing_ids = Enum.map(ticket.tags, & &1.id)
    new_tags = Enum.reject(tags, fn t -> t.id in existing_ids end)
    all_tags = ticket.tags ++ new_tags

    ticket
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_assoc(:tags, all_tags)
    |> repo.update()
    |> case do
      {:ok, updated} ->
        log_activity(updated, "tags_added", actor_id, %{tag_ids: Enum.map(new_tags, & &1.id)})

        Enum.each(new_tags, fn tag ->
          Events.emit("ticket.tag_added", %{ticket: updated, tag: tag})
        end)

        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Removes tags from a ticket.
  """
  def remove_tags(ticket, tag_ids, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)

    ticket = repo.preload(ticket, :tags)
    {removed, remaining} = Enum.split_with(ticket.tags, fn t -> t.id in tag_ids end)

    ticket
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_assoc(:tags, remaining)
    |> repo.update()
    |> case do
      {:ok, updated} ->
        log_activity(updated, "tags_removed", actor_id, %{tag_ids: tag_ids})

        # Only tags the ticket actually had: removing an absent tag changes nothing.
        Enum.each(removed, fn tag ->
          Events.emit("ticket.tag_removed", %{ticket: updated, tag: tag})
        end)

        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Snoozes a ticket until a given datetime.

  Transitions the ticket to "snoozed" status, records the previous status,
  and stores who snoozed it and until when.

  ## Parameters

    * `ticket` - the ticket to snooze
    * `until` - a `DateTime` for when the ticket should wake
    * `opts` - keyword list with `:actor_id`

  ## Returns

    * `{:ok, ticket}` on success
    * `{:error, changeset}` on failure
  """
  def snooze_ticket(ticket, until, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)

    ticket
    |> Ticket.changeset(%{
      status: "snoozed",
      status_before_snooze: ticket.status,
      snoozed_until: until,
      snoozed_by: actor_id
    })
    |> repo.update()
    |> case do
      {:ok, updated} ->
        log_activity(updated, "snoozed", actor_id, %{
          until: DateTime.to_iso8601(until),
          previous_status: ticket.status
        })

        Events.emit("ticket.updated", %{ticket: updated})
        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Splits a ticket by creating a new ticket from a specific reply.

  Copies metadata from the original ticket, links both tickets via metadata,
  and logs activity on both tickets.

  ## Parameters

    * `ticket` - the original ticket struct
    * `reply` - the reply to use as the basis for the new ticket
    * `opts` - keyword list of options:
      * `:actor_id` - ID of the user performing the split
      * `:subject` - optional subject override for the new ticket

  ## Returns

    * `{:ok, new_ticket}` on success
    * `{:error, changeset}` on failure
  """
  def split_ticket(ticket, reply, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    Escalated.TicketVisibility.assert_record!(reply)
    if reply.ticket_id != ticket.id, do: Escalated.TicketVisibility.deny!()
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)
    subject = Keyword.get(opts, :subject, "Split from #{ticket.reference}: #{ticket.subject}")

    new_ticket_attrs = %{
      subject: subject,
      description: reply.body,
      status: "open",
      priority: ticket.priority,
      ticket_type: ticket.ticket_type,
      department_id: ticket.department_id,
      requester_id: ticket.requester_id,
      requester_type: ticket.requester_type,
      guest_name: ticket.guest_name,
      guest_email: ticket.guest_email,
      metadata:
        Map.merge(ticket.metadata || %{}, %{
          "split_from_ticket_id" => ticket.id,
          "split_from_reply_id" => reply.id
        })
    }

    new_ticket_attrs
    |> insert(ticket)
    |> case do
      {:ok, new_ticket} ->
        # Update original ticket metadata to link to the new ticket
        original_splits = Map.get(ticket.metadata || %{}, "split_ticket_ids", [])

        ticket
        |> Ticket.changeset(%{
          metadata:
            Map.put(
              ticket.metadata || %{},
              "split_ticket_ids",
              original_splits ++ [new_ticket.id]
            )
        })
        |> repo.update()

        # Log activity on both tickets
        log_activity(ticket, "ticket_split", actor_id, %{
          new_ticket_id: new_ticket.id,
          new_ticket_reference: new_ticket.reference,
          reply_id: reply.id
        })

        log_activity(new_ticket, "created_from_split", actor_id, %{
          original_ticket_id: ticket.id,
          original_ticket_reference: ticket.reference,
          reply_id: reply.id
        })

        {:ok, new_ticket}

      error ->
        error
    end
  end

  @doc """
  Unsnoozes a ticket, restoring its previous status.

  Clears the snooze fields and transitions back to the status the ticket
  had before it was snoozed (defaults to "open").

  ## Parameters

    * `ticket` - the snoozed ticket
    * `opts` - keyword list with `:actor_id`

  ## Returns

    * `{:ok, ticket}` on success
    * `{:error, changeset}` on failure
  """
  def unsnooze_ticket(ticket, opts \\ []) do
    Escalated.TicketVisibility.assert_record!(ticket)
    repo = Escalated.repo()
    actor_id = Keyword.get(opts, :actor_id)
    restore_status = ticket.status_before_snooze || "open"

    ticket
    |> Ticket.changeset(%{
      status: restore_status,
      status_before_snooze: nil,
      snoozed_until: nil,
      snoozed_by: nil
    })
    |> repo.update()
    |> case do
      {:ok, updated} ->
        log_activity(updated, "unsnoozed", actor_id, %{
          restored_status: restore_status
        })

        Events.emit("ticket.updated", %{ticket: updated})
        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Wakes all tickets whose snooze period has elapsed.

  Returns a list of `{:ok, ticket}` tuples for each ticket that was woken.
  """
  def wake_snoozed_tickets do
    repo = Escalated.repo()
    tickets = repo.all(Ticket.wake_due())

    Enum.map(tickets, fn ticket ->
      unsnooze_ticket(ticket)
    end)
  end

  @doc """
  Lists tickets with optional filters.

  Besides the column filters, `open: true` keeps unresolved, unsnoozed
  tickets, `sla_at_risk: true` those whose SLA is breached or falls due within
  the hour, `resolved_today: true` those resolved since the start of the day
  (UTC), `updated_within_hours: n` those updated in the last `n` hours, and
  `sort_by` (`created_at`, `updated_at`, `priority`, `status`) with `sort_dir`
  (`asc`, or `desc` by default) orders them.
  """
  def list(filters \\ %{}) do
    repo = Escalated.repo()

    query =
      filters
      |> filter_query()
      |> sort(filters)

    query = Hooks.apply_filters("ticket_list_query", query, [filters])
    tickets = repo.all(paginate(query, filters))
    Hooks.apply_filters("ticket_list_data", tickets, [filters])
  end

  @doc """
  The number of tickets `list/1` would return for `filters`. The agent inbox
  counts through this, so a count and the list it labels cannot disagree.
  """
  def count(filters \\ %{}) do
    query = Hooks.apply_filters("ticket_list_query", filter_query(filters), [filters])

    query
    |> exclude(:order_by)
    |> exclude(:preload)
    |> Escalated.repo().aggregate(:count)
  end

  defp paginate(query, %{page: page, per_page: size}) do
    from t in query, limit: ^size, offset: ^((page - 1) * size)
  end

  defp paginate(query, _), do: query

  defp since(query, %{updated_since: %DateTime{} = at}),
    do: from(t in query, where: t.updated_at >= ^at)

  defp since(query, _), do: query

  defp filter_query(filters) do
    Ticket
    |> since(filters)
    |> maybe_status(filters)
    |> maybe_open(filters)
    |> maybe_filter(:priority, filters)
    |> maybe_filter(:department_id, filters)
    |> maybe_filter(:assigned_to, filters)
    |> maybe_filter(:requester_id, filters)
    |> maybe_filter(:ticket_type, filters)
    |> maybe_account(filters)
    |> maybe_search(filters)
    |> maybe_unassigned(filters)
    |> maybe_breached(filters)
    |> maybe_sla_at_risk(filters)
    |> maybe_resolved_today(filters)
    |> maybe_updated_within(filters)
    |> maybe_unread_for(filters)
  end

  # `unread_for: user_id` keeps the tickets unread for that agent (the agent
  # inbox's `unread` counts, ADR 2026-11-05-agent-panel-data).
  defp maybe_unread_for(query, %{unread_for: user_id}) when not is_nil(user_id),
    do: Escalated.AgentPanel.only_unread(query, user_id)

  defp maybe_unread_for(query, _filters), do: query

  @doc """
  Finds a ticket by reference or ID.
  """
  def find(reference) when is_binary(reference) do
    repo = Escalated.repo()

    repo.get_by(Ticket, reference: reference) ||
      case Integer.parse(reference) do
        {id, ""} when id > 0 and id <= 9_223_372_036_854_775_807 -> repo.get(Ticket, id)
        _ -> nil
      end
  end

  def find(id) when is_integer(id) do
    Escalated.repo().get(Ticket, id)
  end

  defp maybe_account(query, filters) do
    if Map.has_key?(filters, :account_type) or Map.has_key?(filters, :account_id) do
      case Escalated.TicketVisibility.pair(%{
             type: filters[:account_type],
             id: filters[:account_id]
           }) do
        %{type: type, id: id} -> Escalated.TicketVisibility.Query.exact_account(query, type, id)
        nil -> where(query, false)
      end
    else
      query
    end
  end

  # Private helpers

  # Extract, resolve and record @mentions in an internal note, delegating
  # delivery to the host via the `agent_mentioned` hook. Rescued so a bad
  # mention resolution can never break the note insert that triggered it
  # (same safety contract as `WorkflowRunner.run_guarded/2`).
  defp process_mentions(reply, ticket) do
    MentionService.process_reply_mentions(reply, ticket)
    :ok
  rescue
    error ->
      Logger.error(
        "[TicketService] mention processing crashed for reply ##{reply.id}: #{Exception.message(error)}"
      )

      :ok
  end

  # Fire the specialized lifecycle hook for terminal/reopen status transitions,
  # in addition to the generic ticket_status_changed action.
  defp maybe_dispatch_status_hook(ticket, status) do
    case status_hook(status) do
      nil -> :ok
      hook -> Hooks.do_action(hook, [ticket])
    end
  end

  defp status_hook("resolved"), do: "ticket_resolved"
  defp status_hook("closed"), do: "ticket_closed"
  defp status_hook("reopened"), do: "ticket_reopened"
  defp status_hook(_status), do: nil

  # Emit the specific event for terminal, reopen and escalation transitions,
  # in addition to the generic ticket.status_changed event.
  defp maybe_dispatch_status_webhook(ticket, status) do
    case status_webhook_event(status) do
      nil -> :ok
      event -> Events.emit(event, %{ticket: ticket})
    end
  end

  defp status_webhook_event("resolved"), do: "ticket.resolved"
  defp status_webhook_event("closed"), do: "ticket.closed"
  defp status_webhook_event("reopened"), do: "ticket.reopened"
  defp status_webhook_event("escalated"), do: "ticket.escalated"
  defp status_webhook_event(_status), do: nil

  defp log_activity(ticket, action, causer_id, details) do
    repo = Escalated.repo()

    %TicketActivity{}
    |> TicketActivity.changeset(%{
      ticket_id: ticket.id,
      action: action,
      causer_id: causer_id,
      details: details,
      description: "#{action}: #{inspect(details)}"
    })
    |> repo.insert()
  end

  defp maybe_attach_sla(ticket) do
    config = Escalated.configuration()

    if Escalated.Config.sla_enabled?(config) do
      Escalated.Services.SlaService.attach_policy(ticket)
    end
  end

  defp maybe_filter(query, key, filters) do
    case Map.get(filters, key) do
      nil -> query
      value -> from(t in query, where: field(t, ^key) == ^value)
    end
  end

  # A custom status's slug filters by the custom status; anything else by the
  # built-in status, as before.
  defp maybe_status(query, %{status: value} = filters) when is_binary(value) do
    case TicketStatusService.resolve(value) do
      {:custom, status} -> from(t in query, where: t.ticket_status_id == ^status.id)
      _ -> maybe_filter(query, :status, filters)
    end
  end

  defp maybe_status(query, filters), do: maybe_filter(query, :status, filters)

  defp maybe_search(query, %{search: term}) when is_binary(term) and term != "" do
    Ticket.search(query, term)
  end

  defp maybe_search(query, _), do: query

  defp maybe_unassigned(query, %{unassigned: true}), do: Ticket.unassigned(query)
  defp maybe_unassigned(query, _), do: query

  defp maybe_breached(query, %{sla_breached: true}), do: Ticket.breached_sla(query)
  defp maybe_breached(query, _), do: query

  # Not resolved or closed, and not snoozed.
  defp maybe_open(query, %{open: true}),
    do: from(t in query, where: t.status not in @not_open_statuses)

  defp maybe_open(query, _), do: query

  # Unresolved tickets whose SLA is breached, or whose first response (still
  # unsent) or resolution falls due within the hour.
  defp maybe_sla_at_risk(query, %{sla_at_risk: true}) do
    soon = DateTime.add(DateTime.utc_now(), @sla_at_risk_minutes * 60, :second)

    from(t in query,
      where:
        t.status not in @not_open_statuses and
          (t.sla_breached == true or
             (is_nil(t.first_response_at) and t.sla_first_response_due_at <= ^soon) or
             t.sla_resolution_due_at <= ^soon)
    )
  end

  defp maybe_sla_at_risk(query, _), do: query

  defp maybe_resolved_today(query, %{resolved_today: true}) do
    start = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")
    from(t in query, where: t.resolved_at >= ^start)
  end

  defp maybe_resolved_today(query, _), do: query

  defp maybe_updated_within(query, %{updated_within_hours: hours})
       when is_integer(hours) and hours > 0 do
    since = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
    from(t in query, where: t.updated_at >= ^since)
  end

  defp maybe_updated_within(query, _), do: query

  defp sort(query, filters) do
    dir = if Map.get(filters, :sort_dir) == "asc", do: :asc, else: :desc

    case Map.get(filters, :sort_by) do
      "updated_at" -> from(t in query, order_by: [{^dir, t.updated_at}, {^dir, t.id}])
      "priority" -> from(t in query, order_by: [{^dir, t.priority}, {^dir, t.id}])
      "status" -> from(t in query, order_by: [{^dir, t.status}, {^dir, t.id}])
      "created_at" -> from(t in query, order_by: [{^dir, t.inserted_at}, {^dir, t.id}])
      _ -> Ticket.recent(query)
    end
  end
end
