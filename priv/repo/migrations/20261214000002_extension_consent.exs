defmodule Escalated.Repo.Migrations.ExtensionConsent do
  use Ecto.Migration
  @prefix Application.compile_env(:escalated, :table_prefix, "escalated_")
  @user_key Application.compile_env(:escalated, :user_key_type, :integer)

  def change do
    alter table(@prefix <> "api_tokens") do
      add :extension_id, :string, size: 32
    end

    name = @prefix <> "extension_codes"

    create table(name) do
      add :tenant_id, :string, tenant_options()
      add :digest, :string, size: 64, null: false
      add :user_id, @user_key, null: false
      add :extension_id, :string, size: 32, null: false
      add :redirect_uri, :string, null: false
      add :challenge, :string, size: 43, null: false
      add :client_name, :string, null: false
      add :expires_at, :utc_datetime, null: false
      add :used, :boolean, null: false, default: false
      add :issued_token_id, :bigint
    end

    suffix = :crypto.hash(:sha256, name) |> Base.encode16(case: :lower) |> binary_part(0, 24)
    create unique_index(name, [:tenant_id, :digest], name: "extension_digest_" <> suffix)
    create index(name, [:expires_at], name: "extension_expiry_" <> suffix)
  end

  defp tenant_options do
    opts = [size: 128, null: false, default: ""]

    if repo().__adapter__() == Ecto.Adapters.MyXQL,
      do: Keyword.put(opts, :collation, "utf8mb4_bin"),
      else: opts
  end
end
