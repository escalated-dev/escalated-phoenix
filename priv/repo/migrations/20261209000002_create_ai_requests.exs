defmodule Escalated.Repo.Migrations.CreateAiRequests do
  @moduledoc """
  The AI assist usage log (docs/ai-assist.md): one row per request an agent
  makes. Metadata only unless the admin turns on `ai_log_content`; then the
  prompt and the answer are stored encrypted. No foreign keys: a row outlives
  the ticket, the connection and the user it names.

  A new table, so existing installs are unaffected.
  """
  use Ecto.Migration
  @prefix Application.compile_env(:escalated, :table_prefix, "escalated_")
  @user_id_type Application.compile_env(:escalated, :user_key_type, :integer)

  def change do
    create table(@prefix <> "ai_requests") do
      add :tenant_id, :string, tenant_options()
      add :user_id, @user_id_type
      add :ticket_id, :bigint
      add :ai_connection_id, :bigint
      add :feature, :string, size: 32, null: false
      add :model, :string, size: 200
      add :input_tokens, :integer
      add :output_tokens, :integer
      add :duration_ms, :integer
      add :status, :string, size: 16, null: false
      add :error, :string, size: 500
      # Encrypted; a long prompt can pass TEXT's 64 KB on MySQL.
      add :prompt, long_text()
      add :response, long_text()
      timestamps(type: :utc_datetime)
    end

    create index(@prefix <> "ai_requests", [:tenant_id], name: index_name("tenant"))
    create index(@prefix <> "ai_requests", [:inserted_at], name: index_name("created"))
  end

  defp long_text do
    if repo().__adapter__() == Ecto.Adapters.MyXQL, do: :longtext, else: :text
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
      :crypto.hash(:sha256, @prefix <> "ai_requests:" <> purpose)
      |> Base.encode16(case: :lower)

    "escalated_aireq_" <> binary_part(hash, 0, 24)
  end
end
