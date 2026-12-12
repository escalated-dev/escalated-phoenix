defmodule Escalated.Mcp.Tools.UpdateTicket do
  @moduledoc """
  update_ticket: status, priority and "assign to me", through the same
  services as the agent UI. Off when the admin turns off
  `mcp_allow_ticket_updates`.
  """
  use Escalated.Mcp.Tool

  alias Escalated.Mcp.{Settings, TicketPresenter}
  alias Escalated.RoutePermissions
  alias Escalated.Schemas.Ticket
  alias Escalated.Services.{AssignmentService, TicketService}

  @impl true
  def name, do: "update_ticket"

  @impl true
  def title, do: "Update a ticket"

  @impl true
  def description,
    do:
      "Change a ticket's status or priority, or assign it to yourself. Give at least one " <>
        "of status, priority or assign_to_me."

  @impl true
  def properties do
    %{
      "reference" => %{
        "type" => "string",
        "description" => "The ticket reference, e.g. ESC-1042, or its numeric id."
      },
      "status" => %{"type" => "string", "enum" => statuses(), "description" => "The new status."},
      "priority" => %{
        "type" => "string",
        "enum" => Ticket.priorities(),
        "description" => "The new priority."
      },
      "assign_to_me" => %{"type" => "boolean", "description" => "true assigns the ticket to you."}
    }
  end

  @impl true
  def required, do: ["reference"]

  @impl true
  def rules do
    [
      {"reference", :string, required: true, max: 255},
      {"status", :string, in: statuses()},
      {"priority", :string, in: Ticket.priorities()},
      {"assign_to_me", :boolean, []}
    ]
  end

  @impl true
  def annotations do
    %{
      "readOnlyHint" => false,
      "destructiveHint" => false,
      "idempotentHint" => true,
      "openWorldHint" => false
    }
  end

  @impl true
  def enabled?, do: Settings.allow_ticket_updates?()

  @impl true
  def disabled_message,
    do:
      "Changing tickets from an AI assistant is turned off by your Escalated admin. " <>
        "Use add_internal_note to suggest the change, and a person can make it from the " <>
        "ticket page."

  @impl true
  def permissions_for(arguments) do
    status = arguments["status"]

    []
    |> add_if(status != nil or arguments["priority"] != nil, "ticket.edit")
    |> add_if(status in RoutePermissions.closing_statuses(), "ticket.close")
    |> add_if(assign?(arguments["assign_to_me"]), "ticket.assign")
  end

  # The permission check sees the arguments before validation casts them, so
  # it must read assign_to_me exactly as the validator will ("yes", "on" ...).
  defp assign?(value), do: Settings.boolean(value, false) == true

  # Listed to an agent who may change tickets or take them.
  @impl true
  def visible_with?(granted), do: "ticket.edit" in granted or "ticket.assign" in granted

  @impl true
  def handle(arguments, ctx) do
    status = arguments["status"]
    priority = arguments["priority"]
    assign? = arguments["assign_to_me"] == true

    if is_nil(status) and is_nil(priority) and not assign? do
      error!("Nothing to change: give status, priority or assign_to_me.")
    end

    user = ctx.user
    ticket = find_ticket!(arguments["reference"], user)

    {ticket, changes} =
      {ticket, []}
      |> change(status && status != ticket.status, fn t ->
        {TicketService.transition_status(t, status, actor_id: user.id), "status set to #{status}",
         "Cannot change the status of #{t.reference} to #{status}."}
      end)
      |> change(priority && priority != ticket.priority, fn t ->
        {TicketService.change_priority(t, priority, actor_id: user.id),
         "priority set to #{priority}", "Cannot change the priority of #{t.reference}."}
      end)
      |> change(assign? and to_string(ticket.assigned_to) != to_string(user.id), fn t ->
        {AssignmentService.assign(t, user.id, actor_id: user.id), "assigned to you",
         "Cannot assign #{t.reference} to you."}
      end)

    ticket = Escalated.repo().get(Ticket, ticket.id) || ticket

    %{
      "ticket" => TicketPresenter.summary(ticket, ctx),
      "changes" => changes,
      "message" =>
        if(changes == [],
          do: "#{ticket.reference} already had those values; nothing changed.",
          else: "#{ticket.reference}: #{Enum.join(changes, ", ")}."
        )
    }
  end

  # Each change stops the call at the first refusal, so later ones are not made.
  defp change({ticket, changes}, wanted, fun) do
    if wanted do
      case fun.(ticket) do
        {{:ok, updated}, done, _refused} -> {updated, changes ++ [done]}
        {_error, _done, refused} -> error!(refused)
      end
    else
      {ticket, changes}
    end
  end

  defp add_if(list, true, slug), do: list ++ [slug]
  defp add_if(list, _condition, _slug), do: list

  # Every built-in status but `live` (a chat in progress) and `snoozed`, which
  # needs a wake-up time the snooze action sets.
  defp statuses, do: Ticket.statuses() -- ["live", "snoozed"]
end
