defmodule Escalated.Schemas.AiConnection do
  @moduledoc """
  An AI assist provider connection (docs/ai-assist.md): a provider account and
  a model.

  `api_key` is stored encrypted (`Escalated.Types.EncryptedString`), redacted
  from `inspect/1` and never sent to a page: the admin page learns only whether
  one is set (`to_admin_map/1`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias Escalated.Types.EncryptedString

  @drivers ~w(openai_compatible anthropic)

  schema "#{Application.compile_env(:escalated, :table_prefix, "escalated_")}ai_connections" do
    field :tenant_id, :string, default: ""
    field :name, :string
    field :driver, :string
    field :base_url, :string
    field :api_key, EncryptedString, redact: true
    field :model, :string
    field :is_active, :boolean, default: true

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "The drivers AI assist supports."
  def drivers, do: @drivers

  @doc false
  def changeset(connection, attrs) do
    connection
    |> cast(attrs, [:name, :driver, :base_url, :model, :is_active])
    |> validate_required([:name, :driver, :base_url, :model])
    |> validate_inclusion(:driver, @drivers)
  end

  @doc "Whether a key is saved."
  def api_key?(%__MODULE__{api_key: key}), do: is_binary(key) and key != ""

  @doc "The shape the admin page receives. Never the key."
  def to_admin_map(%__MODULE__{} = connection) do
    %{
      id: connection.id,
      name: connection.name,
      driver: connection.driver,
      base_url: connection.base_url,
      model: connection.model,
      is_active: connection.is_active == true,
      api_key_set: api_key?(connection)
    }
  end
end
