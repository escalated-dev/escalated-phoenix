defmodule Escalated.Services.InboundEmailSettings do
  @moduledoc """
  Reply-by-email options an admin can change on the Settings page.

  Each one reads the stored setting (`escalated_settings`) first and falls
  back to the application environment, so a host that never opens the
  Settings page keeps whatever its config says. A value saved on the page
  wins over config until it is changed there again.

      Setting key                           Config (config :escalated, ...)
      agent_replies_enabled                 agent_replies: [enabled: false]
      agent_replies_require_authentication  agent_replies: [require_authentication: true]
      agent_replies_allowed_domains         agent_replies: [allowed_domains: []]
      agent_replies_notify_on_rejection     agent_replies: [notify_on_rejection: true]
      agent_replies_trusted_authserv_ids    agent_replies: [trusted_authserv_ids: []]
      reopen_on_requester_reply             reopen_on_reply: [requester: "always"]
      reopen_on_agent_reply                 reopen_on_reply: [agent: "never"]
      strip_quoted_requester_replies        strip_quoted_requester_replies: false

  `agent_replies` and `reopen_on_reply` may be keyword lists or maps; a key
  left out takes the default above. Lists may also be given as one string
  separated by commas. See `docs/agent-email-replies.md`.

  A port of escalated-laravel's `Support\\InboundEmailSettings`.
  """
  import Ecto.Query

  alias Escalated.Schemas.EscalatedSetting

  @reopen_modes ~w(always resolved_only never)

  # Agent reply by email, which also needs `:email_inbound_secret`.
  @agent_reply_keys ~w(
    agent_replies_enabled
    agent_replies_require_authentication
    agent_replies_allowed_domains
    agent_replies_notify_on_rejection
    agent_replies_trusted_authserv_ids
  )

  @keys @agent_reply_keys ++
          ~w(reopen_on_requester_reply reopen_on_agent_reply strip_quoted_requester_replies)

  @boolean_keys ~w(
    agent_replies_enabled
    agent_replies_require_authentication
    agent_replies_notify_on_rejection
    strip_quoted_requester_replies
  )
  @list_keys ~w(agent_replies_allowed_domains agent_replies_trusted_authserv_ids)
  @max_list_length 2000

  @domain ~r/\A(?=.{1,253}\z)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}\z/
  @authserv_id ~r/\A[a-z0-9](?:[a-z0-9._-]{0,251}[a-z0-9])?\z/

  @doc "Every setting key, as stored and as the Settings page names it."
  def keys, do: @keys

  @doc "The keys that only work with an inbound secret set."
  def agent_reply_keys, do: @agent_reply_keys

  @doc "`always`, `resolved_only` and `never`."
  def reopen_modes, do: @reopen_modes

  @doc """
  The current options, typed:

      %{
        agent_replies: %{enabled:, require_authentication:, allowed_domains:,
                         notify_on_rejection:, trusted_authserv_ids:},
        reopen_on_reply: %{requester:, agent:},
        strip_quoted_requester_replies: boolean
      }

  This is the shape `Escalated.Services.Email.Inbound.Service.process/4`
  takes in its options.
  """
  def current, do: current(stored())

  @doc false
  def current(stored) when is_map(stored) do
    agent = config(:agent_replies)
    reopen = config(:reopen_on_reply)

    %{
      agent_replies: %{
        enabled: boolean(stored, "agent_replies_enabled", option(agent, :enabled, false)),
        require_authentication:
          boolean(
            stored,
            "agent_replies_require_authentication",
            option(agent, :require_authentication, true)
          ),
        allowed_domains:
          list(stored, "agent_replies_allowed_domains", option(agent, :allowed_domains, [])),
        notify_on_rejection:
          boolean(
            stored,
            "agent_replies_notify_on_rejection",
            option(agent, :notify_on_rejection, true)
          ),
        trusted_authserv_ids:
          list(
            stored,
            "agent_replies_trusted_authserv_ids",
            option(agent, :trusted_authserv_ids, [])
          )
      },
      reopen_on_reply: %{
        requester: reopen_mode(stored, "reopen_on_requester_reply", reopen, :requester, "always"),
        agent: reopen_mode(stored, "reopen_on_agent_reply", reopen, :agent, "never")
      },
      strip_quoted_requester_replies:
        boolean(
          stored,
          "strip_quoted_requester_replies",
          Escalated.config(:strip_quoted_requester_replies, false)
        )
    }
  end

  @doc "The values the Settings page shows, keyed by setting key."
  def page_values(stored) when is_map(stored) do
    current = current(stored)
    agent = current.agent_replies

    %{
      "agent_replies_enabled" => agent.enabled,
      "agent_replies_require_authentication" => agent.require_authentication,
      "agent_replies_allowed_domains" => Enum.join(agent.allowed_domains, ", "),
      "agent_replies_notify_on_rejection" => agent.notify_on_rejection,
      "agent_replies_trusted_authserv_ids" => Enum.join(agent.trusted_authserv_ids, ", "),
      "reopen_on_requester_reply" => current.reopen_on_reply.requester,
      "reopen_on_agent_reply" => current.reopen_on_reply.agent,
      "strip_quoted_requester_replies" => current.strip_quoted_requester_replies
    }
  end

  @doc "Whether staff get their own Reply-To and their replies post (needs the inbound secret too)."
  def agent_replies_enabled?, do: current().agent_replies.enabled

  @doc """
  Whether notifications carry the "reply above this line" marker: only while
  something cuts at it, so mail is unchanged for installs that use neither
  option.
  """
  def reply_marker_enabled?(current \\ current()),
    do: current.agent_replies.enabled or current.strip_quoted_requester_replies

  @doc """
  Validate a value posted from the Settings page. Returns
  `{:ok, stored_string, type}` or `{:error, message}`.
  """
  def validate(key, value) when key in @boolean_keys do
    case parse_boolean(value) do
      {:ok, true} -> {:ok, "1", "boolean"}
      {:ok, false} -> {:ok, "0", "boolean"}
      :error -> {:error, "Must be a boolean."}
    end
  end

  def validate(key, value) when key in ["reopen_on_requester_reply", "reopen_on_agent_reply"] do
    if value in @reopen_modes,
      do: {:ok, value, "string"},
      else: {:error, "Must be one of: always, resolved_only, never."}
  end

  def validate(key, value) when key in @list_keys and (is_binary(value) or is_nil(value)) do
    value = value || ""
    entries = parse_list(value)
    {pattern, noun} = list_rule(key)

    cond do
      String.length(value) > @max_list_length ->
        {:error, "Must be at most #{@max_list_length} characters."}

      invalid = Enum.find(entries, &(not Regex.match?(pattern, &1))) ->
        {:error, "\"#{invalid}\" is not a #{noun}."}

      true ->
        {:ok, Enum.join(entries, ", "), "string"}
    end
  end

  def validate(key, _value) when key in @list_keys, do: {:error, "Must be text."}

  defp list_rule("agent_replies_allowed_domains"), do: {@domain, "domain name"}
  defp list_rule("agent_replies_trusted_authserv_ids"), do: {@authserv_id, "mail server name"}

  @doc """
  Split a list setting into lower-cased entries: a list, or text separated by
  commas, semicolons, spaces or new lines. Leading `@` and trailing dots are
  dropped, and duplicates removed.
  """
  def parse_list(value) when is_list(value), do: value |> Enum.map(&to_string/1) |> clean()

  def parse_list(value) when is_binary(value),
    do: value |> String.split(~r/[\s,;]+/, trim: true) |> clean()

  def parse_list(_), do: []

  defp clean(items) do
    items
    |> Enum.map(&(&1 |> String.replace(~r/\A[\s@.]+|[\s@.]+\z/u, "") |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  # ---------- reading ----------

  defp stored do
    from(s in EscalatedSetting, where: s.key in ^@keys, select: {s.key, s.value})
    |> Escalated.repo().all()
    |> Map.new()
  end

  defp config(key), do: Escalated.config(key, [])

  defp option(config, key, default) when is_list(config) do
    if Keyword.keyword?(config), do: Keyword.get(config, key, default), else: default
  end

  defp option(config, key, default) when is_map(config), do: Map.get(config, key, default)
  defp option(_config, _key, default), do: default

  defp boolean(stored, key, configured) do
    configured =
      case parse_boolean(configured) do
        {:ok, value} -> value
        :error -> configured not in [nil, false, "", "0", "false"]
      end

    case parse_boolean(Map.get(stored, key)) do
      {:ok, value} -> value
      :error -> configured
    end
  end

  # A stored value, even an empty one, wins over config.
  defp list(stored, key, configured) do
    case Map.fetch(stored, key) do
      {:ok, value} -> parse_list(value || "")
      :error -> parse_list(configured)
    end
  end

  defp reopen_mode(stored, key, config, kind, default) do
    configured = config |> option(kind, default) |> to_string()
    configured = if configured in @reopen_modes, do: configured, else: default
    value = Map.get(stored, key)

    if value in @reopen_modes, do: value, else: configured
  end

  defp parse_boolean(value) when value in [true, "true", 1, "1"], do: {:ok, true}
  defp parse_boolean(value) when value in [false, "false", 0, "0"], do: {:ok, false}
  defp parse_boolean(_), do: :error
end
