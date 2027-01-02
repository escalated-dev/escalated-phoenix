defmodule Escalated.Services.TwoFactorService do
  @moduledoc """
  Two-factor authentication (ADR 2026-10-29-configurable-access-features):
  TOTP enrolment, verification and single-use recovery codes.

  TOTP is RFC 6238 (SHA-1, 6 digits, 30 s steps) computed by `NimbleTOTP`,
  accepting one step of clock drift either side. The time step of each
  accepted code is recorded (`last_used_step`), and that step or any earlier
  one is refused afterwards, so a code works once.

  Secrets and recovery codes are stored encrypted
  (`Escalated.Types.EncryptedString`). Enforcement (the challenge, the
  required-enrolment redirect) is `Escalated.Plugs.RequireTwoFactor`, active
  only while `Escalated.AccessFeatures.two_factor?/0`.
  """

  import Ecto.Query, only: [dynamic: 2, from: 2, lock: 2]

  alias Escalated.Schemas.TwoFactor

  @period 30
  # Steps of clock drift accepted either side of now.
  @window 1
  @recovery_code_count 8

  # ---- Policy -----------------------------------------------------------------

  @doc """
  Whether staff must enrol: the `two_factor_required` setting when an admin
  has saved it, else `config :escalated, two_factor: [required: true]` (env
  `ESCALATED_TWO_FACTOR_REQUIRED`). Only while the two-factor switch is on.
  """
  def required? do
    Escalated.AccessFeatures.two_factor?() and
      Escalated.Services.GeneralSettings.enabled?(:two_factor_required)
  end

  @doc "The install's configured default for `two_factor_required`."
  def configured_required? do
    case Keyword.fetch(options(), :required) do
      {:ok, value} -> truthy?(value)
      :error -> truthy?(System.get_env("ESCALATED_TWO_FACTOR_REQUIRED"))
    end
  end

  @doc "Whether `user` is staff without a confirmed enrolment while it is required."
  def must_enrol?(nil), do: false

  def must_enrol?(user) do
    required?() and Escalated.Permissions.agent?(user) and not enrolled?(user)
  end

  # ---- Enrolments -------------------------------------------------------------

  @doc "Whether the user has a confirmed enrolment, without loading its secrets."
  def enrolled?(user) do
    id = user_id(user)

    not is_nil(id) and
      repo().exists?(from(t in TwoFactor, where: t.user_id == ^id and t.is_enabled == true))
  end

  @doc "The user's confirmed enrolment, or nil."
  def confirmed_for(nil), do: nil

  def confirmed_for(user) do
    case user_id(user) do
      nil ->
        nil

      id ->
        from(t in TwoFactor,
          where: t.user_id == ^id and t.is_enabled == true,
          order_by: [desc: t.id],
          limit: 1
        )
        |> repo().one()
    end
  end

  @doc "The user's pending (set up, not yet confirmed) enrolment, or nil."
  def pending_for(user) do
    from(t in TwoFactor,
      where: t.user_id == ^user_id(user) and t.is_enabled == false and not is_nil(t.secret),
      order_by: [desc: t.id],
      limit: 1
    )
    |> repo().one()
  end

  @doc """
  Starts an enrolment: replaces any pending one with a new secret and eight
  recovery codes. Returns the `otpauth://` URI and the codes, the only time
  they leave the server in plain text, or `{:error, :already_enabled}`.
  """
  def setup(user) do
    if confirmed_for(user) do
      {:error, :already_enabled}
    else
      id = user_id(user)
      secret = NimbleTOTP.secret()
      encoded = Base.encode32(secret, padding: false)
      codes = generate_recovery_codes()

      repo().transaction(fn ->
        from(t in TwoFactor, where: t.user_id == ^id and t.is_enabled == false)
        |> repo().delete_all()

        repo().insert!(%TwoFactor{
          user_id: id,
          tenant_id: Escalated.Tenancy.current_id!(),
          method: "totp",
          secret: encoded,
          recovery_codes: codes,
          is_enabled: false
        })
      end)

      {:ok, %{qr_uri: otpauth_uri(secret, user), recovery_codes: codes}}
    end
  end

  @doc """
  Confirms the pending enrolment with a code from the authenticator app.
  Returns `{:ok, recovery_codes}`, `{:error, :no_pending}` or
  `{:error, :invalid_code}`.
  """
  def confirm(user, code) do
    case pending_for(user) do
      nil ->
        {:error, :no_pending}

      pending ->
        case verify_and_consume(pending, code) do
          {:ok, consumed} ->
            # Another setup may have replaced this one since it was read.
            if mark_confirmed(consumed),
              do: {:ok, consumed.recovery_codes || []},
              else: {:error, :no_pending}

          :error ->
            {:error, :invalid_code}
        end
    end
  end

  defp mark_confirmed(%TwoFactor{id: id}) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {count, _} =
      from(t in TwoFactor, where: t.id == ^id and t.is_enabled == false)
      |> repo().update_all(set: [is_enabled: true, verified_at: now, updated_at: now])

    count == 1
  end

  @doc "Removes every enrolment of the user with `user_id`. Returns how many."
  def remove(user_id) do
    {count, _} = from(t in TwoFactor, where: t.user_id == ^user_id) |> repo().delete_all()
    count
  end

  @doc """
  Removes the user's enrolments at their own request. A confirmed one is
  first handed to `check`, and nothing is removed unless that returns `:ok`.
  Returns `:ok` or what `check` returned. A `check` that refuses must not have
  written anything: only an exception rolls the transaction back.

  One transaction, so a code is not used up when the removal fails. An
  unfinished setup is deleted only while it is unfinished: when it was
  confirmed after it was read here, the next round asks for the code.
  """
  def remove_checked(user_id, check) when is_function(check, 1) do
    {:ok, result} =
      repo().transaction(fn ->
        query = from(t in TwoFactor, where: t.user_id == ^user_id, order_by: [desc: t.id])
        lock_rows(repo(), from(t in TwoFactor, where: t.user_id == ^user_id))
        remove_locked(query, check, 3)
      end)

    result
  end

  defp remove_locked(_query, _check, 0),
    do: raise("Two-factor authentication could not be disabled.")

  defp remove_locked(query, check, tries) do
    rows = repo().all(for_update(repo(), query))
    {confirmed, pending} = Enum.split_with(rows, &(&1.is_enabled == true))

    with :ok <- if(confirmed == [], do: :ok, else: check.(hd(confirmed))) do
      ids = Enum.map(confirmed, & &1.id)
      from(t in TwoFactor, where: t.id in ^ids) |> repo().delete_all()

      ids = Enum.map(pending, & &1.id)

      # The column allows NULL, which counts as unfinished.
      {count, _} =
        from(t in TwoFactor,
          where: t.id in ^ids and (t.is_enabled == false or is_nil(t.is_enabled))
        )
        |> repo().delete_all()

      if count == length(ids), do: :ok, else: remove_locked(query, check, tries - 1)
    end
  end

  # Holds the rows until the transaction ends, with a write that changes
  # nothing. SQLite has no row locks, and a transaction that reads before it
  # writes there fails instead of waiting for its turn.
  defp lock_rows(repo, query),
    do: repo.update_all(query, set: [method: dynamic([t], t.method)])

  # The locking read sees what others have committed, also on MySQL.
  defp for_update(repo, query) do
    if repo.__adapter__() in [Ecto.Adapters.Postgres, Ecto.Adapters.MyXQL],
      do: lock(query, "FOR UPDATE"),
      else: query
  end

  # ---- Verification -----------------------------------------------------------

  @doc """
  Checks a TOTP `code` against the enrolment, accepting one step of drift,
  and records the step it matched. A step at or before the last one accepted
  is refused. Returns `{:ok, updated}` or `:error`.
  """
  def verify_and_consume(%TwoFactor{secret: encoded} = two_factor, code)
      when is_binary(encoded) and is_binary(code) do
    code = String.replace(code, ~r/\s+/, "")

    with true <- Regex.match?(~r/\A\d{6}\z/, code),
         {:ok, secret} <- Base.decode32(String.upcase(encoded), padding: false),
         step when is_integer(step) <- matching_step(secret, code, two_factor.last_used_step) do
      # Only moves forward, so two requests racing with the same code cannot
      # both be accepted.
      last = two_factor.last_used_step

      query =
        if is_nil(last),
          do: from(t in TwoFactor, where: t.id == ^two_factor.id and is_nil(t.last_used_step)),
          else: from(t in TwoFactor, where: t.id == ^two_factor.id and t.last_used_step == ^last)

      case repo().update_all(query, set: [last_used_step: step]) do
        {1, _} -> {:ok, %{two_factor | last_used_step: step}}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  def verify_and_consume(_two_factor, _code), do: :error

  @doc """
  Uses a recovery code: `{:ok, updated}` (the code removed) or `:error`. The
  codes are read again under a lock, so of two requests with the same code one
  succeeds, and none does once the enrolment is gone.
  """
  def use_recovery_code(%TwoFactor{} = two_factor, code) when is_binary(code),
    do: consume_recovery_code(repo(), two_factor, code)

  def use_recovery_code(_two_factor, _code), do: :error

  defp consume_recovery_code(repo, %TwoFactor{id: id}, code) do
    {:ok, result} =
      repo.transaction(fn ->
        query = from(t in TwoFactor, where: t.id == ^id)
        lock_rows(repo, query)

        with %TwoFactor{} = current <- repo.one(for_update(repo, query)),
             {true, remaining} <- TwoFactor.use_recovery_code(current, code),
             {:ok, updated} <-
               current |> Ecto.Changeset.change(recovery_codes: remaining) |> repo.update() do
          {:ok, updated}
        else
          _ -> :error
        end
      end)

    result
  end

  # The time step within the drift window whose code matches, newer than
  # `last_used`; nil when none does.
  defp matching_step(secret, code, last_used) do
    now = div(System.os_time(:second), @period)

    Enum.find((now - @window)..(now + @window), fn step ->
      (is_nil(last_used) or step > last_used) and
        Plug.Crypto.secure_compare(
          NimbleTOTP.verification_code(secret, time: step * @period, period: @period),
          code
        )
    end)
  end

  @doc "The `otpauth://` URI an authenticator app reads from a QR code."
  def otpauth_uri(secret, user) do
    issuer = Keyword.get(options(), :issuer) || "Escalated"
    account = Map.get(user, :email) || to_string(user_id(user))
    NimbleTOTP.otpauth_uri("#{issuer}:#{account}", secret, issuer: issuer)
  end

  # ---- Kept for existing callers --------------------------------------------

  @doc """
  Creates a confirmed enrolment without a code (for hosts that enrol users
  themselves). The secret is on the returned struct.
  """
  def enable(repo, user_id, method \\ "totp") do
    repo = Escalated.Tenancy.scoped_repo(repo)

    attrs = %{
      user_id: user_id,
      method: method,
      secret: Base.encode32(NimbleTOTP.secret(), padding: false),
      recovery_codes: generate_recovery_codes(),
      is_enabled: true,
      verified_at: DateTime.utc_now() |> DateTime.truncate(:second)
    }

    %TwoFactor{}
    |> TwoFactor.changeset(attrs)
    |> repo.insert()
  end

  @doc "Find active 2FA config for a user."
  def find_by_user(repo, user_id) do
    repo = Escalated.Tenancy.scoped_repo(repo)

    repo.get_by(TwoFactor, user_id: user_id, is_enabled: true)
  end

  @doc "Verify a recovery code."
  def verify_recovery_code(repo, %TwoFactor{} = tf, code) do
    repo = Escalated.Tenancy.scoped_repo(repo)

    with :error <- consume_recovery_code(repo, tf, code), do: {:error, :invalid_code}
  end

  @doc "Disable 2FA for a user."
  def disable(repo, %TwoFactor{} = tf) do
    repo = Escalated.Tenancy.scoped_repo(repo)

    tf
    |> Ecto.Changeset.change(is_enabled: false, secret: nil, recovery_codes: nil)
    |> repo.update()
  end

  @doc "Regenerate recovery codes."
  def regenerate_recovery_codes(repo, %TwoFactor{} = tf) do
    repo = Escalated.Tenancy.scoped_repo(repo)

    codes = generate_recovery_codes()

    tf
    |> Ecto.Changeset.change(recovery_codes: codes)
    |> repo.update()
  end

  defp generate_recovery_codes do
    Enum.map(1..@recovery_code_count, fn _ ->
      a = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
      b = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
      "#{a}-#{b}"
    end)
  end

  defp options do
    case Escalated.config(:two_factor, []) do
      opts when is_list(opts) -> opts
      opts when is_map(opts) -> Map.to_list(opts)
      _ -> []
    end
  end

  defp user_id(user), do: Escalated.TicketAccess.user_id(user)

  defp truthy?(value), do: value in [true, 1, "1", "true", "TRUE", "True", "on", "yes"]

  defp repo, do: Escalated.Tenancy.scoped_repo(Escalated.repo())
end
