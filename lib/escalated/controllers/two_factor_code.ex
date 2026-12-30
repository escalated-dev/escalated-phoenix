defmodule Escalated.Controllers.TwoFactorCode do
  @moduledoc """
  Checks a submitted `code` or `recovery_code` and uses it up. Shared by the
  challenge and by turning two-factor off.
  """
  require Logger

  alias Escalated.Services.TwoFactorService

  @doc "The code in `params` as `{field, value}`, or nil without a usable one."
  def submitted(params) do
    recovery = present(params["recovery_code"], 64)
    code = present(params["code"], 16)

    cond do
      recovery -> {"recovery_code", recovery}
      code -> {"code", code}
      true -> nil
    end
  end

  @doc """
  Checks what `submitted/1` returned: `:ok`, or `{:error, errors}` with the
  message on the field that was sent. A refused code is logged as `refused`,
  without the code.
  """
  def check(_two_factor, nil, _refused),
    do: {:error, %{"code" => "Enter the code from your authenticator app."}}

  def check(two_factor, {field, value}, refused) do
    case use_up(two_factor, field, value) do
      {:ok, _} ->
        :ok

      :error ->
        Logger.notice("Escalated: #{refused} for user #{inspect(two_factor.user_id)}")
        {:error, %{field => message(field)}}
    end
  end

  defp use_up(two_factor, "recovery_code", value),
    do: TwoFactorService.use_recovery_code(two_factor, value)

  defp use_up(two_factor, "code", value),
    do: TwoFactorService.verify_and_consume(two_factor, value)

  defp message("recovery_code"), do: "That recovery code is not valid."

  defp message("code"),
    do: "That code is not valid. If you have just used it, wait for the next one."

  defp present(value, max) when is_binary(value) and byte_size(value) <= max do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_, _), do: nil
end
