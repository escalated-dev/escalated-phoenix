defmodule Escalated.Mcp.Tools.ListCannedResponses do
  @moduledoc "list_canned_responses: the shared canned responses and the agent's own."
  use Escalated.Mcp.Tool

  alias Escalated.Mcp.TicketPresenter
  alias Escalated.Services.CannedResponseService

  @limit 50

  @impl true
  def name, do: "list_canned_responses"

  @impl true
  def title, do: "List canned responses"

  @impl true
  def description,
    do:
      "List the saved replies (canned responses) you can use, optionally matching a search " <>
        "term in the title or text. At most #{@limit} are returned."

  @impl true
  def properties do
    %{"search" => %{"type" => "string", "description" => "Words to match in the title or text."}}
  end

  @impl true
  def rules, do: [{"search", :string, max: 200}]

  @impl true
  def handle(arguments, ctx) do
    search = arguments |> Map.get("search", "") |> String.trim() |> String.downcase()

    responses =
      Escalated.repo()
      |> CannedResponseService.list_for_agent(ctx.user.id)
      |> Enum.filter(fn response ->
        search == "" or
          String.contains?(String.downcase(response.title || ""), search) or
          String.contains?(String.downcase(response.body || ""), search)
      end)
      |> Enum.sort_by(&{String.downcase(&1.title || ""), &1.id})
      |> Enum.take(@limit)
      |> Enum.map(fn response ->
        %{
          "id" => response.id,
          "title" => response.title,
          "body" => TicketPresenter.text(response.body)
        }
      end)

    %{"canned_responses" => responses, "count" => length(responses)}
  end
end
