defmodule Escalated.Repo.Migrations.CreateAiConnections do
  @moduledoc """
  AI assist provider connections (docs/ai-assist.md). An admin adds one or
  more; the API key is stored encrypted (`Escalated.Types.EncryptedString`)
  and never sent to the browser.

  A new table, so existing installs are unaffected: nothing reads it while AI
  assist is off.
  """
  use Ecto.Migration
  @prefix Application.compile_env(:escalated, :table_prefix, "escalated_")

  def change do
    create table(@prefix <> "ai_connections") do
      add :tenant_id, :string, tenant_options()
      add :name, :string, size: 100, null: false
      add :driver, :string, size: 32, null: false
      add :base_url, :string, size: 500, null: false
      # Encrypted, so longer than any provider key.
      add :api_key, :text
      add :model, :string, size: 200, null: false
      add :is_active, :boolean, null: false, default: true
      timestamps(type: :utc_datetime)
    end

    create index(@prefix <> "ai_connections", [:tenant_id], name: index_name("tenant"))
  end

  defp tenant_options do
    opts = [size: 128, null: false, default: ""]

    if repo().__adapter__() == Ecto.Adapters.MyXQL,
      do: Keyword.put(opts, :collation, "utf8mb4_bin"),
      else: opts
  end

  # Bounded names also work with a custom prefix and PostgreSQL's 63-byte cap.
  defp index_name(purpose) do
    hash =
      :crypto.hash(:sha256, @prefix <> "ai_connections:" <> purpose)
      |> Base.encode16(case: :lower)

    "escalated_aiconn_" <> binary_part(hash, 0, 24)
  end
end
