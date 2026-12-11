defmodule Escalated.Mcp.Tools.ReplyToCustomer do
  @moduledoc """
  reply_to_customer: a public reply the customer receives, as the agent. Off
  unless the admin turns on `mcp_allow_customer_replies`.
  """
  use Escalated.Mcp.Tool

  alias Escalated.Mcp.{Settings, TicketPresenter}
  alias Escalated.Services.TicketService

  @impl true
  def name, do: "reply_to_customer"

  @impl true
  def title, do: "Reply to the customer"

  @impl true
  def description,
    do:
      "Send a public reply on a ticket, as you. The customer receives it (usually by " <>
        "email), so only send text you have confirmed with the person you are helping."

  @impl true
  def properties do
    %{
      "reference" => %{
        "type" => "string",
        "description" => "The ticket reference, e.g. ESC-1042, or its numeric id."
      },
      "body" => %{
        "type" => "string",
        "description" => "The reply text the customer will receive (plain text)."
      }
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
      "openWorldHint" => true
    }
  end

  @impl true
  def enabled?, do: Settings.allow_customer_replies?()

  @impl true
  def disabled_message,
    do:
      "Replying to customers from an AI assistant is turned off by your Escalated admin. " <>
        "Use add_internal_note to leave the reply as an internal note, and a person can " <>
        "send it from the ticket page."

  @impl true
  def permissions_for(_arguments), do: ["reply.create"]

  @impl true
  def handle(%{"reference" => reference, "body" => body}, ctx) do
    ticket = find_ticket!(reference, ctx.user)

    case TicketService.reply(ticket, %{body: body, author_id: ctx.user.id, is_internal: false},
           source: "mcp"
         ) do
      {:ok, reply} ->
        %{
          "reference" => ticket.reference,
          "reply" => TicketPresenter.message(ticket, reply),
          "message" => "Reply sent on #{ticket.reference}."
        }

      {:error, _} ->
        error!("The reply could not be saved on #{ticket.reference}.")
    end
  end
end
