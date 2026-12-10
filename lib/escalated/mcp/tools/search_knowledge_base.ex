defmodule Escalated.Mcp.Tools.SearchKnowledgeBase do
  @moduledoc """
  search_knowledge_base: published articles, found the way the agent panel's
  knowledge search finds them.
  """
  use Escalated.Mcp.Tool

  import Ecto.Query

  alias Escalated.Mcp.TicketPresenter
  alias Escalated.Schemas.Article
  alias Escalated.Services.GeneralSettings

  @default_limit 5
  @max_limit 10
  @excerpt 300

  @impl true
  def name, do: "search_knowledge_base"

  @impl true
  def title, do: "Search the knowledge base"

  @impl true
  def description,
    do:
      "Search published knowledge base articles. Returns each match's title, public URL " <>
        "(when the help center is public) and a short excerpt."

  @impl true
  def properties do
    %{
      "query" => %{"type" => "string", "minLength" => 2, "description" => "Words to search for."},
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => @max_limit,
        "description" =>
          "How many articles to return (default #{@default_limit}, at most #{@max_limit})."
      }
    }
  end

  @impl true
  def required, do: ["query"]

  @impl true
  def rules do
    [
      {"query", :string, required: true, min: 2, max: 200},
      {"limit", :integer, min: 1, max: @max_limit}
    ]
  end

  @impl true
  def permissions_for(_arguments), do: ["kb.view"]

  @impl true
  def handle(arguments, ctx) do
    unless GeneralSettings.all()["knowledge_base_enabled"] == true do
      error!("The knowledge base is turned off on this help desk.")
    end

    term = String.trim(arguments["query"])

    articles =
      Article
      |> Article.published()
      |> Article.search(term)
      |> Article.order_by_title_match(term)
      |> order_by([a], desc: a.updated_at, desc: a.id)
      |> limit(^Map.get(arguments, "limit", @default_limit))
      |> Escalated.repo().all()
      |> Enum.map(fn article ->
        %{
          "id" => article.id,
          "title" => article.title,
          "url" =>
            Map.get(ctx, :base_url, "") <>
              Escalated.Controllers.TicketDesk.prefix() <> "/kb/" <> article.slug,
          "excerpt" => excerpt(article.body)
        }
      end)

    %{"articles" => articles, "count" => length(articles)}
  end

  defp excerpt(body) do
    text = body |> TicketPresenter.text() |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(text) > @excerpt,
      do: (text |> String.slice(0, @excerpt) |> String.trim_trailing()) <> "...",
      else: text
  end
end
