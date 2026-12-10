defmodule Escalated.Repo.Migrations.AddApiTokenKind do
  @moduledoc """
  The kind of an API token (`Escalated.Schemas.ApiToken`), as escalated-laravel's
  `api_tokens.kind`. Tokens an agent makes on the "Connect an AI assistant"
  page are kind `mcp` and work only on the MCP endpoint (docs/mcp.md); every
  existing token keeps a null kind and behaves exactly as before.

  Additive: one nullable column, the same on SQLite, PostgreSQL and MySQL.
  """
  use Ecto.Migration
  @prefix Application.compile_env(:escalated, :table_prefix, "escalated_")

  def change do
    alter table(@prefix <> "api_tokens") do
      add :kind, :string, size: 32
    end
  end
end
