defmodule Escalated.Schemas.ExtensionCode do
  @moduledoc false
  use Ecto.Schema
  @user_key Application.compile_env(:escalated, :user_key_type, :integer)
  schema "#{Application.compile_env(:escalated, :table_prefix, "escalated_")}extension_codes" do
    field :tenant_id, :string, default: ""
    field :digest, :string, redact: true
    field :user_id, @user_key
    field :extension_id, :string
    field :redirect_uri, :string
    field :challenge, :string
    field :client_name, :string
    field :expires_at, :utc_datetime
    field :used, :boolean, default: false
    field :issued_token_id, :integer
  end
end
