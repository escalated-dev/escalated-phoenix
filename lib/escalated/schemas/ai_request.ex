defmodule Escalated.Schemas.AiRequest do
  @moduledoc """
  One AI assist request, for the admin usage table (docs/ai-assist.md).
  `prompt` and `response` are filled only while `ai_log_content` is on, and
  are stored encrypted.
  """
  use Ecto.Schema

  alias Escalated.Types.EncryptedString

  @user_id_type Application.compile_env(:escalated, :user_key_type, :integer)

  schema "#{Application.compile_env(:escalated, :table_prefix, "escalated_")}ai_requests" do
    field :tenant_id, :string, default: ""
    field :user_id, @user_id_type
    field :ticket_id, :integer
    field :ai_connection_id, :integer
    field :feature, :string
    field :model, :string
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :duration_ms, :integer
    field :status, :string
    field :error, :string
    field :prompt, EncryptedString, redact: true
    field :response, EncryptedString, redact: true

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}
end
