defmodule Escalated.TicketAssignmentTest do
  @moduledoc """
  Who the agent, admin, bulk and API assign actions accept: agents and admins
  the ticket can be assigned to, and nobody else.
  """
  use Escalated.PageCase

  alias Escalated.Rendering.UserDirectory
  alias Escalated.Schemas.{AgentProfile, Ticket}
  alias Escalated.Services.TicketService
  alias Escalated.Test.Router

  setup do
    {:ok, ticket} = TicketService.create(%{subject: "Printer", description: "Jammed"})

    %{
      ticket: ticket,
      admin: host_user!(%{name: "Ada", is_admin: true, is_agent: true}),
      agent: host_user!(%{name: "Sam", is_agent: true}),
      customer: host_user!(%{name: "Cy"})
    }
  end

  # The same request without Inertia, as a script sends it.
  defp post_json(path, user, body) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> init_test_session(%{})
    |> assign(:current_user, user)
    |> Router.call(Router.init([]))
  end

  defp assignee(ticket), do: Escalated.repo().get!(Ticket, ticket.id).assigned_to

  for area <- ["admin", "agent"] do
    test "the #{area} page assigns to staff and to nobody, not to anyone else", ctx do
      path = "/support/#{unquote(area)}/tickets/#{ctx.ticket.reference}/assign"

      assert visit(:post, path, ctx.admin, %{"agent_id" => ctx.agent.id}).status in [302, 303]
      assert assignee(ctx.ticket) == ctx.agent.id

      for id <- [
            ctx.customer.id,
            999_999,
            "nobody",
            "9223372036854775808",
            "1\0",
            Integer.pow(10, 30),
            %{"a" => 1}
          ] do
        conn = visit(:post, path, ctx.admin, %{"agent_id" => id})
        # A visit from the page goes back to it with the error for the field.
        assert conn.status in [302, 303]
        assert get_session(conn, "inertia_errors")[:agent_id] =~ "cannot be assigned"

        json = post_json(path, ctx.admin, %{"agent_id" => id})
        assert json.status == 422
        assert Jason.decode!(json.resp_body)["errors"]["agent_id"]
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

  test "sending the current assignee again changes nothing, also when they left", ctx do
    repo = Escalated.repo()
    repo.update!(Ecto.Changeset.change(ctx.ticket, assigned_to: ctx.customer.id))
    path = "/support/admin/tickets/#{ctx.ticket.reference}/assign"

    assert visit(:post, path, ctx.admin, %{"agent_id" => ctx.customer.id}).status in [302, 303]
    assert assignee(ctx.ticket) == ctx.customer.id
    # Only the desk lets that pass: a macro may assign somebody else in between.
    refute UserDirectory.assignable?(repo.reload!(ctx.ticket), ctx.customer.id)
  end

  test "blank values are nobody", ctx do
    for id <- [nil, "", %{}], do: refute(UserDirectory.assignable?(ctx.ticket, id))
  end

  defmodule PlainUser do
    @moduledoc "A host without the is_agent and is_admin columns."
    use Ecto.Schema

    schema "users" do
      field :name, :string
      field :email, :string
    end
  end

  defmodule UuidUser do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "users" do
      field :name, :string
    end
  end

  test "a host without staff columns: only active staff profiles are accepted", ctx do
    Application.put_env(:escalated, :user_schema, PlainUser)
    refute UserDirectory.assignable?(ctx.ticket, ctx.customer.id)

    Escalated.repo().insert!(%AgentProfile{user_id: ctx.agent.id, role: "agent", is_active: true})
    assert UserDirectory.assignable?(ctx.ticket, ctx.agent.id)
    assert UserDirectory.assignable?(ctx.ticket, to_string(ctx.agent.id))
  end

  test "the host's own agent check decides", ctx do
    Application.put_env(:escalated, :agent_check, &(&1.name == "Cy"))
    Application.put_env(:escalated, :admin_check, fn _ -> false end)

    on_exit(fn ->
      Enum.each([:agent_check, :admin_check], &Application.delete_env(:escalated, &1))
    end)

    assert UserDirectory.assignable?(ctx.ticket, ctx.customer.id)
    refute UserDirectory.assignable?(ctx.ticket, ctx.agent.id)
  end

  test "a key the host's column is too small for is nobody", ctx do
    Application.put_env(:escalated, :access_user_resolver, fn _ ->
      raise DBConnection.EncodeError, "out of range"
    end)

    on_exit(fn -> Application.delete_env(:escalated, :access_user_resolver) end)
    refute UserDirectory.assignable?(ctx.ticket, 2_147_483_648)
  end

  test "text that is no UUID is nobody on a host with UUID keys", ctx do
    Application.put_env(:escalated, :user_schema, UuidUser)

    for id <- ["nobody", "abcdefghijklmnop", 5],
        do: refute(UserDirectory.assignable?(ctx.ticket, id))
  end
end
