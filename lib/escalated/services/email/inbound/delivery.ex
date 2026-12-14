defmodule Escalated.Services.Email.Inbound.Delivery do
  @moduledoc "Run a webhook delivery once per tenant, sender and Message-ID."
  alias Escalated.Schemas.InboundReceipt

  def once(message, route) do
    case String.trim(Map.get(message, :message_id) || "") do
      "" ->
        route.()

      id ->
        sender = String.downcase(String.trim(Map.get(message, :from_email) || ""))
        key = :crypto.hash(:sha256, [sender, 0, id]) |> Base.encode16(case: :lower)
        repo = Escalated.repo()
        repo.transaction(fn -> deliver(repo, key, route) end)
    end
  end

  defp deliver(repo, key, route) do
    # MySQL and PostgreSQL report different row counts for a conflict.
    # Compare the claim itself, under the same transaction as the ticket write.
    claim = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    repo.insert_all(InboundReceipt, [%{delivery_key: key, claim: claim}], on_conflict: :nothing)
    receipt = repo.get_by!(InboundReceipt, delivery_key: key)

    if receipt.claim == claim do
      case route.() do
        {:ok, result} ->
          receipt
          |> Ecto.Changeset.change(Map.take(result, [:outcome, :ticket_id, :reply_id, :reason]))
          |> repo.update!()

          result

        {:error, reason} ->
          repo.rollback(reason)
      end
    else
      receipt
      |> Map.take([:outcome, :ticket_id, :reply_id, :reason])
      |> Map.put(:pending_attachment_downloads, [])
    end
  end
end
