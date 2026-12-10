defmodule Escalated.Controllers.Admin.AiAssistSettingsController do
  @moduledoc """
  Admin > Settings > AI assist (docs/ai-assist.md): the settings, the provider
  connections, "Test connection", "Fetch models" and the usage log.

  API keys go in and never come out: the page sees `api_key_set` only, a
  blank (or masked) key on edit keeps the stored one, and a stored key is
  never sent to another scheme, host or port unless it is typed again.
  """
  use Phoenix.Controller, formats: [:html, :json]
  import Plug.Conn
  import Ecto.Query, only: [from: 2]

  alias Escalated.Ai.{Driver, ProviderError, Settings}
  alias Escalated.Controllers.FormResponse
  alias Escalated.Rendering.{UIRenderer, UserDirectory}
  alias Escalated.Schemas.{AiConnection, AiRequest}

  @usage_limit 100
  @key_again "Enter the API key again when you change the server it is sent to."
  @no_secret "Set :two_factor_secret or :guest_access_secret (32 bytes or more) in the " <>
               "Escalated config first, so it can be stored encrypted."

  def index(conn, _params) do
    UIRenderer.render_page(conn, "Escalated/Admin/Settings/AiAssist", %{
      settings: Settings.all(),
      connections:
        from(c in AiConnection, order_by: [asc: c.id])
        |> Escalated.repo().all()
        |> Enum.map(&AiConnection.to_admin_map/1),
      drivers: AiConnection.drivers(),
      usage: usage_rows()
    })
  end

  def update(conn, params) do
    case validate_settings(params) do
      {:ok, values} ->
        Settings.save(values)

        conn
        |> put_flash(:info, "AI assist settings updated.")
        |> redirect(to: page_path())

      {:error, errors} ->
        FormResponse.invalid(conn, errors, page_path())
    end
  end

  def store_connection(conn, params) do
    with {:ok, attrs} <- validate_connection(params),
         key = key_from(params),
         :ok <- can_store_key(key) do
      %AiConnection{}
      |> AiConnection.changeset(attrs)
      |> Ecto.Changeset.put_change(:api_key, if(key == "", do: nil, else: key))
      |> Escalated.repo().insert!()

      conn |> put_flash(:info, "Connection added.") |> redirect(to: page_path())
    else
      {:error, errors} -> FormResponse.invalid(conn, errors, page_path())
    end
  end

  def update_connection(conn, %{"id" => id} = params) do
    with %AiConnection{} = saved <- find(id),
         {:ok, attrs} <- validate_connection(params),
         {:ok, key_change} <- key_change(saved, attrs.base_url, params) do
      saved
      |> AiConnection.changeset(attrs)
      |> then(fn changeset ->
        case key_change do
          :keep -> changeset
          {:set, key} -> Ecto.Changeset.put_change(changeset, :api_key, key)
        end
      end)
      |> Escalated.repo().update!()

      conn |> put_flash(:info, "Connection updated.") |> redirect(to: page_path())
    else
      nil -> not_found(conn)
      {:error, errors} -> FormResponse.invalid(conn, errors, page_path())
    end
  end

  def destroy_connection(conn, %{"id" => id}) do
    case find(id) do
      nil ->
        not_found(conn)

      connection ->
        if Settings.get("ai_default_connection_id") == connection.id,
          do: Settings.save(%{"ai_default_connection_id" => nil})

        Escalated.repo().delete!(connection)
        conn |> put_flash(:info, "Connection deleted.") |> redirect(to: page_path())
    end
  end

  @doc """
  Sends a one-line prompt. Takes a saved connection (`connection_id`), the
  form's unsaved fields, or both (a blank key then uses the saved one). Not
  logged.
  """
  def test(conn, params) do
    with {:ok, connection} <- connection_from(params, true) do
      settings = Settings.all()
      started = System.monotonic_time(:millisecond)

      try do
        result =
          Driver.for(connection).complete(
            connection,
            "You are checking that an API connection works. Answer with the single word OK.",
            "Reply with OK.",
            max(16, min(200, settings["ai_max_output_tokens"])),
            settings["ai_temperature"]
          )

        ms = System.monotonic_time(:millisecond) - started

        json(conn, %{
          ok: true,
          message: "Connected. The model answered in #{ms} ms.",
          model: result.model || connection.model
        })
      rescue
        error in ProviderError -> json(conn, %{ok: false, message: error.message})
      end
    else
      {:error, status, body} -> conn |> put_status(status) |> json(body)
    end
  end

  @doc "GET {base}/models, for the \"Fetch models\" button."
  def models(conn, params) do
    with {:ok, connection} <- connection_from(params, false) do
      try do
        json(conn, %{models: Driver.for(connection).models(connection)})
      rescue
        error in ProviderError -> conn |> put_status(422) |> json(%{message: error.message})
      end
    else
      {:error, status, body} -> conn |> put_status(status) |> json(body)
    end
  end

  def usage(conn, _params), do: json(conn, %{data: usage_rows()})

  # The last 100 requests, newest first. Never the prompt or the answer.
  defp usage_rows do
    repo = Escalated.repo()
    rows = repo.all(from(r in AiRequest, order_by: [desc: r.id], limit: @usage_limit))
    users = rows |> Enum.map(& &1.user_id) |> UserDirectory.lookup()

    names =
      case rows |> Enum.map(& &1.ai_connection_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
        [] ->
          %{}

        ids ->
          repo.all(from(c in AiConnection, where: c.id in ^ids, select: {c.id, c.name}))
          |> Map.new()
      end

    Enum.map(rows, fn row ->
      %{
        id: row.id,
        created_at: row.inserted_at && DateTime.to_iso8601(row.inserted_at),
        agent: if(row.user_id, do: UserDirectory.name(users, row.user_id) || "##{row.user_id}"),
        feature: row.feature,
        connection: Map.get(names, row.ai_connection_id),
        model: row.model,
        input_tokens: row.input_tokens,
        output_tokens: row.output_tokens,
        duration_ms: row.duration_ms,
        status: row.status,
        error: row.error
      }
    end)
  end

  # ---- settings -----------------------------------------------------------

  @bool_keys ~w(ai_enabled ai_feature_suggest_reply ai_feature_summarize ai_feature_rewrite
                ai_include_internal_notes ai_include_customer_email ai_knowledge_base
                ai_log_content)

  defp validate_settings(params) do
    params = Map.take(params, Settings.keys())

    {values, errors} =
      Enum.reduce(params, {%{}, %{}}, fn {key, value}, {values, errors} ->
        case setting(key, value) do
          {:ok, typed} -> {Map.put(values, key, typed), errors}
          {:error, message} -> {values, Map.put(errors, key, [message])}
        end
      end)

    errors =
      errors
      |> check_default_connection(values)
      |> check_enabled(values)
      |> check_log_content(values)

    if errors == %{}, do: {:ok, values}, else: {:error, errors}
  end

  defp setting(key, value) when key in @bool_keys do
    case Settings.cast(:bool, value, :invalid) do
      :invalid -> {:error, "The #{key} field must be true or false."}
      bool -> {:ok, bool}
    end
  end

  defp setting("ai_default_connection_id", value) when value in [nil, ""], do: {:ok, nil}

  defp setting("ai_default_connection_id", value) do
    case Settings.parse_number(value) do
      n when is_integer(n) -> {:ok, n}
      _ -> {:error, "The ai_default_connection_id field must be an integer."}
    end
  end

  defp setting("ai_instructions", nil), do: {:ok, ""}

  defp setting("ai_instructions", value) when is_binary(value) do
    if String.length(value) <= 5000,
      do: {:ok, value},
      else: {:error, "The ai_instructions field must not be greater than 5000 characters."}
  end

  defp setting("ai_instructions", _), do: {:error, "The ai_instructions field must be a string."}

  defp setting("ai_max_output_tokens", value),
    do: integer_between(value, 50, 32_000, "ai_max_output_tokens")

  defp setting("ai_requests_per_minute", value),
    do: integer_between(value, 1, 600, "ai_requests_per_minute")

  defp setting("ai_temperature", value) do
    case Settings.parse_number(value) do
      n when is_number(n) and n >= 0 and n <= 2 -> {:ok, n / 1}
      n when is_number(n) -> {:error, "The ai_temperature field must be between 0 and 2."}
      _ -> {:error, "The ai_temperature field must be a number."}
    end
  end

  defp integer_between(value, min, max, key) do
    case Settings.parse_number(value) do
      n when is_integer(n) and n >= min and n <= max -> {:ok, n}
      n when is_integer(n) -> {:error, "The #{key} field must be between #{min} and #{max}."}
      _ -> {:error, "The #{key} field must be an integer."}
    end
  end

  defp check_default_connection(errors, %{"ai_default_connection_id" => id})
       when is_integer(id) do
    if Escalated.repo().exists?(from(c in AiConnection, where: c.id == ^id)),
      do: errors,
      else:
        Map.put_new(errors, "ai_default_connection_id", ["Choose one of the connections below."])
  end

  defp check_default_connection(errors, _values), do: errors

  defp check_enabled(errors, %{"ai_enabled" => true}) do
    if Escalated.repo().exists?(from(c in AiConnection, where: c.is_active == true)),
      do: errors,
      else:
        Map.put_new(errors, "ai_enabled", [
          "Add an active connection before turning AI assist on."
        ])
  end

  defp check_enabled(errors, _values), do: errors

  defp check_log_content(errors, %{"ai_log_content" => true}) do
    if encryption_ready?(),
      do: errors,
      else:
        Map.put_new(errors, "ai_log_content", ["To keep request text, " <> lcfirst(@no_secret)])
  end

  defp check_log_content(errors, _values), do: errors

  defp lcfirst(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  # ---- connections --------------------------------------------------------

  defp validate_connection(params) do
    name = trimmed(params["name"])
    driver = params["driver"]
    base_url = trimmed(params["base_url"])
    model = trimmed(params["model"])
    key = params["api_key"]

    errors =
      %{}
      |> check("name", name == "", "The name field is required.")
      |> check(
        "name",
        String.length(name) > 100,
        "The name field must not be greater than 100 characters."
      )
      |> check("driver", driver not in AiConnection.drivers(), "The selected driver is invalid.")
      |> check("base_url", base_url == "", "The base url field is required.")
      |> check(
        "base_url",
        base_url != "" and not url?(base_url),
        "The base url field must be a valid URL."
      )
      |> check(
        "base_url",
        String.length(base_url) > 500,
        "The base url field must not be greater than 500 characters."
      )
      |> check("model", model == "", "The model field is required.")
      |> check(
        "model",
        String.length(model) > 200,
        "The model field must not be greater than 200 characters."
      )
      |> check(
        "api_key",
        not (is_nil(key) or is_binary(key)),
        "The api key field must be a string."
      )
      |> check(
        "api_key",
        is_binary(key) and String.length(key) > 2000,
        "The api key field must not be greater than 2000 characters."
      )
      |> check(
        "is_active",
        Map.has_key?(params, "is_active") and
          Settings.cast(:bool, params["is_active"], :invalid) == :invalid,
        "The is active field must be true or false."
      )

    if errors == %{} do
      {:ok,
       %{
         name: name,
         driver: driver,
         base_url: String.trim_trailing(base_url, "/"),
         model: model,
         is_active: Settings.cast(:bool, Map.get(params, "is_active", true), true)
       }}
    else
      {:error, errors}
    end
  end

  # What happens to the stored key on edit: cleared on request, replaced by a
  # typed key, kept otherwise -- unless the connection now points at another
  # server, which needs the key typed again.
  defp key_change(saved, new_base_url, params) do
    key = key_from(params)

    cond do
      Settings.cast(:bool, params["clear_api_key"], false) ->
        {:ok, {:set, nil}}

      key != "" ->
        with :ok <- can_store_key(key), do: {:ok, {:set, key}}

      AiConnection.api_key?(saved) and moves_key?(saved.base_url, new_base_url) ->
        {:error, %{"api_key" => [@key_again]}}

      true ->
        {:ok, :keep}
    end
  end

  # A saved connection, the form's unsaved fields, or both, as an unsaved
  # connection to call.
  defp connection_from(params, require_model?) do
    with :ok <- no_errors(call_errors(params, require_model?)),
         {:ok, saved} <- saved_connection(params["connection_id"]) do
      connection =
        (saved || %AiConnection{})
        |> put_if_present(:driver, params["driver"])
        |> put_if_present(
          :base_url,
          params["base_url"] && String.trim_trailing(trimmed(params["base_url"]), "/")
        )
        |> put_if_present(:model, params["model"] && trimmed(params["model"]))

      key = key_from(params)

      cond do
        key != "" ->
          finish(%{connection | api_key: key}, require_model?)

        saved && AiConnection.api_key?(saved) && moves_key?(saved.base_url, connection.base_url) ->
          {:error, 422, %{message: @key_again}}

        true ->
          finish(connection, require_model?)
      end
    end
  end

  defp call_errors(params, require_model?) do
    errors =
      %{}
      |> check(
        "connection_id",
        present?(params["connection_id"]) and
          not is_integer(Settings.parse_number(params["connection_id"])),
        "The connection id field must be an integer."
      )
      |> check(
        "driver",
        present?(params["driver"]) and params["driver"] not in AiConnection.drivers(),
        "The selected driver is invalid."
      )
      |> check(
        "base_url",
        present?(params["base_url"]) and not url?(trimmed(params["base_url"])),
        "The base url field must be a valid URL."
      )

    if present?(params["connection_id"]) do
      errors
    else
      errors
      |> check(
        "driver",
        not present?(params["driver"]),
        "The driver field is required when connection id is not present."
      )
      |> check(
        "base_url",
        not present?(params["base_url"]),
        "The base url field is required when connection id is not present."
      )
      |> check(
        "model",
        require_model? and not present?(params["model"]),
        "The model field is required when connection id is not present."
      )
    end
  end

  defp finish(connection, true) do
    if trimmed(connection.model) == "",
      do: {:error, 422, %{message: "Enter a model first."}},
      else: {:ok, connection}
  end

  defp finish(connection, false), do: {:ok, connection}

  defp no_errors(errors) when errors == %{}, do: :ok

  defp no_errors(errors) do
    first = errors |> Map.values() |> List.first() |> List.first()
    {:error, 422, %{message: first, errors: errors}}
  end

  defp saved_connection(id) do
    if present?(id) do
      case find(id) do
        nil -> {:error, 404, %{message: "Not found."}}
        connection -> {:ok, connection}
      end
    else
      {:ok, nil}
    end
  end

  defp put_if_present(connection, field, value) do
    if present?(value),
      do: Map.put(connection, field, String.trim(to_string(value))),
      else: connection
  end

  # Whether a saved key would go to a different scheme, host or port than it
  # was saved for. A key is never sent to a new server unless the admin types
  # it again, so an admin who cannot read the key cannot redirect it.
  defp moves_key?(from, to), do: origin(from) != origin(to)

  defp origin(url) do
    case URI.parse(to_string(url)) do
      %URI{scheme: scheme, host: host, port: port} ->
        String.downcase("#{scheme}://#{host}:#{port}")
    end
  end

  # The key the admin typed, or "" for "keep the stored key".
  defp key_from(params) do
    key = trimmed(params["api_key"])
    if Regex.match?(~r/^.{0,3}\*{3,}$/u, key), do: "", else: key
  end

  defp can_store_key(""), do: :ok

  defp can_store_key(_key) do
    if encryption_ready?(), do: :ok, else: {:error, %{"api_key" => [@no_secret]}}
  end

  # Escalated.Types.EncryptedString derives its key from one of these.
  defp encryption_ready? do
    base = Escalated.config(:two_factor_secret) || Escalated.config(:guest_access_secret)
    is_binary(base) and byte_size(base) >= 32
  end

  defp url?(value) do
    case URI.parse(value) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        host != ""

      _ ->
        false
    end
  end

  defp find(id) do
    case Settings.parse_number(id) do
      n when is_integer(n) -> Escalated.repo().get(AiConnection, n)
      _ -> nil
    end
  end

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: ""

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true

  defp check(errors, field, true, message), do: Map.put_new(errors, field, [message])
  defp check(errors, _field, _failed, _message), do: errors

  defp not_found(conn), do: conn |> put_status(404) |> json(%{message: "Not found."})

  defp page_path, do: Escalated.Embed.admin_path("/settings/ai")
end
