defmodule Escalated.TicketAssignmentTest do
  @moduledoc """
  Who the agent, admin, bulk and API assign actions accept: agents and admins
  the ticket can be assigned to, and nobody else.
  """
  use Escalated.PageCase

  alias Escalated.Rendering.UserDirectory
  alias Escalated.Schemas.Ticket
  alias Escalated.Services.TicketService

  setup do
    {:ok, ticket} = TicketService.create(%{subject: "Printer", description: "Jammed"})

    %{
      ticket: ticket,
      admin: host_user!(%{name: "Ada", is_admin: true, is_agent: true}),
      agent: host_user!(%{name: "Sam", is_agent: true}),
      customer: host_user!(%{name: "Cy"})
    }
  end

  defp assignee(ticket), do: Escalated.repo().get!(Ticket, ticket.id).assigned_to

  for area <- ["admin", "agent"] do
    test "the #{area} page assigns to staff and to nobody, not to anyone else", ctx do
      path = "/support/#{unquote(area)}/tickets/#{ctx.ticket.reference}/assign"

      assert visit(:post, path, ctx.admin, %{"agent_id" => ctx.agent.id}).status in [302, 303]
      assert assignee(ctx.ticket) == ctx.agent.id

      for id <- [ctx.customer.id, 999_999, "nobody", %{"a" => 1}] do
        conn = visit(:post, path, ctx.admin, %{"agent_id" => id})
        assert conn.status == 422
        assert Jason.decode!(conn.resp_body)["errors"]["agent_id"]
        assert assignee(ctx.ticket) == ctx.agent.id
      end

      assert visit(:post, path, ctx.admin, %{"agent_id" => nil}).status in [302, 303]
      assert assignee(ctx.ticket) == nil
    end

    test "bulk assign on the #{area} page skips someone who is not staff", ctx do
      path = "/support/#{unquote(area)}/tickets/bulk"
      body = %{"ticket_ids" => [ctx.ticket.id], "action" => "assign"}

      visit(:post, path, ctx.admin, Map.put(body, "value", ctx.customer.id))
      assert assignee(ctx.ticket) == nil

      visit(:post, path, ctx.admin, Map.put(body, "value", to_string(ctx.agent.id)))
      assert assignee(ctx.ticket) == ctx.agent.id
    end
  end

  test "the current assignee is accepted, also when they are no longer staff", ctx do
    ticket = %{ctx.ticket | assigned_to: ctx.customer.id}
    assert UserDirectory.assignable?(ticket, ctx.customer.id)
    refute UserDirectory.assignable?(ctx.ticket, ctx.customer.id)
    refute UserDirectory.assignable?(ctx.ticket, nil)
    refute UserDirectory.assignable?(ctx.ticket, "")
  end
end
