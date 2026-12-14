defmodule Escalated.Controllers.Api.ExtensionAuthController do
  @moduledoc false
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn
  import Ecto.Query, only: [from: 2]
  alias Escalated.Controllers.TicketDesk
  alias Escalated.Mcp.Settings
  alias Escalated.Plugs.ApiAuthenticate
  alias Escalated.RateLimiter
  alias Escalated.Schemas.{ApiToken, ExtensionCode}
  alias Escalated.Services.ApiTokenService

  plug :limit

  defp limit(conn, _) do
    bucket = action_name(conn)
    max_requests = if bucket == :exchange, do: 10, else: 60

    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-ratelimit-limit", to_string(max_requests))

    conn = if bucket == :meta, do: put_resp_header(conn, "vary", "Authorization"), else: conn

    case RateLimiter.check_with_remaining(
           {:extension, bucket},
           RateLimiter.client_key(conn.remote_ip),
           max_requests,
           60_000
         ) do
      {:allow, left} ->
        put_resp_header(conn, "x-ratelimit-remaining", to_string(left))

      {:deny, ms} ->
        seconds = ceil(ms / 1000)

        conn
        |> put_resp_header("x-ratelimit-remaining", "0")
        |> put_resp_header("retry-after", to_string(seconds))
        |> put_status(429)
        |> json(%{message: "Too many requests.", retry_after: seconds})
        |> halt()

      _ ->
        conn |> send_resp(503, "") |> halt()
    end
  end

  def meta(conn, _) do
    enabled = ApiAuthenticate.tokens_enabled?()
    base = Settings.origin(conn) <> TicketDesk.prefix() <> "/agent/"

    ticket_features =
      ~w(tickets.create tickets.macro macros canned_responses tickets.updated_since tickets.open_filter tickets.last_customer_reply_at)

    features =
      if enabled, do: ["auth.exchange", "auth.revoke" | ticket_features], else: ticket_features

    info = %{
      api_version: "1.0",
      backend: "phoenix",
      features: features,
      connect_url: if(enabled, do: base <> "connect-extension"),
      web_url_template: base <> "tickets/{reference}"
    }

    if current(conn),
      do:
        json(conn, Map.put(info, :backend_version, to_string(Application.spec(:escalated, :vsn)))),
      else: json(conn, info)
  end

  def validate_bearer(conn) do
    conn = limit(conn, [])

    if conn.halted do
      conn
    else
      with %ApiToken{} = token <- current(conn),
           %{} = user <- staff(token.user_id) do
        json(conn, %{
          valid: true,
          user: Escalated.Rendering.UserDirectory.person(user),
          abilities: token.abilities,
          is_agent: true,
          is_admin: Escalated.Permissions.admin?(user),
          token_name: token.name,
          expires_at: token.expires_at
        })
      else
        _ -> conn |> put_status(401) |> json(%{message: "Unauthenticated."})
      end
    end
  end

  def revoke(conn, _) do
    case current(conn) do
      nil ->
        conn |> put_status(401) |> json(%{message: "Unauthenticated."})

      token ->
        {:ok, _} = ApiTokenService.revoke(token)
        send_resp(conn, 204, "")
    end
  end

  def exchange(conn, _) do
    data = conn.body_params

    cond do
      not ApiAuthenticate.tokens_enabled?() ->
        send_resp(conn, 404, "")

      not Enum.all?(~w(code code_verifier redirect_uri), fn key ->
        is_binary(data[key]) and data[key] != ""
      end) ->
        conn
        |> put_status(422)
        |> json(%{message: "A code, verifier and redirect URI are required."})

      true ->
        case repo().transaction(fn -> claim(data) end) do
          {:ok, %{} = response} -> json(conn, response)
          _ -> conn |> put_status(400) |> json(%{message: "Invalid or expired code."})
        end
    end
  end

  defp repo, do: Escalated.repo()

  defp staff(id) do
    user = Escalated.user_repo().get(Escalated.user_schema(), id)
    if Escalated.Permissions.agent?(user), do: user
  end

  defp current(conn) do
    with true <- ApiAuthenticate.tokens_enabled?(),
         ["Bearer " <> plain] <- get_req_header(conn, "authorization"),
         %ApiToken{} = token <- ApiTokenService.find_by_plain_text(plain),
         false <- ApiToken.expired?(token),
         false <- token.kind == Settings.token_kind(),
         %{} <- staff(token.user_id) do
      token
    else
      _ -> nil
    end
  end

  # Claim before checking the verifier. A failed attempt consumes the code.
  defp claim(data) do
    digest = ApiTokenService.digest(data["code"])
    query = from c in ExtensionCode, where: c.digest == ^digest
    {claimed, _} = repo().update_all(from(c in query, where: c.used == false), set: [used: true])

    case {claimed, repo().one(query)} do
      {1, %ExtensionCode{} = row} ->
        verify(row, data)

      {0, %ExtensionCode{issued_token_id: id}} when not is_nil(id) ->
        repo().delete_all(
          from t in ApiToken, where: t.id == ^id and t.kind == "browser_extension"
        )

        nil

      _ ->
        nil
    end
  end

  defp verify(row, data) do
    verifier = data["code_verifier"]

    with :gt <- DateTime.compare(row.expires_at, DateTime.utc_now()),
         true <- row.redirect_uri == data["redirect_uri"],
         true <- Regex.match?(~r/\A[A-Za-z0-9._~-]{43,128}\z/, verifier),
         challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false),
         true <- Plug.Crypto.secure_compare(row.challenge, challenge),
         %{} = user <- staff(row.user_id) do
      name =
        if row.client_name == "",
          do: "Browser extension",
          else: "Browser extension (#{row.client_name})"

      {:ok, %{token: token, plain_text_token: plain}} =
        ApiTokenService.create(
          row.user_id,
          name,
          ["agent"],
          nil,
          "browser_extension",
          row.extension_id
        )

      repo().update!(Ecto.Changeset.change(row, issued_token_id: token.id))

      %{
        token: plain,
        token_type: "Bearer",
        expires_at: nil,
        user: %{id: user.id, name: Map.get(user, :name), email: Map.get(user, :email)}
      }
    else
      _ -> nil
    end
  end
end
