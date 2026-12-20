defmodule Escalated.Controllers.Api.TicketController do
  @moduledoc """
  JSON API controller for tickets. Used by external integrations and the desktop app.
  """
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn

  alias Escalated.Permissions
  alias Escalated.Rendering.UserDirectory
  alias Escalated.Schemas.{ApiToken, Attachment}
  alias Escalated.Serializers.StaffTicket

  alias Escalated.Services.{
    AssignmentService,
    CannedResponseService,
    CustomFieldService,
    MacroService,
    TicketActionRegistry,
    TicketService
  }

  def index(conn, params) do
    filters =
      for key <- [
            :status,
            :priority,
            :department_id,
            :assigned_to,
            :search,
            :sort_by,
            :sort_dir,
            :ticket_type,
            :account_type,
            :account_id
          ],
          Map.has_key?(params, to_string(key)),
          into: %{},
          do: {key, params[to_string(key)]}

    with {:ok, page} <- positive(params, "page", "1", 2_147_483_647),
         {:ok, size} <- positive(params, "per_page", "15", 100),
         {:ok, since} <- since(params["updated_since"]) do
      filters =
        filters
        |> Map.put_new(:sort_by, "created_at")
        |> Map.merge(%{
          page: page,
          per_page: size,
          updated_since: since,
          open: params["open"] == "1",
          unassigned: params["unassigned"] == "1",
          sla_breached: params["sla_breached"] == "1"
        })

      total = TicketService.count(filters)
      data = filters |> TicketService.list() |> StaffTicket.listing()

      json(conn, %{
        data: data,
        meta: %{
          current_page: page,
          per_page: size,
          total: total,
          last_page: max(1, div(total + size - 1, size))
        }
      })
    else
      {:error, field} -> invalid(conn, field)
    end
  end

  defp positive(params, field, default, maximum) do
    with value when is_binary(value) <- Map.get(params, field, default),
         {i, ""} when i > 0 and i <= maximum <- Integer.parse(value) do
      {:ok, i}
    else
      _ -> {:error, field}
    end
  end

  defp since(nil), do: {:ok, nil}

  defp since(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> {:ok, date}
      _ -> {:error, "updated_since"}
    end
  end

  defp since(_), do: {:error, "updated_since"}

  def agents(conn, _), do: json(conn, %{data: UserDirectory.agents()})

  def canned(conn, _) do
    rows = CannedResponseService.list_for_agent(Escalated.repo(), actor(conn))
    json(conn, %{data: Enum.map(rows, &Map.take(&1, [:id, :title, :body]))})
  end

  def macros(conn, _) do
    rows = MacroService.list_for_agent(Escalated.repo(), actor(conn))

    data =
      Enum.with_index(rows, fn m, i ->
        %{id: m.id, name: m.name, actions: Enum.map(m.actions, &staff_action/1), order: i}
      end)

    json(conn, %{data: data})
  end

  @action_names %{
    "set_priority" => "priority",
    "change_priority" => "priority",
    "set_status" => "status",
    "change_status" => "status",
    "add_note" => "note",
    "add_reply" => "reply",
    "insert_canned_reply" => "reply",
    "add_tag" => "tags"
  }

  defp staff_action(%{"type" => type} = action) do
    Map.put(action, "type", Map.get(@action_names, type, type))
  end

  defp actor(conn), do: Escalated.TicketAccess.user_id(conn.assigns.current_user)

  def delete(conn, %{"reference" => reference}) do
    with %ApiToken{} = token <- conn.assigns[:escalated_api_token],
         true <- ApiToken.has_ability?(token, "admin"),
         true <- Permissions.admin?(conn.assigns.current_user) do
      case TicketService.find(reference) do
        nil ->
          missing(conn)

        ticket ->
          Escalated.repo().delete!(ticket)
          json(conn, %{message: "Ticket deleted."})
      end
    else
      _ -> forbidden(conn)
    end
  end

  def apply_macro(conn, %{"reference" => reference, "macro_id" => id})
      when is_integer(id) or is_binary(id) do
    macros = MacroService.list_for_agent(Escalated.repo(), actor(conn))

    with ticket when not is_nil(ticket) <- TicketService.find(reference),
         true <- (is_integer(id) or String.match?(id, ~r/\A\d+\z/)) || :invalid,
         # Unknown, or neither shared nor the caller's: the same 404 either way.
         %{} = macro <- Enum.find(macros, &(to_string(&1.id) == to_string(id))) || :not_found,
         true <- allowed?(ticket, macro, conn.assigns.current_user) do
      MacroService.apply(Escalated.repo(), macro, ticket, actor(conn))
      json(conn, %{message: ~s(Macro "#{macro.name}" applied.)})
    else
      nil -> missing(conn)
      :invalid -> invalid(conn, "macro_id")
      :not_found -> conn |> put_status(404) |> json(%{message: "Macro not found."})
      false -> forbidden(conn)
    end
  end

  def apply_macro(conn, _), do: invalid(conn, "macro_id")

  defp allowed?(ticket, macro, user) do
    grants = Permissions.staff_grants(user)

    Enum.all?(macro.actions, fn action ->
      slug = permission(action)
      valid_action?(ticket, action) and (is_nil(grants) or slug in grants)
    end)
  end

  defp valid_action?(ticket, %{"type" => "assign", "value" => value}),
    do: assignable?(ticket, value)

  defp valid_action?(_, %{"type" => type, "value" => "live"})
       when type in ["change_status", "set_status"],
       do: false

  defp valid_action?(_, _), do: true

  defp permission(%{"type" => "assign"}), do: "ticket.assign"
  defp permission(%{"type" => "add_note"}), do: "reply.create_internal"

  defp permission(%{"type" => type}) when type in ["add_reply", "insert_canned_reply"],
    do: "reply.create"

  defp permission(%{"type" => type, "value" => value})
       when type in ["set_status", "change_status"] do
    if value in Escalated.RoutePermissions.closing_statuses(),
      do: "ticket.close",
      else: "ticket.edit"
  end

  defp permission(_), do: "ticket.edit"

  def show(conn, %{"reference" => reference}) do
    repo = Escalated.repo()

    case TicketService.find(reference) do
      nil ->
        missing(conn)

      ticket ->
        ticket = repo.preload(ticket, :attachments)

        data =
          ticket_json(ticket, conn)
          |> Map.put(:custom_fields, CustomFieldService.ticket_values(ticket))

        json(conn, %{data: data})
    end
  end

  def custom_action(conn, %{"reference" => reference, "action" => action_key} = params) do
    user = conn.assigns[:current_user]

    with ticket when not is_nil(ticket) <- TicketService.find(reference),
         action when not is_nil(action) <- TicketActionRegistry.find(action_key),
         true <- TicketActionRegistry.visible?(action, ticket, user) || :not_visible,
         true <- TicketActionRegistry.enabled?(action, ticket, user) || :disabled do
      TicketService.reply(ticket, %{
        body: ~s(Custom action "#{action_key}" was triggered.),
        author_id: user && user.id,
        is_internal: true
      })

      Escalated.Broadcasting.custom_action_triggered(
        ticket,
        action_key,
        user && user.id,
        Map.get(params, "payload", %{}),
        TicketActionRegistry.metadata(action, ticket, user)
      )

      json(conn, %{message: "Custom action dispatched.", action: action_key})
    else
      :disabled -> conn |> put_status(403) |> json(%{error: "Custom action is not enabled"})
      _ -> conn |> put_status(404) |> json(%{error: "Custom action not found"})
    end
  end

  def create(conn, %{"ticket" => params}) do
    # Custom field values are checked before anything is written.
    with {:ok, changes} <- CustomFieldService.validate(CustomFieldService.param(params), :create),
         {:ok, ticket} <- TicketService.create(params, custom_fields: changes) do
      data =
        ticket
        |> ticket_json(conn)
        |> Map.put(:custom_fields, CustomFieldService.ticket_values(ticket))

      conn |> put_status(201) |> json(%{data: data})
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        conn
        |> put_status(422)
        |> json(%{message: "Invalid input.", errors: format_errors(changeset)})

      {:error, errors} ->
        conn |> put_status(422) |> json(%{message: "Invalid input.", errors: errors})
    end
  end

  def create(conn, params) do
    attrs =
      Map.take(
        params,
        ~w(subject description priority ticket_type department_id metadata custom_fields)
      )

    attrs =
      case params["requester"] do
        %{"email" => email} = guest when is_binary(email) ->
          Map.merge(attrs, %{"guest_email" => email, "guest_name" => guest["name"]})

        %{"id" => id} ->
          Map.put(attrs, "requester_id", id)

        _ ->
          Map.put(attrs, "requester_id", actor(conn))
      end

    create(conn, %{"ticket" => attrs})
  end

  def reply(conn, %{"reference" => reference, "body" => body} = params) do
    case TicketService.find(reference) do
      nil ->
        missing(conn)

      ticket ->
        attrs = %{
          body: body,
          author_id: Escalated.TicketAccess.user_id(conn.assigns[:current_user]),
          is_internal: Escalated.RoutePermissions.internal?(params)
        }

        case TicketService.reply(ticket, attrs) do
          {:ok, reply} ->
            conn |> put_status(201) |> json(%{data: StaffTicket.reply(reply)})

          {:error, changeset} ->
            conn
            |> put_status(422)
            |> json(%{message: "Invalid input.", errors: format_errors(changeset)})
        end
    end
  end

  def reply(conn, _), do: invalid(conn, "body")

  def status(conn, %{"reference" => reference, "status" => status}) when is_binary(status) do
    case TicketService.find(reference) do
      nil ->
        missing(conn)

      %{status: ^status} = ticket ->
        status_response(conn, ticket)

      _ when status == "live" ->
        invalid(conn, "status")

      ticket ->
        case TicketService.transition_status(ticket, status, actor_id: actor(conn)) do
          {:ok, updated} -> status_response(conn, updated)
          {:error, cs} -> errors(conn, cs)
        end
    end
  end

  def status(conn, _), do: invalid(conn, "status")

  defp status_response(conn, ticket),
    do:
      json(conn, %{
        message: "Status updated.",
        status: ticket.status,
        data: ticket_json(ticket, conn)
      })

  def priority(conn, %{"reference" => reference, "priority" => value}) when is_binary(value) do
    case TicketService.find(reference) do
      nil ->
        missing(conn)

      ticket ->
        case TicketService.change_priority(ticket, value, actor_id: actor(conn)) do
          {:ok, updated} ->
            json(conn, %{
              message: "Priority updated.",
              priority: updated.priority,
              data: ticket_json(updated, conn)
            })

          {:error, cs} ->
            errors(conn, cs)
        end
    end
  end

  def priority(conn, _), do: invalid(conn, "priority")

  def assign(conn, %{"reference" => reference, "agent_id" => id}) do
    with ticket when not is_nil(ticket) <- TicketService.find(reference),
         true <- assignable?(ticket, id),
         {:ok, updated} <- AssignmentService.assign(ticket, id, actor_id: actor(conn)) do
      json(conn, %{message: "Ticket assigned.", data: ticket_json(updated, conn)})
    else
      nil -> missing(conn)
      false -> invalid(conn, "agent_id")
      {:error, cs} -> errors(conn, cs)
    end
  end

  def assign(conn, _), do: invalid(conn, "agent_id")

  defp assignable?(_, nil), do: true

  defp assignable?(ticket, id) when is_integer(id) or is_binary(id) do
    Enum.any?(UserDirectory.assignable_agents(ticket), &(to_string(&1.id) == to_string(id)))
  end

  defp assignable?(_, _), do: false

  defp forbidden(conn), do: conn |> put_status(403) |> json(%{message: "Permission denied."})

  defp missing(conn),
    do: conn |> put_status(404) |> json(%{message: "Ticket not found", error: "Ticket not found"})

  defp invalid(conn, field),
    do:
      conn
      |> put_status(422)
      |> json(%{message: "Invalid input.", errors: %{field => ["Invalid value."]}})

  defp errors(conn, cs),
    do: conn |> put_status(422) |> json(%{message: "Invalid input.", errors: format_errors(cs)})

  defp ticket_json(t, conn) do
    t
    |> StaffTicket.detail(actor(conn))
    |> Map.put(:attachments, serialize_attachments(t))
    |> Map.put(:custom_actions, serialize_custom_actions(t, conn.assigns.current_user))
  end

  defp serialize_custom_actions(ticket, user) do
    prefix = Escalated.config(:api_prefix, "/support/api/v1")

    TicketActionRegistry.for_ticket(ticket, user)
    |> Enum.map(fn action ->
      Map.merge(action, %{
        url: "#{prefix}/tickets/#{ticket.reference}/actions/#{action.key}",
        method: "post"
      })
    end)
  end

  defp serialize_attachments(%{attachments: attachments}) when is_list(attachments) do
    Enum.map(attachments, &attachment_json/1)
  end

  defp serialize_attachments(_), do: []

  defp attachment_json(a) do
    %{
      id: a.id,
      original_filename: a.original_filename,
      mime_type: a.mime_type,
      size: a.size,
      url: Attachment.url(a),
      created_at: a.inserted_at && DateTime.to_iso8601(a.inserted_at)
    }
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
