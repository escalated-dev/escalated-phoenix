defmodule Escalated.Router do
  @moduledoc """
  Provides router macros for mounting Escalated routes in a Phoenix application.

  ## Usage

      defmodule MyAppWeb.Router do
        use MyAppWeb, :router
        use Escalated.Router

        scope "/" do
          pipe_through [:browser, :require_authenticated_user]
          escalated_routes("/support")
        end
      end

  To embed the widget on other sites, mount the widget routes in a public
  pipeline of their own with `escalated_widget_routes/1`, running
  `Escalated.Plugs.WidgetCors` before `:protect_from_forgery`, and pass
  `widget: false` to `escalated_routes/2` (see
  `docs/embedding-the-widget.md`).
  """

  defmacro __using__(_opts) do
    quote do
      import Escalated.Router,
        only: [
          escalated_routes: 1,
          escalated_routes: 2,
          escalated_widget_routes: 1,
          escalated_sso_routes: 1,
          escalated_mcp_routes: 1
        ]
    end
  end

  @doc """
  Mounts only the widget routes (`{prefix}/widget/*`, including `embed.js`).

  Use it, with `escalated_routes(prefix, widget: false)`, to give the widget a
  pipeline of its own: one without the host's sign-in requirement, in which
  `Escalated.Plugs.WidgetCors` runs before `:protect_from_forgery` so sites
  listed in `widget_allowed_origins` can post without a CSRF token. See the
  README's router setup.

  Mounts nothing while `config :escalated, routes: [widget: false]` (see
  `escalated_routes/2`).
  """
  defmacro escalated_widget_routes(prefix) do
    quote do
      if Escalated.Router.__route_switches__(Application.compile_env(:escalated, :routes, [])).widget do
        unquote(widget_scope(prefix))
      end
    end
  end

  @doc """
  Mounts only the single sign-on routes (`{prefix}/sso/*`).

  People who use them are not signed in yet, and the identity provider posts
  to the SAML and JWT callbacks from its own site, so they need a pipeline
  without your sign-in requirement and without `:protect_from_forgery`
  (the OAuth `state`, the signed single-use JWT and the signed assertion are
  what authenticate those requests). Pass `sso: false` to
  `escalated_routes/2` when you mount them this way. See
  `docs/access-control.md`.
  """
  defmacro escalated_sso_routes(prefix) do
    quote do
      scope unquote(prefix), as: :escalated do
        pipe_through [Escalated.Plugs.ResolveTenant, Escalated.Plugs.TicketVisibility]
        unquote(sso_scope())
      end
    end
  end

  @doc """
  Mounts only the MCP endpoint (`{prefix}/api/v1/mcp`, docs/mcp.md).

  MCP clients (Claude Code, Claude Desktop, Cursor, VS Code, ...) send a bearer
  token and JSON, with no session, CSRF token or `Accept: text/html`, so the
  endpoint belongs in an API pipeline of its own: no sign-in requirement, no
  `:protect_from_forgery`, and ideally no `Plug.Parsers` (the endpoint reads
  the body itself, so a body that is not JSON gets a JSON-RPC parse error).
  Pass `mcp: false` to `escalated_routes/2` when you mount it this way.

  Every request answers 404 until an admin turns the MCP server on.
  """
  defmacro escalated_mcp_routes(prefix) do
    quote do
      scope unquote(prefix), as: :escalated do
        pipe_through [Escalated.Plugs.ResolveTenant, Escalated.Plugs.TicketVisibility]
        unquote(mcp_scope())
      end
    end
  end

  # The scope `build` returns, or nil when `opts` turns `key` off (`key: false`).
  defp unless_off(opts, key, build),
    do: if(Keyword.get(opts, key, true) == false, do: nil, else: build.())

  # The MCP server (docs/mcp.md): 404 until an admin turns it on, then an
  # Escalated API token with the agent ability. It does not need the staff
  # API (`api_enabled`). Each tool checks its own permissions.
  defp mcp_scope do
    quote do
      scope "/api/v1", Escalated.Controllers.Api, as: :api do
        pipe_through [
          Escalated.Plugs.McpGuard,
          Escalated.Plugs.McpAuthenticate,
          Escalated.Plugs.EnsureAgent,
          Escalated.Plugs.McpRateLimit,
          Escalated.Plugs.EnforceRoutePermissions
        ]

        post "/mcp", McpController, :handle
        get "/mcp", McpController, :handle
        delete "/mcp", McpController, :handle
      end
    end
  end

  # Single sign-on (ADR 2026-10-29-configurable-access-features): 404 while
  # it is switched off, and for any provider but the chosen one.
  defp sso_scope do
    quote do
      scope "/sso", Escalated.Controllers, as: :sso do
        pipe_through Escalated.Plugs.EnsureFeatureEnabled.Sso

        get "/login", SsoController, :login
        get "/saml/metadata", SsoController, :saml_metadata
        post "/saml/acs", SsoController, :saml_acs
        get "/oauth/callback", SsoController, :oauth_callback
        get "/jwt/callback", SsoController, :jwt_callback
        post "/jwt/callback", SsoController, :jwt_callback
      end
    end
  end

  # Widget routes (public, rate-limited). Everything but /config and embed.js
  # is refused while the widget is disabled. WidgetCors runs first so CORS
  # headers reach every answer, rate-limit and tenant refusals included, and
  # so an embedded visitor is a guest before the tenant membership check.
  defp widget_scope(prefix) do
    quote do
      scope unquote(prefix), as: :escalated do
        scope "/widget", Escalated.Controllers, as: :widget do
          # The bundle is public and cacheable; it needs no tenant or session.
          get "/embed.js", WidgetScriptController, :show

          scope "/" do
            pipe_through [
              Escalated.Plugs.WidgetCors,
              Escalated.Plugs.ResolveTenant,
              Escalated.Plugs.TicketVisibility
            ]

            # CORS preflights are answered by WidgetCors before this action.
            options "/*path", WidgetController, :preflight

            scope "/" do
              pipe_through [Escalated.Plugs.WidgetRateLimit, Escalated.Plugs.GuestPrivacy]

              get "/config", WidgetController, :config
            end

            scope "/" do
              pipe_through [
                Escalated.Plugs.WidgetRateLimit,
                Escalated.Plugs.GuestPrivacy,
                Escalated.Plugs.EnsureWidgetEnabled
              ]

              post "/verification", GuestAccessController, :challenge
              post "/lookup", GuestAccessController, :lookup

              get "/tickets/:reference", WidgetController, :show_ticket

              # Knowledge-base search for the widget's help tab; it follows
              # the knowledge base's enabled and public settings.
              get "/articles", WidgetController, :search_articles
              get "/articles/:slug", WidgetController, :show_article

              # Writes get a per-IP limit of their own on top of the widget
              # budget (Escalated.Plugs.GuestSubmissionRateLimit). The reply
              # limit runs before the token is resolved, so wrong-token
              # guesses count.
              scope "/" do
                pipe_through Escalated.Plugs.GuestTicketRateLimit
                post "/tickets", WidgetController, :create_ticket
              end

              scope "/" do
                pipe_through Escalated.Plugs.GuestReplyRateLimit
                post "/tickets/:reference/reply", WidgetController, :reply
              end

              # Live chat widget routes (scope-relative; see the agent chat
              # routes).
              get "/chat/availability", WidgetChatController, :availability
              post "/chat/start", WidgetChatController, :start
              post "/chat/:token/end", WidgetChatController, :end_session
              post "/chat/:token/rate", WidgetChatController, :rate
              post "/chat/sessions/:reference/end", WidgetChatController, :end_session
            end

            # An open chat polls every three seconds and sends messages and
            # typing pings besides, so these routes have their own
            # per-capability budget.
            scope "/" do
              pipe_through [
                Escalated.Plugs.WidgetChatRateLimit,
                Escalated.Plugs.GuestPrivacy,
                Escalated.Plugs.EnsureWidgetEnabled
              ]

              get "/chat/:token/messages", WidgetChatController, :messages
              post "/chat/:token/messages", WidgetChatController, :send_message
              post "/chat/:token/typing", WidgetChatController, :typing
              post "/chat/sessions/:reference/messages", WidgetChatController, :send_message
            end
          end
        end
      end
    end
  end

  @doc """
  Mounts all Escalated routes under the given prefix.

  ## Options

    * `:ui` - whether to mount UI routes (default: value of `config :escalated, :ui_enabled`)
    * `:api` - whether to mount API routes (default: value of `config :escalated, :api_enabled`)
    * `:widget` - `false` leaves out the widget routes, for hosts that mount
      them with `escalated_widget_routes/1` (default: `true`)
    * `:sso` - `false` leaves out the single sign-on routes, for hosts that
      mount them with `escalated_sso_routes/1` (default: `true`)
    * `:mcp` - `false` leaves out the MCP endpoint, for hosts that mount it
      with `escalated_mcp_routes/1` (default: `true`)
    * `:guest` - `false` leaves out the guest portal and guest API routes
      (default: `true`)

  ## Route switches

  Read when the host's router compiles (`config/config.exs`, not
  `runtime.exs`; changing one needs a recompile):

      config :escalated,
        routes: [
          # false: no `{prefix}/widget/*` route is mounted, here or by
          # `escalated_widget_routes/1`. Falls back to ESCALATED_WIDGET_ENABLED.
          widget: true,
          # false: no `{prefix}/guest/*`, `api/v1/guest/*` or
          # `api/v1/mobile/guest/*` route is mounted. Falls back to
          # ESCALATED_GUEST_ROUTES.
          guest: true,
          # Plugs or pipeline names run after the customer plugs on the
          # customer ticket routes, the customer knowledge base and customer
          # CSAT. `[Escalated.Plugs.EnsureAgent]` makes the portal staff-only.
          customer_middleware: []
        ]

  The runtime switches (`widget_settings.enabled`, the knowledge base
  settings) keep working inside routes that are mounted.
  """
  defmacro escalated_routes(prefix, opts \\ []) do
    # `widget: false` leaves the widget routes to `escalated_widget_routes/1`,
    # mounted by the host in a pipeline of their own.
    widget = unless_off(opts, :widget, fn -> widget_scope(prefix) end)
    sso = unless_off(opts, :sso, &sso_scope/0)
    mcp = unless_off(opts, :mcp, &mcp_scope/0)
    guest? = Keyword.get(opts, :guest, true) != false

    quote do
      # `config :escalated, routes: [...]`, read when the host's router
      # compiles (Escalated.Router.__route_switches__/1).
      escalated_switches =
        Escalated.Router.__route_switches__(Application.compile_env(:escalated, :routes, []))

      escalated_guest = unquote(guest?) and escalated_switches.guest

      if escalated_switches.widget do
        unquote(widget)
      end

      # The route keys of `config :escalated, :ui, embed: [...]`, read when
      # the host's router compiles (Escalated.Embed).
      escalated_embed =
        Escalated.Router.__embed__(
          Application.compile_env(:escalated, [:ui, :embed, :enabled], false),
          Application.compile_env(:escalated, [:ui, :embed, :prefix], "admin/support"),
          Application.compile_env(:escalated, [:ui, :embed, :middleware], nil),
          Application.compile_env(:escalated, [:ui, :embed, :replace_admin_gate], false)
        )

      scope unquote(prefix), as: :escalated do
        # Inertia visits that end in an error get the shared Escalated/Error
        # page (Escalated.Plugs.InertiaErrorPage). First, so it sees the
        # refusals of every plug after it.
        pipe_through [
          Escalated.Plugs.InertiaErrorPage,
          Escalated.Plugs.ResolveTenant,
          Escalated.Plugs.TicketVisibility
        ]

        # Attachment downloads authenticate and authorize the owning ticket/reply.
        get "/attachments/:id/download", Escalated.Controllers.AttachmentController, :download

        # CSAT rating submission by the customer, by reference (guests rate
        # by token below).
        scope "/" do
          pipe_through escalated_switches.customer_middleware

          post "/tickets/:reference/rate",
               Escalated.Controllers.SatisfactionRatingController,
               :store
        end

        if escalated_guest do
          unquote(guest_ui_routes())
        end

        # Customer routes. Signed-in customers are recorded as on the site for
        # the agent pages' presence (ADR 2026-11-05-agent-panel-data). The
        # host's `routes: [customer_middleware: ...]` runs after that, so a
        # staff-only install can refuse everyone else.
        scope "/", Escalated.Controllers.Customer do
          pipe_through Escalated.Plugs.RecordCustomerPresence
          pipe_through escalated_switches.customer_middleware

          get "/tickets", TicketController, :index
          get "/tickets/new", TicketController, :new
          post "/tickets", TicketController, :create
          get "/tickets/:reference", TicketController, :show
          post "/tickets/:reference/reply", TicketController, :reply
          post "/tickets/:reference/close", TicketController, :close
          post "/tickets/:reference/reopen", TicketController, :reopen
        end

        # Customer-facing knowledge base (read + feedback), gated by the
        # knowledge_base_enabled config via EnsureKbEnabled.
        scope "/kb", Escalated.Controllers.Customer, as: :kb do
          pipe_through Escalated.Plugs.EnsureKbEnabled
          pipe_through escalated_switches.customer_middleware

          get "/", KnowledgeBaseController, :index
          get "/:slug", KnowledgeBaseController, :show
          post "/:slug/feedback", KnowledgeBaseController, :feedback
        end

        # Two-factor authentication (ADR 2026-10-29-configurable-access-features),
        # 404 while it is switched off. Enrolment is about the signed-in user's
        # own account, so every staff user reaches it, not only admins; it keeps
        # escalated-laravel's /admin/settings/two-factor URLs.
        scope "/admin/settings/two-factor", Escalated.Controllers.Admin, as: :admin_two_factor do
          pipe_through [
            Escalated.Plugs.EnsureFeatureEnabled.TwoFactor,
            Escalated.Plugs.EnsureAgent,
            Escalated.Plugs.RequireTwoFactor.Enrolment
          ]

          get "/", TwoFactorController, :index
          post "/setup", TwoFactorController, :setup
          post "/confirm", TwoFactorController, :confirm

          scope "/" do
            pipe_through Escalated.Plugs.TwoFactorRateLimit
            # No request log: Phoenix logs the parameters, here a code.
            post "/disable", TwoFactorController, :disable, log: false
          end
        end

        # The challenge after the host's password login
        # (escalated.two-factor.challenge / escalated.two-factor.verify).
        scope "/two-factor", Escalated.Controllers, as: :two_factor do
          pipe_through Escalated.Plugs.EnsureFeatureEnabled.TwoFactor

          get "/challenge", TwoFactorChallengeController, :show

          scope "/" do
            pipe_through Escalated.Plugs.TwoFactorRateLimit
            post "/challenge", TwoFactorChallengeController, :verify, log: false
          end
        end

        unquote(sso)

        unquote(mcp)

        # Agent routes
        scope "/agent", Escalated.Controllers.Agent, as: :agent do
          # Roles & permissions, when switched on, adds each route's
          # permission (Escalated.RoutePermissions) on top of the agent gate.
          # Two-factor, when switched on, challenges first.
          pipe_through [
            Escalated.Plugs.EnsureAgent,
            Escalated.Plugs.RequireTwoFactor,
            Escalated.Plugs.EnforceRoutePermissions
          ]

          get "/dashboard", DashboardController, :index
          get "/tickets", TicketController, :index

          # The agent panel's data (ADR 2026-11-05-agent-panel-data).
          put "/status", PanelController, :status
          post "/status", PanelController, :status
          get "/kb/search", PanelController, :kb_search
          get "/notifications", PanelController, :notifications
          post "/notifications/read-all", PanelController, :read_all
          post "/notifications/:id/read", PanelController, :read

          # The shared BulkActionBar (escalated.agent.tickets.bulk). Declared
          # ahead of the :reference routes; `alias: false` because the
          # controller is shared with the admin scope.
          post "/tickets/bulk", Escalated.Controllers.BulkActionController, :bulk, alias: false
          # AI assist (docs/ai-assist.md): 404 while it is off.
          post "/ai/rewrite", AiAssistController, :rewrite
          post "/tickets/:reference/ai/suggest-reply", AiAssistController, :suggest_reply
          post "/tickets/:reference/ai/summarize", AiAssistController, :summarize

          get "/tickets/:reference", TicketController, :show
          # escalated.agent.tickets.update: subject, description, custom_fields.
          put "/tickets/:reference", TicketController, :update
          patch "/tickets/:reference", TicketController, :update
          post "/tickets/:reference/reply", TicketController, :reply
          post "/tickets/:reference/note", TicketController, :note
          patch "/tickets/:reference/status", TicketController, :status
          patch "/tickets/:reference/priority", TicketController, :priority
          post "/tickets/:reference/assign", TicketController, :assign
          post "/tickets/:reference/actions/:action", TicketController, :custom_action
          # The shared ticket page posts these (escalated.agent.tickets.*). Status
          # and priority are POST there; the PATCH routes stay for API clients.
          post "/tickets/:reference/status", TicketController, :status
          post "/tickets/:reference/priority", TicketController, :priority
          post "/tickets/:reference/follow", TicketController, :follow
          post "/tickets/:reference/macro", TicketController, :macro
          post "/tickets/:reference/presence", TicketController, :presence
          post "/tickets/:reference/read", TicketController, :read
          post "/tickets/:reference/unread", TicketController, :unread
          post "/tickets/:reference/replies/:reply_id/pin", TicketController, :pin

          resources "/saved-views", SavedViewController, except: [:new, :edit]
          post "/tickets/:reference/snooze", TicketController, :snooze
          post "/tickets/:reference/unsnooze", TicketController, :unsnooze
          post "/tickets/:reference/split", TicketController, :split

          # Macro routes (agent-applied one-click action bundles).
          get "/macros", MacroController, :index
          post "/tickets/:ticket_id/macros/:macro_id/apply", MacroController, :apply

          # Canned responses visible to this agent (shared + their own).
          get "/canned-responses", CannedResponseController, :index

          # Live chat agent routes. Scope-relative like every other route here:
          # the scope already aliases Escalated.Controllers.Agent, so a fully
          # qualified name gets that prefix a second time and names nothing.
          get "/chat/sessions", ChatController, :sessions
          post "/chat/sessions/:id/accept", ChatController, :accept
          post "/chat/sessions/:id/message", ChatController, :send_message
          post "/chat/sessions/:id/end", ChatController, :end_session
          # escalated-laravel `escalated.admin.chat.end`: keyed by the ChatSession
          # id the ticket page carries as `chat_session_id` (the route above is
          # keyed by the chat ticket's id and stays for existing callers).
          post "/chat/:session/end", ChatController, :end_chat
          post "/chat/sessions/:id/transfer", ChatController, :transfer
          # escalated-laravel `escalated.admin.chat.transfer`: keyed by the
          # ChatSession id the ticket page carries as `chat_session_id` (the
          # route above is keyed by the chat ticket's id and stays as it is).
          post "/chat/:session/transfer", ChatController, :transfer_by_session

          # Connect an AI assistant (docs/mcp.md): the agent's own MCP tokens.
          # Every action answers 404 until an admin turns MCP on.
          get "/ai-assistants", McpConnectionController, :index
          post "/ai-assistants/tokens", McpConnectionController, :create
          delete "/ai-assistants/tokens/:id", McpConnectionController, :delete
        end

        # Admin routes, at {prefix}/admin. While the admin is embedded in the
        # host's admin panel (config :escalated, :ui, embed: [enabled: true];
        # ADR 2026-11-05-embeddable-admin) they are mounted under the host's
        # prefix instead (below), and only the newsletter admin stays here.
        scope "/admin", Escalated.Controllers.Admin, as: :admin do
          # Roles & permissions, when switched on, adds each route's
          # permission (Escalated.RoutePermissions) on top of the admin gate.
          # Two-factor, when switched on, challenges first.
          pipe_through [
            Escalated.Plugs.EnsureAdmin,
            Escalated.Plugs.RequireTwoFactor,
            Escalated.Plugs.EnforceRoutePermissions
          ]

          unless escalated_embed.enabled do
            unquote(admin_routes())
          end

          unquote(newsletter_admin_routes())
        end

        if Application.compile_env(:escalated, :enable_newsletters, false) do
          scope "/escalated", Escalated.Controllers.Public, as: :newsletter_public do
            pipe_through Escalated.Plugs.EnsureNewslettersEnabled

            get "/n/o/:token", NewsletterTrackingController, :open
            get "/n/c/:token", NewsletterTrackingController, :click
            get "/n/u/:token", NewsletterTrackingController, :unsubscribe_show
            post "/n/u/:token", NewsletterTrackingController, :unsubscribe_store
            get "/n/v/:token", NewsletterTrackingController, :view
          end

          scope "/escalated/webhooks/newsletter", Escalated.Controllers.Webhooks,
            as: :newsletter_webhooks do
            pipe_through Escalated.Plugs.EnsureNewslettersEnabled

            post "/postmark", NewsletterEspWebhookController, :postmark
            post "/mailgun", NewsletterEspWebhookController, :mailgun
            post "/ses", NewsletterEspWebhookController, :ses
            post "/sendgrid", NewsletterEspWebhookController, :sendgrid
          end
        end

        # API routes
        if unquote(opts[:api]) || Application.compile_env(:escalated, :api_enabled, false) do
          scope "/agent", Escalated.Controllers.Agent, as: :agent do
            pipe_through [
              Escalated.Plugs.ExtensionConsent,
              Escalated.Plugs.EnsureAgent,
              Escalated.Plugs.RequireTwoFactor,
              Escalated.Plugs.EnforceRoutePermissions
            ]

            get "/connect-extension", BrowserExtensionsController, :show
            post "/connect-extension/approve", BrowserExtensionsController, :approve
            post "/connect-extension/deny", BrowserExtensionsController, :deny
            get "/browser-extensions", BrowserExtensionsController, :index
            delete "/browser-extensions/:id", BrowserExtensionsController, :delete
          end

          scope "/api/v1", Escalated.Controllers.Api, as: :api do
            get "/meta", ExtensionAuthController, :meta
            post "/auth/exchange", ExtensionAuthController, :exchange
            post "/auth/revoke", ExtensionAuthController, :revoke
            post "/auth/login", AuthController, :login
            post "/auth/register", AuthController, :register
            post "/auth/logout", AuthController, :logout
            post "/auth/refresh", AuthController, :refresh
            get "/auth/me", AuthController, :me
            patch "/auth/profile", AuthController, :profile
            post "/auth/validate", AuthController, :validate

            # Public reference endpoints (Flutter app / integrations).
            scope "/kb" do
              pipe_through Escalated.Plugs.EnsureKbEnabled
              get "/articles", ResourceController, :kb_articles
              get "/categories", ResourceController, :kb_categories
            end

            get "/departments", ResourceController, :departments
            get "/tags", ResourceController, :tags

            # Anonymous (guest) ticket submission + lookup by token, and the
            # mobile guest API. Mounted only while `routes: [guest: ...]` is on.
            if escalated_guest do
              unquote(guest_api_routes())
            end
          end

          # The ticket endpoints read and change any ticket, so they need a
          # known caller -- the host's current_user, or a bearer token the host
          # validates -- who passes agent_check. 401 without one, 403 for a
          # user who is not an agent. Laravel guards the same endpoints with
          # an agent token.
          scope "/api/v1", Escalated.Controllers.Api, as: :api do
            pipe_through [
              Escalated.Plugs.ApiAuthenticate,
              Escalated.Plugs.EnsureAgent,
              Escalated.Plugs.EnforceRoutePermissions
            ]

            get "/agents", TicketController, :agents
            get "/macros", TicketController, :macros
            get "/canned-responses", TicketController, :canned
            get "/tickets", TicketController, :index
            get "/tickets/:reference", TicketController, :show
            post "/tickets", TicketController, :create
            delete "/tickets/:reference", TicketController, :delete
            post "/tickets/:reference/macro", TicketController, :apply_macro
            post "/tickets/:reference/reply", TicketController, :reply
            patch "/tickets/:reference/status", TicketController, :status
            patch "/tickets/:reference/priority", TicketController, :priority
            post "/tickets/:reference/assign", TicketController, :assign
            post "/tickets/:reference/actions/:action", TicketController, :custom_action
          end
        end
      end

      # The admin embedded in the host's admin panel (optional; ADR
      # 2026-11-05-embeddable-admin): the same routes, controllers and helper
      # names under the host's prefix, through the host's middleware.
      # ApplyEmbedContext comes first so the framing headers it sets when the
      # response is sent come after every later plug's. The admin gate stays
      # unless the host replaced it; two-factor and route permissions always
      # run.
      if escalated_embed.enabled do
        scope escalated_embed.path, as: :escalated do
          pipe_through [Escalated.Plugs.ApplyEmbedContext, Escalated.Plugs.InertiaErrorPage]
          pipe_through escalated_embed.middleware
          pipe_through [Escalated.Plugs.ResolveTenant, Escalated.Plugs.TicketVisibility]

          scope "/", Escalated.Controllers.Admin, as: :admin do
            pipe_through escalated_embed.guards
            unquote(admin_routes())
          end
        end
      end
    end
  end

  @doc false
  # `config :escalated, routes: [...]` as the router macros use it, read when
  # the host's router compiles. `widget` and `guest` fall back to
  # ESCALATED_WIDGET_ENABLED and ESCALATED_GUEST_ROUTES, and default to on so
  # an install that sets nothing mounts what it always has.
  def __route_switches__(config) do
    config = if is_map(config), do: Map.to_list(config), else: List.wrap(config)

    unless Keyword.keyword?(config) do
      raise ArgumentError,
            "config :escalated, routes: ... must be a keyword list, got: #{inspect(config)}"
    end

    middleware = config |> Keyword.get(:customer_middleware) |> List.wrap()

    unless Enum.all?(middleware, &is_atom/1) do
      raise ArgumentError,
            "config :escalated, routes: [customer_middleware: ...] must be pipeline names " <>
              "or plug modules, got: #{inspect(middleware)}"
    end

    %{
      widget: switch(config, :widget, "ESCALATED_WIDGET_ENABLED"),
      guest: switch(config, :guest, "ESCALATED_GUEST_ROUTES"),
      customer_middleware: middleware
    }
  end

  defp switch(config, key, env) do
    case Keyword.get(config, key) do
      nil -> System.get_env(env) not in ["false", "0", "off", "no", "FALSE", "False"]
      value -> value not in [false, "false", "0", 0]
    end
  end

  @doc false
  # The compile-time part of the embed configuration (Escalated.Embed).
  def __embed__(enabled, prefix, middleware, replace_admin_gate) do
    enabled = Escalated.Embed.truthy?(enabled)
    middleware = if is_nil(middleware), do: [], else: List.wrap(middleware)

    unless Enum.all?(middleware, &is_atom/1) do
      raise ArgumentError,
            "config :escalated, :ui, embed: [middleware: ...] must be pipeline names or plug " <>
              "modules, got: #{inspect(middleware)}"
    end

    guards =
      if Escalated.Embed.truthy?(replace_admin_gate),
        do: [Escalated.Plugs.RequireTwoFactor, Escalated.Plugs.EnforceRoutePermissions],
        else: [
          Escalated.Plugs.EnsureAdmin,
          Escalated.Plugs.RequireTwoFactor,
          Escalated.Plugs.EnforceRoutePermissions
        ]

    %{
      enabled: enabled,
      path: "/" <> Escalated.Embed.trim_prefix(prefix),
      middleware: middleware,
      guards: guards
    }
  end

  # The guest portal (escalated.guest.*): public, so it is mounted only while
  # `config :escalated, routes: [guest: ...]` is on.
  defp guest_ui_routes do
    quote do
      scope "/guest" do
        pipe_through [Escalated.Plugs.GuestRateLimit, Escalated.Plugs.GuestPrivacy]

        post "/verification", Escalated.Controllers.GuestAccessController, :challenge
        post "/lookup", Escalated.Controllers.GuestAccessController, :lookup

        post "/tickets/:token/rate",
             Escalated.Controllers.SatisfactionRatingController,
             :store_guest

        # The guest portal pages (escalated.guest.tickets.*). /create is
        # declared ahead of /:token so it is never read as a token.
        get "/create", Escalated.Controllers.Guest.TicketController, :create
        get "/:token", Escalated.Controllers.Guest.TicketController, :show

        post "/:token/rate", Escalated.Controllers.SatisfactionRatingController, :store_guest,
          as: :guest_page_rate

        scope "/" do
          pipe_through Escalated.Plugs.GuestTicketRateLimit
          post "/", Escalated.Controllers.Guest.TicketController, :store
        end

        scope "/" do
          pipe_through Escalated.Plugs.GuestReplyRateLimit
          post "/:token/reply", Escalated.Controllers.Guest.TicketController, :reply
        end
      end
    end
  end

  # The guest API and the mobile guest API, inside the `api/v1` scope: public,
  # so they are mounted only while `config :escalated, routes: [guest: ...]` is
  # on.
  defp guest_api_routes do
    quote do
      scope "/guest" do
        pipe_through [Escalated.Plugs.GuestRateLimit, Escalated.Plugs.GuestPrivacy]

        post "/verification", GuestAccessController, :challenge
        post "/lookup", GuestAccessController, :lookup

        get "/tickets/:token", GuestTicketController, :show

        scope "/" do
          pipe_through Escalated.Plugs.GuestTicketRateLimit
          post "/tickets", GuestTicketController, :create
        end

        scope "/" do
          pipe_through Escalated.Plugs.GuestReplyRateLimit
          post "/tickets/:token/replies", GuestTicketController, :reply
        end
      end

      # The mobile guest API (domain-model/mobile-guest-api.md in
      # escalated-developer-context): the same codes, grants and per-IP
      # guest budgets as the routes above. GuestPrivacy runs first so
      # rate-limit refusals carry its headers too.
      scope "/mobile/guest", as: :mobile_guest do
        pipe_through [Escalated.Plugs.GuestPrivacy, Escalated.Plugs.GuestRateLimit]

        get "/tickets/:token", MobileGuestController, :show

        scope "/" do
          pipe_through Escalated.Plugs.GuestTicketRateLimit
          post "/verification", MobileGuestController, :verification
          post "/tickets", MobileGuestController, :create
        end

        scope "/" do
          pipe_through Escalated.Plugs.GuestReplyRateLimit
          post "/lookup", MobileGuestController, :lookup
          post "/tickets/:token/replies", MobileGuestController, :reply
        end
      end
    end
  end

  # Every admin route below `{prefix}/admin` (or the embed prefix), in the order
  # they are matched.
  defp admin_routes do
    quote do
      get "/tickets", TicketController, :index

      # Ticket merge (the shared TicketMergeDialog) and bulk actions
      # (BulkActionBar). merge-search is declared ahead of
      # /tickets/:reference so the literal segment is never read as a
      # reference.
      get "/tickets/merge-search", TicketMergeController, :search
      post "/tickets/bulk", Escalated.Controllers.BulkActionController, :bulk, alias: false
      post "/tickets/:reference/merge", TicketMergeController, :merge
      get "/tickets/:reference", TicketController, :show
      post "/tickets/:reference/reply", TicketController, :reply
      post "/tickets/:reference/note", TicketController, :note
      patch "/tickets/:reference/status", TicketController, :status
      patch "/tickets/:reference/priority", TicketController, :priority
      post "/tickets/:reference/assign", TicketController, :assign
      patch "/tickets/:reference/tags", TicketController, :tags
      # The shared ticket page posts these (escalated.admin.tickets.*). Status
      # and priority are POST there; the PATCH routes stay for API clients.
      post "/tickets/:reference/status", TicketController, :status
      post "/tickets/:reference/priority", TicketController, :priority
      post "/tickets/:reference/follow", TicketController, :follow
      post "/tickets/:reference/macro", TicketController, :macro
      post "/tickets/:reference/presence", TicketController, :presence
      post "/tickets/:reference/replies/:reply_id/pin", TicketController, :pin
      post "/tickets/:reference/tags", TicketController, :tags
      post "/tickets/:reference/department", TicketController, :department
      post "/tickets/:reference/subjects", TicketSubjectController, :create
      delete "/tickets/:reference/subjects/:id", TicketSubjectController, :delete

      # Typed ticket-to-ticket links (problem/incident, parent/child, related).
      get "/tickets/:reference/links", TicketLinkController, :index
      post "/tickets/:reference/links", TicketLinkController, :create
      delete "/tickets/:reference/links/:id", TicketLinkController, :delete

      # Side conversations (internal-note / email side-channel threads).
      get "/tickets/:reference/side-conversations", SideConversationController, :index
      post "/tickets/:reference/side-conversations", SideConversationController, :create

      post "/tickets/:reference/side-conversations/:id/reply",
           SideConversationController,
           :reply

      post "/tickets/:reference/side-conversations/:id/close",
           SideConversationController,
           :close

      patch "/tickets/:reference/department", TicketController, :department
      post "/tickets/:reference/snooze", TicketController, :snooze
      post "/tickets/:reference/unsnooze", TicketController, :unsnooze
      post "/tickets/:reference/split", TicketController, :split

      # SLA policies (Laravel's resource routes: /create and /:id/edit).
      get "/sla-policies/create", SlaPolicyController, :new
      get "/sla-policies/:id/edit", SlaPolicyController, :edit

      resources "/sla-policies", SlaPolicyController, only: [:index, :create, :update, :delete]

      # Business hours (Laravel's resource routes: /create and /:id/edit).
      # Custom fields and custom objects (escalated.admin.custom-fields.*,
      # escalated.admin.custom-objects.*, Laravel's paths). The literal
      # segments are declared before the :id routes.
      get "/custom-fields/create", CustomFieldController, :new
      post "/custom-fields/reorder", CustomFieldController, :reorder
      get "/custom-fields/:id/edit", CustomFieldController, :edit

      resources "/custom-fields", CustomFieldController, only: [:index, :create, :update, :delete]

      # Custom ticket statuses (escalated.admin.statuses.*, Laravel's
      # paths).
      get "/statuses/create", StatusController, :new
      get "/statuses/:id/edit", StatusController, :edit

      resources "/statuses", StatusController, only: [:index, :create, :update, :delete]

      # Import wizard (escalated.admin.import.*, Laravel's paths). The
      # literal segments come before the :platform ones.
      get "/import", ImportController, :index
      get "/import/progress/:job_id", ImportController, :progress
      get "/import/status/:job_id", ImportController, :status
      post "/import/pause/:job_id", ImportController, :pause
      post "/import/resume/:job_id", ImportController, :resume
      post "/import/cancel/:job_id", ImportController, :cancel
      get "/import/:platform/connect", ImportController, :connect
      post "/import/:platform/test-connection", ImportController, :test_connection
      get "/import/:platform/mapping", ImportController, :mapping
      post "/import/:platform/review", ImportController, :review
      post "/import/:platform/start", ImportController, :start

      get "/custom-objects/create", CustomObjectController, :new
      get "/custom-objects/:id/edit", CustomObjectController, :edit
      get "/custom-objects/:id/records", CustomObjectController, :records
      post "/custom-objects/:id/records", CustomObjectController, :create_record
      put "/custom-objects/:id/records/:record_id", CustomObjectController, :update_record
      patch "/custom-objects/:id/records/:record_id", CustomObjectController, :update_record
      delete "/custom-objects/:id/records/:record_id", CustomObjectController, :delete_record

      resources "/custom-objects", CustomObjectController,
        only: [:index, :create, :update, :delete]

      get "/business-hours/create", BusinessHoursController, :new
      get "/business-hours/:id/edit", BusinessHoursController, :edit

      resources "/business-hours", BusinessHoursController,
        only: [:index, :create, :update, :delete]

      get "/audit-log", AuditLogController, :index

      # Report screens (escalated.admin.reports.*, Laravel's paths).
      get "/reports", ReportController, :index
      get "/reports/dashboard", ReportController, :dashboard
      get "/reports/agents", ReportController, :agents
      get "/reports/sla", ReportController, :sla
      get "/reports/csat", ReportController, :csat
      get "/reports/comparison", ReportController, :comparison
      get "/reports/frt", ReportController, :response_times
      get "/reports/response-times", ReportController, :response_times
      get "/reports/resolution", ReportController, :resolution_times
      get "/reports/resolution-times", ReportController, :resolution_times
      get "/reports/agent-ranking", ReportController, :agent_ranking
      get "/reports/agent/:id/detail", ReportController, :agent_detail
      get "/reports/sla-trends", ReportController, :sla_trends
      get "/reports/cohorts", ReportController, :cohorts

      resources "/departments", DepartmentController
      resources "/tags", TagController, except: [:edit]

      resources "/skills", SkillController, except: [:show]

      # Knowledge base admin (articles + categories).
      resources "/kb/categories", ArticleCategoryController, except: [:edit, :new, :show]
      resources "/kb/articles", ArticleController, except: [:edit, :new]

      # The shared pages' paths (escalated.admin.kb-articles.* and
      # kb-categories.*, Laravel's resource routes). The /kb/ paths above
      # stay for existing links.
      get "/kb-articles/create", ArticleController, :new
      get "/kb-articles/:id/edit", ArticleController, :edit
      resources "/kb-articles", ArticleController, only: [:index, :create, :update, :delete]

      resources "/kb-categories", ArticleCategoryController,
        only: [:index, :create, :update, :delete]

      # Users (host User model: list + grant/revoke admin/agent).
      # Surfaces the host's `users` table for an admin to flip the
      # `is_admin` / `is_agent` columns from the panel.
      get "/users", UserController, :index
      patch "/users/:user_id/role", UserController, :update_role

      # API tokens for the JSON ticket API (Admin/ApiTokens/Index).
      get "/api-tokens", ApiTokenController, :index
      post "/api-tokens", ApiTokenController, :create
      patch "/api-tokens/:id", ApiTokenController, :update
      put "/api-tokens/:id", ApiTokenController, :update
      delete "/api-tokens/:id", ApiTokenController, :delete

      # Roles screens and role assignment: only while roles & permissions
      # is switched on (404 otherwise; Escalated.AccessFeatures).
      scope "/" do
        pipe_through Escalated.Plugs.EnsureFeatureEnabled.RolesPermissions

        get "/roles/create", RoleController, :new
        get "/roles/:id/edit", RoleController, :edit
        resources "/roles", RoleController, only: [:index, :create, :update, :delete]
        put "/users/:user_id/roles", UserController, :update_roles
      end

      # @mention autocomplete: matching agents by name/email.
      get "/agents/search", AgentSearchController, :search

      get "/settings", SettingsController, :index
      post "/settings", SettingsController, :update
      put "/settings", SettingsController, :update

      # AI assist (docs/ai-assist.md). The page stays reachable while the
      # feature is off, so an admin can set it up and turn it on.
      get "/settings/ai", AiAssistSettingsController, :index
      post "/settings/ai", AiAssistSettingsController, :update
      get "/settings/ai/usage", AiAssistSettingsController, :usage
      post "/settings/ai/test", AiAssistSettingsController, :test
      post "/settings/ai/models", AiAssistSettingsController, :models
      post "/settings/ai/connections", AiAssistSettingsController, :store_connection
      put "/settings/ai/connections/:id", AiAssistSettingsController, :update_connection
      delete "/settings/ai/connections/:id", AiAssistSettingsController, :destroy_connection

      # CSAT settings (question text, scale, delivery trigger, delay).
      get "/settings/csat", CsatSettingsController, :index
      post "/settings/csat", CsatSettingsController, :update

      # Data retention settings + purge preview.
      get "/settings/data-retention", DataRetentionController, :index
      post "/settings/data-retention", DataRetentionController, :update

      # Read-only view of the repo Escalated's tables live on; the
      # connection is set in config, so update only says so.
      get "/settings/database", DatabaseConnectionController, :index
      post "/settings/database/test", DatabaseConnectionController, :test
      post "/settings/database", DatabaseConnectionController, :update

      # Support email addresses and the default reply address.
      get "/settings/email", EmailSettingsController, :index
      post "/settings/email", EmailSettingsController, :update

      # MCP server (connect an AI assistant), docs/mcp.md.
      get "/settings/mcp", McpSettingsController, :index
      post "/settings/mcp", McpSettingsController, :update

      # The SSO provider and its fields: only while single sign-on is
      # switched on (404 otherwise; Escalated.AccessFeatures).
      scope "/" do
        pipe_through Escalated.Plugs.EnsureFeatureEnabled.Sso

        get "/settings/sso", SsoSettingsController, :index
        post "/settings/sso", SsoSettingsController, :update
      end

      # Event-driven admin Workflows (fired inline from TicketService on
      # ticket lifecycle events — distinct from time-based Automations
      # and agent-applied Macros; see escalated-developer-context).
      #
      # new/edit render the builder; toggle and reorder are the Index
      # page's controls. The wire shapes are fixed by
      # domain-model/workflow-admin-contract.md. reorder is declared ahead
      # of the resource so the literal segment is never read as an :id.
      post "/workflows/reorder", WorkflowController, :reorder
      # The run log, ahead of the resource so "logs" is never read as an id.
      get "/workflows/logs", WorkflowController, :logs
      get "/workflows/:id/logs", WorkflowController, :workflow_logs
      post "/workflows/:id/toggle", WorkflowController, :toggle
      resources "/workflows", WorkflowController

      # Time-based admin automations (distinct from event-driven Workflows
      # and agent-applied Macros — see escalated-developer-context).
      resources "/automations", AutomationController, except: [:edit, :new]
      post "/automations/run", AutomationController, :run

      # Time-based escalation rules (evaluated by
      # `mix escalated.evaluate_escalations`).
      # The shared pages link to /create and /:id/edit (Laravel's resource
      # routes); declared ahead of the resource so "create" is no id.
      get "/escalation-rules/create", EscalationRuleController, :new
      get "/escalation-rules/:id/edit", EscalationRuleController, :edit
      resources "/escalation-rules", EscalationRuleController, except: [:edit, :new]
      post "/escalation-rules/run", EscalationRuleController, :run

      # Per-agent ticket capacity (load-aware assignment).
      get "/capacity", CapacityController, :index
      patch "/capacity/:id", CapacityController, :update
      # The shared Capacity page saves with PUT (escalated.admin.capacity.update).
      put "/capacity/:id", CapacityController, :update

      # Plugins / extensibility (activate/deactivate host-registered
      # plugin modules; the hook dispatch itself lives in
      # Escalated.Plugins.Hooks).
      get "/plugins", PluginController, :index
      post "/plugins/:slug/activate", PluginController, :activate
      post "/plugins/:slug/deactivate", PluginController, :deactivate
      delete "/plugins/:slug", PluginController, :delete
      # Pages an active plugin declares (pages/0), rendered as the shared
      # Escalated/Plugin/Page (plugin contract, "Pages").
      get "/plugins/:slug/*route", PluginPageController, :show

      # Macro admin CRUD (the agent-facing apply endpoint lives in
      # the agent scope above).
      resources "/macros", MacroController, except: [:edit, :new]

      # Canned-response library admin CRUD (the agent-facing list lives
      # in the agent scope above).
      resources "/canned-responses", CannedResponseController, except: [:edit, :new]

      # Outbound webhooks: CRUD over subscriptions plus the per-webhook
      # delivery log and a manual delivery retry.
      get "/webhooks/create", WebhookController, :new
      get "/webhooks/:id/edit", WebhookController, :edit
      resources "/webhooks", WebhookController, only: [:index, :create, :update, :delete]
      post "/webhooks/deliveries/:id/retry", WebhookController, :retry
      get "/webhooks/:id/deliveries", WebhookController, :deliveries
      post "/webhook-deliveries/:id/retry", WebhookController, :retry

      get "/settings/public-tickets", SettingsController, :public_tickets
      # The shared page posts; PUT is kept for existing clients.
      post "/settings/public-tickets", SettingsController, :update_public_tickets
      put "/settings/public-tickets", SettingsController, :update_public_tickets
    end
  end

  # The newsletter admin. It stays at {prefix}/admin/newsletters while the
  # rest of the admin is embedded (the ADR leaves it where it is).
  defp newsletter_admin_routes do
    quote do
      if Application.compile_env(:escalated, :enable_newsletters, false) do
        # Newsletter admin (static paths before :newsletter catch-all)
        get "/newsletters", NewsletterController, :index
        get "/newsletters/new", NewsletterController, :create
        post "/newsletters", NewsletterController, :store
        post "/newsletters/preview", NewsletterController, :preview
        post "/newsletters/test", NewsletterController, :test_send

        get "/newsletters/lists", NewsletterListController, :index
        get "/newsletters/lists/new", NewsletterListController, :create
        post "/newsletters/lists", NewsletterListController, :store
        get "/newsletters/lists/:list", NewsletterListController, :show
        put "/newsletters/lists/:list", NewsletterListController, :update
        delete "/newsletters/lists/:list", NewsletterListController, :delete
        post "/newsletters/lists/:list/members", NewsletterListController, :add_member

        delete "/newsletters/lists/:list/members/:contact_id",
               NewsletterListController,
               :remove_member

        post "/newsletters/lists/:list/import", NewsletterListController, :import_csv

        get "/newsletters/templates", NewsletterTemplateController, :index
        get "/newsletters/templates/new", NewsletterTemplateController, :create
        post "/newsletters/templates", NewsletterTemplateController, :store
        get "/newsletters/templates/:template", NewsletterTemplateController, :show
        put "/newsletters/templates/:template", NewsletterTemplateController, :update
        delete "/newsletters/templates/:template", NewsletterTemplateController, :delete

        get "/newsletters/settings", NewsletterSettingsController, :show
        put "/newsletters/settings", NewsletterSettingsController, :update

        get "/newsletters/:newsletter", NewsletterController, :show
        get "/newsletters/:newsletter/edit", NewsletterController, :edit
        put "/newsletters/:newsletter", NewsletterController, :update
        delete "/newsletters/:newsletter", NewsletterController, :delete
      end
    end
  end
end
