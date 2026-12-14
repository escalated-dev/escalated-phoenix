defmodule Escalated.Serializers.StaffTicket do
  @moduledoc false
  alias Escalated.Controllers.GuestTicketView
  alias Escalated.Rendering.UserDirectory
  alias Escalated.Serializers.TicketSerializer
  alias Escalated.Services.{Followers, TicketStatusService}

  def listing(tickets) do
    directory = UserDirectory.lookup(Enum.map(tickets, & &1.assigned_to))
    tickets |> Escalated.repo().preload(:department) |> Enum.map(&summary(&1, directory))
  end

  defp summary(t, directory) do
    computed = TicketSerializer.computed_fields(t)
    {label, _} = GuestTicketView.status(t.status)

    %{
      id: t.id,
      reference: t.reference,
      subject: t.subject,
      status: t.status,
      status_label: label,
      priority: t.priority,
      priority_label: String.capitalize(t.priority),
      ticket_type: t.ticket_type || "question",
      assigned_to: t.assigned_to,
      department_id: t.department_id,
      sla_breached: t.sla_breached,
      created_at: t.inserted_at,
      updated_at: t.updated_at,
      last_customer_reply_at: t.last_customer_activity_at,
      requester: %{
        kind: kind(t),
        id: t.contact_id || t.requester_id,
        name: computed.requester_name,
        email: computed.requester_email
      },
      assignee: named(UserDirectory.get(directory, t.assigned_to)),
      department: named(t.department)
    }
    |> Map.merge(computed)
    |> Map.merge(TicketStatusService.ticket_fields(t))
  end

  defp kind(%{contact_id: id}) when not is_nil(id), do: "contact"

  defp kind(%{requester_type: type})
       when type in ["contact", "Contact", "Elixir.Escalated.Schemas.Contact"],
       do: "contact"

  defp kind(%{requester_id: nil}), do: "guest"
  defp kind(_), do: "user"

  defp named(nil), do: nil
  defp named(person), do: Map.take(person, [:id, :name])

  def detail(ticket, user_id) do
    t = Escalated.repo().preload(ticket, [:department, :tags, :replies])
    replies = Enum.sort_by(t.replies, & &1.id)
    directory = UserDirectory.lookup([t.assigned_to | Enum.map(replies, & &1.author_id)])

    summary(t, directory)
    |> Map.merge(TicketSerializer.detail_fields(t))
    |> Map.merge(%{
      description: t.description,
      channel: t.channel || "web",
      metadata: t.metadata,
      external_reference: (t.metadata || %{})["external_reference"],
      tags: Enum.map(t.tags, &Map.take(&1, [:id, :name, :color])),
      resolved_at: t.resolved_at,
      closed_at: t.closed_at,
      sla_first_response_due_at: t.sla_first_response_due_at,
      sla_resolution_due_at: t.sla_resolution_due_at,
      sla: %{
        first_response_due_at: t.sla_first_response_due_at,
        first_response_at: t.first_response_at,
        first_response_breached: breached?(t.sla_first_response_due_at, t.first_response_at),
        resolution_due_at: t.sla_resolution_due_at,
        resolution_breached: breached?(t.sla_resolution_due_at, t.resolved_at || t.closed_at)
      },
      is_following: Followers.following?(t.id, user_id),
      followers_count: Followers.count(t.id),
      replies: Enum.map(replies, &reply(&1, directory))
    })
  end

  defp breached?(nil, _), do: false
  defp breached?(due, at), do: DateTime.compare(at || DateTime.utc_now(), due) == :gt

  def reply(r), do: reply(r, UserDirectory.lookup([r.author_id]))

  defp reply(r, directory) do
    %{
      id: r.id,
      body: r.body,
      is_internal_note: r.is_internal,
      is_pinned: r.is_pinned,
      author: named(UserDirectory.get(directory, r.author_id)),
      created_at: r.inserted_at
    }
  end
end
