defmodule Escalated.Repo.Migrations.CreateInboundReceipts do
  use Ecto.Migration
  @prefix Application.compile_env(:escalated, :table_prefix, "escalated_")

  def change do
    table_name = @prefix <> "inbound_receipts"

    create table(table_name) do
      add :tenant_id, :string, tenant_options()
      add :delivery_key, :string, size: 64, null: false
      add :claim, :string, size: 32, null: false
      add :outcome, :string, size: 32
      add :ticket_id, :bigint
      add :reply_id, :bigint
      add :reason, :string, size: 64
    end

    hash = :crypto.hash(:sha256, table_name) |> Base.encode16(case: :lower)

    create unique_index(table_name, [:tenant_id, :delivery_key],
             name: "escalated_delivery_" <> binary_part(hash, 0, 24)
           )
  end

  defp tenant_options do
    opts = [size: 128, null: false, default: ""]

    if repo().__adapter__() == Ecto.Adapters.MyXQL,
      do: Keyword.put(opts, :collation, "utf8mb4_bin"),
      else: opts
  end
end
