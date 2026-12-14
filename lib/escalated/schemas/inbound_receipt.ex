defmodule Escalated.Schemas.InboundReceipt do
  @moduledoc false
  use Ecto.Schema

  schema "#{Application.compile_env(:escalated, :table_prefix, "escalated_")}inbound_receipts" do
    field :tenant_id, :string, default: ""
    field :delivery_key, :string
    field :claim, :string

    field :outcome, Ecto.Enum,
      values: [:created_new, :replied_to_existing, :ignored, :rejected, :skipped]

    field :ticket_id, :integer
    field :reply_id, :integer
    field :reason, :string
  end
end
