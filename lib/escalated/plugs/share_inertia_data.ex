defmodule Escalated.Plugs.ShareInertiaData do
  @moduledoc """
  Plug that shares common Escalated data with Inertia.js pages.

  Only active when `inertia` is loaded and `ui_enabled` is true.
  Shares the current user, escalated configuration, flash messages, and the
  `ziggy` route table (`Escalated.Routes`) unless the host shares its own.
  """
  import Plug.Conn
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    config = Escalated.configuration()

    if Escalated.Config.ui_enabled?(config) do
      if Code.ensure_loaded?(Inertia.Controller) do
        share_data(conn, config)
      else
        conn
      end
    else
      conn
    end
  end

  @doc false
  def escalated_props(user, config) do
    %{
      route_prefix: config.route_prefix,
      broadcasting: %{
        enabled: Escalated.Config.broadcasting_enabled?(config),
        driver: "phoenix",
        channel_prefix: String.trim_trailing(Escalated.Tenancy.topic("escalated:"), ":")
      },
      tenant_id: if(Escalated.Tenancy.enabled?(), do: Escalated.Tenancy.current_id!(), else: nil),
      show_powered_by: Escalated.Services.GeneralSettings.enabled?(:show_powered_by),
      allow_customer_close: config.allow_customer_close,
      priorities: Escalated.Schemas.Ticket.priorities(),
      statuses: Escalated.Schemas.Ticket.statuses(),
      is_admin: Escalated.Permissions.admin?(user),
      # The user's role slugs while roles & permissions is on; ["*"] for
      # staff while it is off (the gates decide everything).
      permissions: Escalated.Permissions.shared_slugs(user),
      # roles_permissions, two_factor and sso: the install-level access
      # switches (Escalated.AccessFeatures). The layout hides their screens.
      features:
        Map.merge(%{newsletters: newsletters_enabled?()}, Escalated.AccessFeatures.shared()),
      # Active plugins' UI extensions (menuItems from their pages), the shape
      # the shared usePluginExtensions() reads; %{} with no active plugin.
      plugins: Escalated.Plugins.ui_extensions(user),
      # Whether this staff user must set up two-factor before using anything.
      two_factor_required: Escalated.Services.TwoFactorService.must_enrol?(user)
    }
    |> put_mcp_connect_url(user, config)
  end

  # The agent's "Connect an AI assistant" page, linked from the agent rail
  # while an admin has the MCP server on (docs/mcp.md). Absent otherwise.
  defp put_mcp_connect_url(props, user, config) do
    if Escalated.Permissions.agent?(user) and Escalated.Mcp.Settings.enabled?(),
      do: Map.put(props, :mcp_connect_url, config.route_prefix <> "/agent/ai-assistants"),
      else: props
  end

  defp share_data(conn, config) do
    user = conn.assigns[:current_user]

    auth = %{
      user:
        if user do
          %{
            id: user.id,
            email: if(Map.has_key?(user, :email), do: user.email, else: nil),
            name: if(Map.has_key?(user, :name), do: user.name, else: nil)
          }
        else
          nil
        end
    }

    # assign_prop/3, not Plug.Conn.assign/3. The retired adapter read shared
    # data out of conn.assigns; `inertia` reads it from conn.private, so an
    # assign would leave every page missing its shared props with no error.
    conn
    |> assign_inertia_prop(
      :escalated,
      escalated_props(user, config)
      |> Map.merge(panel_props(user))
      # `embed` and `navigation` while the admin is embedded in the host's
      # admin panel (ADR 2026-11-05-embeddable-admin); absent while it is off.
      |> Escalated.Embed.put_props(user, conn)
    )
    |> assign_inertia_prop(:auth, auth)
    # The named routes the shared pages call through route() (Escalated.Routes).
    |> Escalated.Routes.share()
  end

  # The agent panel's data for staff (ADR 2026-11-05-agent-panel-data): their
  # status, the statuses they may set and, while the feed is on, their unread
  # notification count. Never for customers or guests.
  @doc false
  def panel_props(user) do
    if Escalated.Permissions.agent?(user) do
      props = %{
        agent_status: Escalated.AgentPanel.status(user),
        agent_statuses: Escalated.AgentPanel.statuses()
      }

      if Escalated.AgentPanel.notifications_enabled?(),
        do:
          Map.put(props, :notifications, %{unread_count: Escalated.AgentPanel.unread_count(user)}),
        else: props
    else
      %{}
    end
  rescue
    # The agent panel tables may not be migrated yet.
    _ -> %{}
  end

  # apply/3 rather than a direct call because `inertia` is an OPTIONAL
  # dependency: a direct call compiles to a warning for hosts that do not
  # install it, which is why the caller guards on Code.ensure_loaded?/1.
  defp assign_inertia_prop(conn, key, value) do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(Inertia.Controller, :assign_prop, [conn, key, value])
  end

  defp newsletters_enabled? do
    Application.get_env(:escalated, :enable_newsletters, false) in [true, "true", 1, "1"]
  end
end
