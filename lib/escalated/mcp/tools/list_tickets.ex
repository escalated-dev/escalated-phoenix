defmodule Escalated.Mcp.Tools.ListTickets do
  @moduledoc "list_tickets: the tickets the agent can see, most recently active first."
  use Escalated.Mcp.Tool

  import Ecto.Query

  alias Escalated.Mcp.TicketPresenter
  alias Escalated.Schemas.{Department, Ticket}

  @default_limit 20
  @max_limit 50

  @impl true
  def name, do: "list_tickets"

  @impl true
  def title, do: "List tickets"

  @impl true
  def description,
    do:
      "List support tickets you can see, most recently active first. Filter by status, " <>
        "by tickets assigned to you, unassigned tickets, department or a search term. " <>
        "Snoozed tickets are left out. Returns summaries; call get_ticket for the conversation."

  @impl true
  def properties do
    %{
      "status" => %{
        "type" => "string",
        "enum" => Ticket.statuses(),
        "description" => "Only tickets with this status."
      },
      "assigned_to_me" => %{"type" => "boolean", "description" => "Only tickets assigned to you."},
      "unassigned" => %{"type" => "boolean", "description" => "Only tickets with no assignee."},
      "department" => %{"type" => "string", "description" => "Department name, slug or id."},
      "search" => %{
        "type" => "string",
        "description" => "Words to match in the subject, reference or opening message."
      },
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => @max_limit,
        "description" =>
          "How many tickets to return (default #{@default_limit}, at most #{@max_limit})."
      }
    }
  end

  @impl true
  def rules do
    [
      {"status", :string, in: Ticket.statuses()},
      {"assigned_to_me", :boolean, []},
      {"unassigned", :boolean, []},
      {"department", :string, max: 255},
      {"search", :string, max: 255},
      {"limit", :integer, min: 1, max: @max_limit}
    ]
  end

  @impl true
  def handle(arguments, ctx) do
    limit = Map.get(arguments, "limit", @default_limit)
    query = filter(arguments, ctx.user)
    repo = Escalated.repo()

    rows =
      from(t in query, order_by: [desc: t.updated_at, desc: t.id], limit: ^(limit + 1))
      |> repo.all()

    total = repo.aggregate(query, :count, :id)
    tickets = rows |> Enum.take(limit) |> TicketPresenter.summaries(ctx)

    %{
      "tickets" => tickets,
      "count" => length(tickets),
      "total" => total,
      "has_more" => length(rows) > limit
    }
  end

  defp filter(arguments, user) do
    Ticket
    |> by_status(Map.get(arguments, "status"))
    |> then(fn query ->
      if Map.get(arguments, "assigned_to_me"),
        do: Ticket.assigned_to(query, user.id),
        else: query
    end)
    |> then(fn query ->
      if Map.get(arguments, "unassigned"), do: Ticket.unassigned(query), else: query
    end)
    |> by_department(trimmed(arguments, "department"))
    |> by_search(trimmed(arguments, "search"))
  end

  # Snoozed tickets are left out unless asked for by status.
  defp by_status(query, nil), do: from(t in query, where: t.status != "snoozed")
  defp by_status(query, status), do: from(t in query, where: t.status == ^status)

  defp by_department(query, nil), do: query

  defp by_department(query, department) do
    id = department_id(department)
    from(t in query, where: t.department_id == ^id)
  end

  defp by_search(query, nil), do: query
  defp by_search(query, term), do: Ticket.search(query, term)

  defp trimmed(arguments, key) do
    case Map.get(arguments, key) do
      value when is_binary(value) ->
        if String.trim(value) == "", do: nil, else: String.trim(value)

      _ ->
        nil
    end
  end

  defp department_id(department) do
    repo = Escalated.repo()
    lower = String.downcase(department)

    id =
      case Integer.parse(department) do
        {int, ""} -> int
        _ -> nil
      end

    exact =
      from(d in Department,
        where: d.name == ^department or d.slug == ^department or d.id == ^(id || -1),
        order_by: [asc: d.id],
        limit: 1,
        select: d.id
      )
      |> repo.one()

    exact ||
      from(d in Department,
        where: fragment("LOWER(?)", d.name) == ^lower or fragment("LOWER(?)", d.slug) == ^lower,
        order_by: [asc: d.id],
        limit: 1,
        select: d.id
      )
      |> repo.one() ||
      error!(~s(No department named "#{department}".))
  end
end
