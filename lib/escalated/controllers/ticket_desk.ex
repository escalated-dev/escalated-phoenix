defmodule Escalated.Controllers.TicketDesk do
  @moduledoc """
  What the agent and admin ticket pages share: the props both show pages and
  both queues send, and the writes both pages post that the two desks handle
  identically (follow, macro, pin, presence).

  The admin and agent controllers delegate to these with their own scope so
  each answers on its own routes (`escalated.admin.tickets.*`,
  `escalated.agent.tickets.*`), the way escalated-laravel's two
  `TicketController`s do.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [put_flash: 3, redirect: 2, json: 2]
  import Ecto.Query, only: [from: 2]

  alias Escalated.Rendering.{Paginator, TicketPresenter, UserDirectory}
  alias Escalated.Schemas.{CannedResponse, Department, Macro, Reply, Tag}

  alias Escalated.Services.{
    AssignmentService,
    CustomFieldService,
    Followers,
    MacroService,
    SavedViewService,
    TicketService
  }

  @filter_keys ~w(status priority department_id assigned_to search unassigned sla_breached ticket_type account_type account_id
                  open sla_at_risk resolved_today updated_within_hours sort_by sort_dir)

  @flag_keys ~w(unassigned sla_breached open sla_at_risk resolved_today)

  @doc """
  The ticket queue as a paginator of rows, plus the filters sent back.
  `list_filters` are what the list is filtered by when they differ from the
  request's (the agent inbox resolves `assigned=me` and `view=<id>`).
  """
  def queue_props(conn, params, scope, list_filters \\ nil) do
    tickets = TicketService.list(atomize_filters(list_filters || params))
    path = "#{area(scope)}/tickets"

    %{
      tickets: Paginator.paginate(tickets, params, path) |> present_page(),
      filters: params,
      departments: departments(),
      tags: tags()
    }
    |> Map.merge(queue_extras(conn, scope))
  end

  defp present_page(%{data: tickets} = page), do: %{page | data: TicketPresenter.rows(tickets)}

  defp current_user_id(conn), do: Escalated.TicketAccess.user_id(conn.assigns[:current_user])

  defp queue_extras(conn, "admin") do
    %{
      agents: UserDirectory.agents(),
      savedViews: Enum.map(SavedViewService.list_for_user(current_user_id(conn)), &saved_view/1)
    }
  end

  defp queue_extras(_conn, _scope), do: %{}

  @doc """
  Assigns `ticket` to `agent_id`, or to nobody when that is blank. Someone the
  ticket cannot be assigned to is an error on `agent_id`. The current assignee
  changes nothing, also when they are no longer staff.
  """
  def assign(ticket, agent_id, opts) when agent_id in [nil, ""],
    do: AssignmentService.unassign(ticket, opts)

  def assign(ticket, agent_id, opts) do
    cond do
      unchanged?(ticket, agent_id) ->
        {:ok, ticket}

      UserDirectory.assignable?(ticket, agent_id) ->
        AssignmentService.assign(ticket, agent_id, opts)

      true ->
        {:error,
         ticket
         |> Ecto.Changeset.change()
         |> Ecto.Changeset.add_error(:agent_id, "cannot be assigned to this ticket")}
    end
  end

  defp unchanged?(ticket, id) when is_integer(id) or is_binary(id),
    do: to_string(ticket.assigned_to) == to_string(id)

  defp unchanged?(_ticket, _id), do: false

  @doc "The props both ticket pages read, apart from the scope-specific ones."
  def show_props(conn, ticket) do
    user_id = current_user_id(conn)

    %{
      ticket: TicketPresenter.staff_detail(ticket),
      departments: departments(),
      tags: tags(),
      cannedResponses: canned_responses(user_id),
      macros: macros(user_id),
      is_following: Followers.following?(ticket.id, user_id),
      followers_count: Followers.count(ticket.id),
      custom_fields: CustomFieldService.ticket_values(ticket)
    }
  end

  @doc "Follow the ticket, or stop following it."
  def follow(conn, %{"reference" => reference}, scope) do
    with_ticket(conn, reference, fn ticket ->
      message =
        case Followers.toggle(ticket.id, current_user_id(conn)) do
          :followed -> "You are now following this ticket."
          :unfollowed -> "You are no longer following this ticket."
        end

      conn |> put_flash(:info, message) |> redirect(to: ticket_path(scope, ticket))
    end)
  end

  @doc "Apply a macro the user may see to the ticket."
  def apply_macro(conn, %{"reference" => reference} = params, scope) do
    user_id = current_user_id(conn)

    with_ticket(conn, reference, fn ticket ->
      macro =
        case Integer.parse(to_string(params["macro_id"])) do
          {id, ""} -> scoped_repo().one(from(m in Macro.for_agent(user_id), where: m.id == ^id))
          _ -> nil
        end

      case macro do
        nil ->
          conn |> put_status(404) |> json(%{error: "Macro not found"})

        macro ->
          run_macro(conn, macro, ticket, scope)
      end
    end)
  end

  defp run_macro(conn, macro, ticket, scope) do
    user = conn.assigns[:current_user]

    case MacroService.missing_permission(macro, user) do
      nil ->
        MacroService.apply(Escalated.repo(), macro, ticket, Escalated.TicketAccess.user_id(user))

        conn
        |> put_flash(:info, "Macro \"#{macro.name}\" applied.")
        |> redirect(to: ticket_path(scope, ticket))

      slug ->
        message = "You do not have the required permission: " <> slug
        conn |> put_status(403) |> json(%{error: message, message: message})
    end
  end

  @doc "Pin a reply on the ticket, or unpin it."
  def pin(conn, %{"reference" => reference, "reply_id" => reply_id}, scope) do
    with_ticket(conn, reference, fn ticket ->
      reply =
        case Integer.parse(to_string(reply_id)) do
          {id, ""} ->
            Escalated.repo().one(
              from(r in Reply, where: r.id == ^id and r.ticket_id == ^ticket.id)
            )

          _ ->
            nil
        end

      case reply do
        nil ->
          conn |> put_status(404) |> json(%{error: "Reply not found"})

        reply ->
          reply |> Reply.changeset(%{is_pinned: !reply.is_pinned}) |> Escalated.repo().update!()

          conn
          |> put_flash(:info, if(reply.is_pinned, do: "Note unpinned.", else: "Note pinned."))
          |> redirect(to: ticket_path(scope, ticket))
      end
    end)
  end

  @doc "Record the viewer and answer the other people on the ticket."
  def presence(conn, %{"reference" => reference}) do
    user = conn.assigns[:current_user]

    with_ticket(conn, reference, fn ticket ->
      viewer = %{id: current_user_id(conn), name: Map.get(user, :name) || Map.get(user, :email)}
      json(conn, %{viewers: Escalated.Presence.heartbeat(ticket.id, viewer)})
    end)
  end

  @doc "The ticket page path for a desk."
  def ticket_path(scope, ticket), do: "#{area(scope)}/tickets/#{ticket.reference}"

  # Where a desk lives: {prefix}/agent, and {prefix}/admin or the host's prefix
  # while the admin is embedded (ADR 2026-11-05-embeddable-admin).
  defp area("admin"), do: Escalated.Embed.admin_base()
  defp area(scope), do: "#{prefix()}/#{scope}"

  defp with_ticket(conn, reference, fun) do
    case TicketService.find(reference) do
      nil -> conn |> put_status(404) |> json(%{error: "Ticket not found"})
      ticket -> fun.(ticket)
    end
  end

  defp departments do
    Escalated.repo().all(Department.active() |> Department.ordered())
    |> Enum.map(&%{id: &1.id, name: &1.name})
  end

  defp tags do
    Escalated.repo().all(Tag.ordered()) |> Enum.map(&%{id: &1.id, name: &1.name, color: &1.color})
  end

  defp canned_responses(user_id) do
    CannedResponse.for_agent(user_id)
    |> scoped_repo().all()
    |> Enum.map(fn c ->
      %{id: c.id, title: c.title, body: c.body, category: c.category, is_shared: c.is_shared}
    end)
  end

  defp macros(user_id) do
    Macro.for_agent(user_id)
    |> scoped_repo().all()
    |> Enum.map(&%{id: &1.id, name: &1.name, description: &1.description, actions: &1.actions})
  end

  defp saved_view(view) do
    %{
      id: view.id,
      name: view.name,
      filters: view.filters,
      is_shared: view.is_shared,
      position: view.position,
      user_id: view.user_id
    }
  end

  defp scoped_repo, do: Escalated.Tenancy.scoped_repo(Escalated.repo())

  @doc false
  def prefix, do: Escalated.config(:route_prefix, "/support")

  @doc false
  def atomize_filters(params) do
    params
    |> Map.take(@filter_keys)
    |> Enum.reduce(%{}, fn
      {_key, ""}, acc -> acc
      {_key, nil}, acc -> acc
      {key, val}, acc when key in @flag_keys -> put_flag(acc, key, val)
      {"updated_within_hours", val}, acc -> put_hours(acc, val)
      {key, val}, acc -> Map.put(acc, String.to_existing_atom(key), val)
    end)
  end

  defp put_flag(acc, key, val) do
    if flag?(val), do: Map.put(acc, String.to_existing_atom(key), true), else: acc
  end

  defp put_hours(acc, val) do
    case Integer.parse(to_string(val)) do
      {hours, ""} when hours > 0 -> Map.put(acc, :updated_within_hours, hours)
      _ -> acc
    end
  end

  @doc "Whether a query flag is on (`1`, `true`, `on`, `yes`)."
  def flag?(val), do: String.downcase(to_string(val)) in ~w(1 true on yes)
end
