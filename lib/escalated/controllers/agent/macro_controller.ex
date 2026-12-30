defmodule Escalated.Controllers.Agent.MacroController do
  @moduledoc """
  Agent endpoints for listing applicable macros and applying a macro
  to a specific ticket.

  See escalated-developer-context/domain-model/workflows-automations-macros.md.
  """
  use Phoenix.Controller, formats: [:json]
  import Ecto.Query, only: [where: 3]
  import Plug.Conn

  alias Escalated.Schemas.{Macro, Ticket}
  alias Escalated.Services.MacroService

  @doc """
  List macros visible to the current agent: shared + their own.
  """
  def index(conn, _params) do
    repo = Escalated.repo()
    agent_id = current_agent_id(conn) || 0
    macros = MacroService.list_for_agent(repo, agent_id)

    Phoenix.Controller.json(conn, Enum.map(macros, &Macro.to_json/1))
  end

  @doc """
  Apply a macro the agent may see (shared or their own) to a specific ticket.
  With roles & permissions on, every action needs its own permission.
  """
  def apply(conn, %{"ticket_id" => ticket_id, "macro_id" => macro_id}) do
    repo = Escalated.repo()
    agent_id = current_agent_id(conn) || 0
    visible = agent_id |> Macro.for_agent() |> where([m], m.id == ^macro_id)

    with %Macro{} = macro <- Escalated.Tenancy.scoped_repo(repo).one(visible),
         %Ticket{} = ticket <- repo.get(Ticket, ticket_id),
         nil <- missing_permission(macro, conn) do
      updated = MacroService.apply(repo, macro, ticket, agent_id)

      Phoenix.Controller.json(conn, %{
        ok: true,
        ticket: %{
          id: updated.id,
          status: updated.status,
          priority: updated.priority,
          assigned_to: updated.assigned_to
        }
      })
    else
      nil ->
        conn |> put_status(404) |> Phoenix.Controller.json(%{error: "Macro or ticket not found"})

      {:missing, slug} ->
        message = "You do not have the required permission: " <> slug
        conn |> put_status(403) |> Phoenix.Controller.json(%{error: message, message: message})
    end
  end

  defp missing_permission(macro, conn) do
    slug = MacroService.missing_permission(macro, conn.assigns[:current_user])
    slug && {:missing, slug}
  end

  defp current_agent_id(conn) do
    case conn.assigns[:current_user] do
      %{id: id} -> id
      _ -> nil
    end
  end
end
