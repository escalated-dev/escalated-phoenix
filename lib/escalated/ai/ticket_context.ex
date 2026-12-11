defmodule Escalated.Ai.TicketContext do
  @moduledoc """
  The ticket text an AI assist prompt carries (docs/ai-assist.md).

  Subject, status, priority, department, requester name (email only when the
  admin allows it), the public conversation oldest first, internal notes only
  when the admin allows them, and for Suggest reply up to three matching
  published knowledge base articles. The oldest messages are dropped first to
  stay under `config :escalated, ai: [max_context_characters: 24_000]`.
  """
  import Ecto.Query

  alias Escalated.Ai.Settings
  alias Escalated.Rendering.UserDirectory
  alias Escalated.Schemas.{Article, Department, Reply, Ticket}
  alias Escalated.Serializers.TicketSerializer
  alias Escalated.Services.GeneralSettings

  @max_articles 3
  @article_characters 1500
  @contact_types ["contact", "Contact", "Elixir.Escalated.Schemas.Contact"]

  @doc "The context for `ticket`; `with_knowledge_base` adds matching articles."
  def build(%Ticket{} = ticket, settings, with_knowledge_base \\ false) do
    limit = max(2000, Settings.config(:max_context_characters))
    %{requester_name: name, requester_email: email} = TicketSerializer.computed_fields(ticket)
    name = name || ticket.guest_name || "Customer"

    header = header(ticket, name, email, settings)
    articles = if with_knowledge_base, do: articles(ticket, settings), else: ""
    budget = limit - String.length(header) - String.length(articles)

    {messages, dropped} = fit(messages(ticket, name, settings), budget, 0)

    conversation =
      "Conversation, oldest first:\n" <>
        if(dropped > 0, do: "(#{dropped} earlier message(s) left out for length.)\n", else: "") <>
        if(messages == [], do: "(no messages)\n", else: Enum.join(messages, "\n"))

    String.trim(
      header <> "\n" <> conversation <> if(articles != "", do: "\n" <> articles, else: "")
    )
  end

  # Drop the oldest messages until the rest fit; the newest one always stays,
  # cut down if it alone is too long.
  defp fit([_, _ | _] = messages, budget, dropped) do
    if length_of(messages) > budget,
      do: fit(tl(messages), budget, dropped + 1),
      else: {messages, dropped}
  end

  defp fit([only], budget, dropped) do
    if length_of([only]) > budget,
      do: {[cut(only, max(500, budget), " [cut]")], dropped},
      else: {[only], dropped}
  end

  defp fit([], _budget, dropped), do: {[], dropped}

  defp length_of(messages),
    do: Enum.reduce(messages, 0, &(String.length(&1) + &2)) + length(messages)

  defp header(ticket, name, email, settings) do
    lines = [
      "Subject: " <> plain(ticket.subject || ""),
      "Status: " <> value(ticket.status),
      "Priority: " <> value(ticket.priority),
      "Department: " <> department(ticket),
      "Customer: " <> plain(name)
    ]

    lines =
      if settings["ai_include_customer_email"] and is_binary(email) and email != "",
        do: lines ++ ["Customer email: " <> email],
        else: lines

    Enum.join(lines, "\n") <> "\n"
  end

  defp department(%Ticket{department_id: nil}), do: "none"

  defp department(%Ticket{department_id: id}) do
    case Escalated.repo().get(Department, id) do
      %Department{name: name} when is_binary(name) -> name
      _ -> "none"
    end
  end

  defp messages(ticket, name, settings) do
    notes? = settings["ai_include_internal_notes"] == true

    replies =
      from(r in Reply,
        where: r.ticket_id == ^ticket.id,
        order_by: [asc: r.inserted_at, asc: r.id]
      )
      |> then(&if notes?, do: &1, else: where(&1, [r], r.is_internal == false))
      |> Escalated.repo().all()

    directory = replies |> Enum.map(& &1.author_id) |> UserDirectory.lookup()

    opening =
      if String.trim(ticket.description || "") != "",
        do: [{ticket.inserted_at, "Customer (" <> plain(name) <> ")", ticket.description}],
        else: []

    entries =
      opening ++
        Enum.map(replies, &{&1.inserted_at, author(ticket, &1, name, directory), &1.body || ""})

    Enum.flat_map(entries, fn {at, who, body} ->
      case plain(body) do
        "" -> []
        text -> ["[#{when_text(at)}] #{who}:\n#{text}\n"]
      end
    end)
  end

  defp author(ticket, reply, requester_name, directory) do
    customer? = customer_side?(ticket, reply)

    name =
      UserDirectory.name(directory, reply.author_id) ||
        cond do
          customer? -> requester_name
          reply.author_id -> "Agent"
          true -> "System"
        end

    cond do
      reply.is_internal ->
        "Internal note by agent (" <> plain(name) <> "), not visible to the customer"

      reply.is_system and is_nil(reply.author_id) ->
        "System"

      customer? ->
        "Customer (" <> plain(name) <> ")"

      true ->
        "Agent (" <> plain(name) <> ")"
    end
  end

  # A reply with no author is the requester's own (a guest, email), unless
  # Escalated wrote it; a host user who is the requester is the customer too.
  defp customer_side?(_ticket, %Reply{is_system: true}), do: false
  defp customer_side?(_ticket, %Reply{author_id: nil}), do: true

  defp customer_side?(ticket, reply) do
    ticket.requester_type not in @contact_types and not is_nil(ticket.requester_id) and
      to_string(ticket.requester_id) == to_string(reply.author_id)
  end

  defp articles(ticket, settings) do
    if settings["ai_knowledge_base"] == true and
         GeneralSettings.all()["knowledge_base_enabled"] == true do
      words = words(ticket.subject || "")
      if words == [], do: "", else: format_articles(find_articles(words))
    else
      ""
    end
  end

  # The longest five distinct words of four letters or more in the subject.
  defp words(subject) do
    ~r/[^\p{L}\p{N}]+/u
    |> Regex.split(String.downcase(subject))
    |> Enum.filter(&(String.length(&1) >= 4))
    |> Enum.uniq()
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.take(5)
  end

  defp find_articles([first | _] = words) do
    matches =
      Enum.reduce(words, dynamic(false), fn word, acc ->
        pattern = Article.like_pattern(word)

        dynamic(
          [a],
          ^acc or fragment("LOWER(?) LIKE ? ESCAPE '!'", a.title, ^pattern) or
            fragment("LOWER(?) LIKE ? ESCAPE '!'", a.body, ^pattern)
        )
      end)

    Article
    |> Article.published()
    |> where(^matches)
    |> Article.order_by_title_match(first)
    |> order_by([a], desc: a.updated_at, desc: a.id)
    |> limit(@max_articles)
    |> Escalated.repo().all()
  end

  defp format_articles([]), do: ""

  defp format_articles(articles) do
    base =
      case Escalated.config(:app_url) do
        url when is_binary(url) -> String.trim_trailing(url, "/")
        _ -> ""
      end

    prefix = String.trim_trailing(Escalated.config(:route_prefix, "/support"), "/")

    Enum.reduce(articles, "Knowledge base articles that may help:\n", fn article, text ->
      text <>
        "\nTitle: " <>
        plain(article.title || "") <>
        "\nLink: #{base}#{prefix}/kb/#{article.slug}\n" <>
        cut(plain(article.body || ""), @article_characters, " [cut]") <> "\n"
    end)
  end

  defp when_text(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M")
  defp when_text(%NaiveDateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M")
  defp when_text(_), do: ""

  defp value(nil), do: "none"
  defp value(value), do: value |> to_string() |> String.replace("_", " ")

  @doc false
  def cut(text, max, ending) do
    if String.length(text) <= max,
      do: text,
      else: (text |> String.slice(0, max) |> String.trim_trailing()) <> ending
  end

  @doc """
  HTML to plain text: block ends become line breaks, tags go, entities are
  decoded, runs of blank lines collapse.
  """
  def plain(nil), do: ""

  def plain(html) when is_binary(html) do
    html
    |> then(&Regex.replace(~r/<\s*br\s*\/?>/i, &1, "\n"))
    |> then(&Regex.replace(~r/<\/\s*(p|div|li|h[1-6]|blockquote|tr)\s*>/i, &1, "\n"))
    |> then(&Regex.replace(~r/<[^>]*>/, &1, ""))
    |> decode_entities()
    |> then(&Regex.replace(~r/[ \t]+/u, &1, " "))
    |> then(&Regex.replace(~r/ *\n */u, &1, "\n"))
    |> then(&Regex.replace(~r/\n{3,}/u, &1, "\n\n"))
    |> String.trim()
  end

  @entities %{
    "amp" => "&",
    "lt" => "<",
    "gt" => ">",
    "quot" => "\"",
    "apos" => "'",
    "nbsp" => " "
  }

  defp decode_entities(text) do
    Regex.replace(~r/&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]+);/, text, fn whole, entity ->
      case entity do
        "#x" <> hex -> codepoint(Integer.parse(hex, 16), whole)
        "#X" <> hex -> codepoint(Integer.parse(hex, 16), whole)
        "#" <> dec -> codepoint(Integer.parse(dec), whole)
        name -> Map.get(@entities, name, whole)
      end
    end)
  end

  defp codepoint({n, ""}, _whole) when n in 1..0x10FFFF and n not in 0xD800..0xDFFF,
    do: <<n::utf8>>

  defp codepoint(_parsed, whole), do: whole
end
