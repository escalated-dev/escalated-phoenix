defmodule Escalated.Controllers.Admin.McpSettingsController do
  @moduledoc """
  Admin > Settings > MCP server (docs/mcp.md): whether agents may connect AI
  assistants, and what those may do. Stored in the settings store.
  """
  use Phoenix.Controller, formats: [:html, :json]

  alias Escalated.Controllers.{FormResponse, TicketDesk}
  alias Escalated.Mcp.Settings
  alias Escalated.Rendering.UIRenderer

  def index(conn, _params) do
    UIRenderer.render_page(conn, "Escalated/Admin/Settings/Mcp", %{
      settings: Settings.all(),
      mcp_url: Settings.endpoint_url(conn),
      connect_url: TicketDesk.prefix() <> "/agent/ai-assistants",
      update_url: settings_path()
    })
  end

  def update(conn, params) do
    {values, errors} =
      Enum.reduce(Settings.keys(), {%{}, %{}}, fn key, {values, errors} ->
        case Settings.boolean(params[key], :invalid) do
          :invalid -> {values, Map.put(errors, key, ["The #{key} field must be true or false."])}
          value -> {Map.put(values, key, value), errors}
        end
      end)

    if errors == %{} do
      Settings.save(values)

      conn
      |> put_flash(:info, "MCP settings updated.")
      |> redirect(to: settings_path())
    else
      FormResponse.invalid(conn, errors, settings_path())
    end
  end

  defp settings_path, do: Escalated.Embed.admin_path("/settings/mcp")
end
