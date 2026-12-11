defmodule Escalated.Mcp.Tools.AddInternalNote do
  @moduledoc "add_internal_note: an internal note as the agent, through TicketService.reply/3."
  use Escalated.Mcp.Tool

  alias Escalated.Mcp.TicketPresenter
  alias Escalated.Services.TicketService

  @impl true
  def name, do: "add_internal_note"

  @impl true
  def title, do: "Add an internal note"

  @impl true
  def description,
    do:
      "Add an internal note to a ticket, as you. Internal notes are seen by agents only, " <>
        "never by the customer. Use this for summaries, findings and draft replies for a " <>
        "person to review."

  @impl true
  def properties do
    %{
      "reference" => %{
        "type" => "string",
        "description" => "The ticket reference, e.g. ESC-1042, or its numeric id."
      },
      "body" => %{"type" => "string", "description" => "The note text (plain text)."}
    }
  end

  @impl true
  def required, do: ["reference", "body"]

  @impl true
  def rules do
    [
      {"reference", :string, required: true, max: 255},
      {"body", :string, required: true, max: 65_535}
    ]
  end

  @impl true
  def annotations do
    %{
      "readOnlyHint" => false,
      "destructiveHint" => false,
      "idempotentHint" => false,
      "openWorldHint" => false
    }
  end

  @impl true
  def permissions_for(_arguments), do: ["reply.create_internal"]

  @impl true
  def handle(%{"reference" => reference, "body" => body}, ctx) do
    ticket = find_ticket!(reference, ctx.user)

    case TicketService.reply(ticket, %{body: body, author_id: ctx.user.id, is_internal: true},
           source: "mcp"
         ) do
      {:ok, note} ->
        %{
          "reference" => ticket.reference,
          "note" => TicketPresenter.message(ticket, note),
          "message" => "Internal note added to #{ticket.reference}."
        }

      {:error, _} ->
        error!("The note could not be saved on #{ticket.reference}.")
    end
  end
end
