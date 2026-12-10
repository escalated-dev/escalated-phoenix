defmodule Escalated.Ai.Settings do
  @moduledoc """
  AI assist settings (docs/ai-assist.md).

  Each `ai_<key>` admin setting lives in the settings store
  (`escalated_settings`); until an admin saves one, `config :escalated, ai:
  [<key>: ...]` is the fallback, then the default below. The keys and defaults
  are the same in every Escalated backend.

  `timeout` (seconds, 60) and `max_context_characters` (24,000) are config
  only.
  """
  import Ecto.Query, only: [from: 2]

  alias Escalated.Schemas.{AiConnection, EscalatedSetting}
  alias Escalated.Services.SettingsService

  @features ~w(suggest_reply summarize rewrite)

  # key => {type, default}
  @keys [
    {"ai_enabled", {:bool, false}},
    {"ai_default_connection_id", {:int_or_nil, nil}},
    {"ai_feature_suggest_reply", {:bool, true}},
    {"ai_feature_summarize", {:bool, true}},
    {"ai_feature_rewrite", {:bool, true}},
    {"ai_instructions", {:string, ""}},
    {"ai_include_internal_notes", {:bool, false}},
    {"ai_include_customer_email", {:bool, false}},
    {"ai_knowledge_base", {:bool, true}},
    {"ai_max_output_tokens", {:int, 800}},
    {"ai_temperature", {:float, 0.3}},
    {"ai_requests_per_minute", {:int, 10}},
    {"ai_log_content", {:bool, false}}
  ]
  @key_names Enum.map(@keys, &elem(&1, 0))

  @doc "The three features."
  def features, do: @features

  @doc "Every setting key, in the order the admin page shows them."
  def keys, do: @key_names

  @doc "The type of a setting: :bool, :int, :int_or_nil, :float or :string."
  def type(key), do: key |> spec!() |> elem(0)

  @doc "One setting, typed."
  def get(key), do: Map.fetch!(all(), key)

  @doc "Every setting, typed, as a map keyed by the setting key."
  def all do
    stored = stored()

    Map.new(@keys, fn {key, {type, default}} ->
      value =
        case Map.fetch(stored, key) do
          {:ok, value} -> value
          :error -> configured(key, default)
        end

      {key, cast(type, value, default)}
    end)
  end

  @doc """
  Saves the given settings (`%{key => value}`, values already validated).
  Unknown keys are ignored.
  """
  def save(values) when is_map(values) do
    Escalated.repo().transaction(fn ->
      Enum.each(values, fn {key, value} ->
        if key in @key_names do
          {:ok, _} = SettingsService.set(key, store(value), "ai")
        end
      end)
    end)

    :ok
  end

  @doc "Whether the master switch is on."
  def enabled?, do: get("ai_enabled") == true

  @doc "Whether AI assist and `feature` are both on."
  def feature_enabled?(feature) when feature in @features do
    settings = all()
    settings["ai_enabled"] == true and settings["ai_feature_" <> feature] == true
  end

  def feature_enabled?(_feature), do: false

  @doc """
  The connection every feature uses: the admin's default when it is active,
  otherwise (no default chosen) the oldest active connection. A default that
  was switched off is not replaced by another connection.
  """
  def connection do
    repo = Escalated.repo()

    case get("ai_default_connection_id") do
      nil ->
        repo.one(
          from(c in AiConnection, where: c.is_active == true, order_by: [asc: c.id], limit: 1)
        )

      id ->
        repo.one(from(c in AiConnection, where: c.id == ^id and c.is_active == true))
    end
  end

  @doc """
  The agent ticket page's `ai` prop: nil unless AI assist is on and has a
  connection to use, so the page shows no AI controls otherwise.
  """
  def page_prop do
    settings = all()

    if settings["ai_enabled"] == true and connection() != nil do
      %{
        enabled: true,
        features: Map.new(@features, &{&1, settings["ai_feature_" <> &1] == true})
      }
    end
  rescue
    # The AI tables may not be migrated yet; the page then shows nothing new.
    _ -> nil
  end

  @doc "A config-only value: `:timeout` (seconds) or `:max_context_characters`."
  def config(:timeout), do: positive(configured("timeout", 60), 60)

  def config(:max_context_characters),
    do: positive(configured("max_context_characters", 24_000), 24_000)

  defp positive(value, default) do
    case cast(:int, value, default) do
      n when n > 0 -> n
      _ -> default
    end
  end

  # The raw stored values. A row whose value is "" counts as saved (an admin
  # who clears the instructions gets no instructions, not the config ones).
  defp stored do
    from(s in EscalatedSetting, where: s.key in ^@key_names, select: {s.key, s.value})
    |> Escalated.repo().all()
    |> Map.new()
  rescue
    # The settings table may not exist yet.
    _ -> %{}
  end

  defp configured(key, default) do
    name = String.replace_prefix(key, "ai_", "")

    case Escalated.config(:ai, []) do
      config when is_list(config) or is_map(config) ->
        Enum.find_value(config, default, fn {k, v} -> if to_string(k) == name, do: v end)

      _ ->
        default
    end
  end

  defp spec!(key) do
    case List.keyfind(@keys, key, 0) do
      {^key, spec} -> spec
      nil -> raise ArgumentError, "unknown AI setting #{inspect(key)}"
    end
  end

  @doc false
  def cast(:bool, value, default) do
    case value do
      v when v in [true, "true", "1", 1, "on", "yes"] -> true
      v when v in [false, "false", "0", 0, "", "off", "no"] -> false
      _ -> default
    end
  end

  def cast(:int, value, default) do
    case parse_number(value) do
      n when is_number(n) -> trunc(n)
      _ -> default
    end
  end

  def cast(:int_or_nil, value, default) do
    case value do
      nil -> nil
      "" -> nil
      _ -> cast(:int, value, default)
    end
  end

  def cast(:float, value, default) do
    case parse_number(value) do
      n when is_number(n) -> n / 1
      _ -> default
    end
  end

  def cast(:string, nil, _default), do: ""
  def cast(:string, value, _default) when is_binary(value), do: value
  def cast(:string, value, _default), do: to_string(value)

  @doc false
  def parse_number(value) when is_number(value), do: value

  def parse_number(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(trimmed) do
          {f, ""} -> f
          _ -> nil
        end
    end
  end

  def parse_number(_value), do: nil

  defp store(true), do: "1"
  defp store(false), do: "0"
  defp store(nil), do: ""
  defp store(value) when is_float(value), do: Float.to_string(value)
  defp store(value), do: to_string(value)
end
