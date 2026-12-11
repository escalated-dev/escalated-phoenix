defmodule Escalated.Services.Email.QuotedReply do
  @moduledoc """
  Cuts the quoted history off an emailed reply, so only the new text is saved
  on the ticket. A port of escalated-laravel's `Mail\\QuotedReply`.

  The cut is made at the earliest of:

   1. the marker line every notification carries while agent replies or
      requester stripping are on: `##- Reply above this line -##` (any line
      between `##-` and `-##` counts, so other wordings work too);
   2. a `-----Original Message-----` line (Outlook desktop, Lotus);
   3. an `On <date>, <name> wrote:` line (Gmail, Apple Mail, Thunderbird),
      also when a client wraps it over two or three lines or quotes it with
      `>`;
   4. an Outlook header block: a `From:` line followed within four lines by
      `Sent:` or `Date:`, together with the `____` rule above it.

  Lines 2 to 4 are also matched in German, French, Spanish, Dutch and
  Italian. Text above the cut is kept as written. If nothing is left above
  the cut (someone replied below the quote), the body is kept whole by
  default rather than losing what they wrote.

  HTML bodies are cut at the first quote container Gmail, Apple Mail or
  Outlook writes (`gmail_quote`, `blockquote type=cite`, `divRplyFwdMsg` /
  `appendonsend`, the Outlook border-top header div) or the first text
  matching the lines above. The markup above the cut is kept as written and
  any element still open there is closed.

  Agent replies pass `keep_whole_if_empty: false`, so a reply with nothing
  above the quote comes back empty and is rejected instead of posting the
  quoted notification back to the customer.
  """

  @marker_text "Reply above this line"

  @original_message ~r/\A[\s>]*-{2,}\s*(Original Message|Ursprüngliche Nachricht|Message d'origine|Mensaje original|Oorspronkelijk bericht|Messaggio originale)\s*-{2,}\s*\z/iu
  @wrote ~r/\A[\s>]*(On|Am|Le|El|Op|Il)\s.+(wrote|schrieb|a écrit|escribió|schreef|ha scritto)\s*:\s*\z/iu
  @wrote_start ~r/\A[\s>]*(On|Am|Le|El|Op|Il)\s.+/iu
  @wrote_end ~r/(wrote|schrieb|a écrit|escribió|schreef|ha scritto)\s*:\s*\z/iu
  @header_from ~r/\A[\s>]*\*?(From|Von|De|Van|Da)\s*:\*?\s*\S/iu
  @header_sent ~r/\A[\s>]*\*?(Sent|Date|Gesendet|Datum|Envoyé|Enviado|Fecha|Verzonden|Inviato|Data)\s*:\*?\s*\S/iu
  @rule ~r/\A[\s>]*_{8,}\s*\z/
  @line_break ~r/\r\n|\r|\n/

  @void_tags ~w(area base br col embed hr img input link meta param source track wbr)
  @raw_text_tags ~w(script style)

  @doc "The marker line put at the top of notifications."
  @spec marker_line() :: String.t()
  def marker_line, do: "##- #{@marker_text} -##"

  @doc """
  Whether a line is a reply marker: anything between `##-` and `-##`,
  possibly quoted with `>` by the replying client.
  """
  @spec marker?(String.t()) :: boolean()
  def marker?(line),
    do: Regex.match?(~r/\A[\s>\x{FEFF}\x{200B}]*##-.*-##\s*\z/u, line)

  @doc "Cut quoted history from a plain-text body."
  @spec strip_text(String.t(), boolean()) :: String.t()
  def strip_text(text, keep_whole_if_empty \\ true) when is_binary(text) do
    lines = String.split(text, @line_break)

    case cut_line(lines) do
      nil ->
        text

      cut ->
        kept = lines |> Enum.take(cut) |> Enum.join("\n") |> String.trim_trailing()

        cond do
          String.trim(kept) != "" -> kept
          keep_whole_if_empty -> text
          true -> ""
        end
    end
  end

  @doc "Cut quoted history from an HTML body."
  @spec strip_html(String.t(), boolean()) :: String.t()
  def strip_html(html, keep_whole_if_empty \\ true) when is_binary(html) do
    if String.trim(html) == "" do
      html
    else
      case cut_html(html) do
        nil ->
          html

        kept ->
          cond do
            visible_text(kept) != "" -> kept
            keep_whole_if_empty -> html
            true -> ""
          end
      end
    end
  end

  @doc "The text of an HTML fragment: tags removed, entities decoded, trimmed."
  @spec visible_text(String.t()) :: String.t()
  def visible_text(html), do: html |> plain_text() |> String.trim()

  @doc "An HTML fragment with its tags removed and entities decoded."
  @spec plain_text(String.t()) :: String.t()
  def plain_text(html), do: html |> String.replace(~r/<[^>]*>/, "") |> decode_entities()

  # ---------- plain text ----------

  defp cut_line(lines) do
    indexed = Enum.with_index(lines)
    count = length(lines)
    tuple = List.to_tuple(lines)

    Enum.find_value(indexed, fn {line, i} -> cut_at(line, i, tuple, count) end)
  end

  defp cut_at(line, i, lines, count) do
    cond do
      marker?(line) or Regex.match?(@original_message, line) ->
        include_rule_above(lines, i)

      Regex.match?(@wrote, line) ->
        i

      # Gmail wraps a long attribution: "On ..., Name <" / "address> wrote:".
      Regex.match?(@wrote_start, line) and wrapped_wrote?(lines, i, count) ->
        i

      Regex.match?(@header_from, line) and header_block?(lines, i, count) ->
        include_rule_above(lines, i)

      true ->
        nil
    end
  end

  defp wrapped_wrote?(lines, i, count) do
    (i + 1)..min(i + 2, count - 1)//1
    |> Enum.reduce_while(false, fn j, _ ->
      next = elem(lines, j)

      cond do
        String.trim(next) == "" -> {:halt, false}
        Regex.match?(@wrote_end, next) -> {:halt, true}
        true -> {:cont, false}
      end
    end)
  end

  defp header_block?(lines, i, count) do
    Enum.any?((i + 1)..min(i + 4, count - 1)//1, &Regex.match?(@header_sent, elem(lines, &1)))
  end

  # Move a cut up to an Outlook "________" rule just above it, skipping blank
  # lines between them.
  defp include_rule_above(lines, index) do
    (index - 1)..0//-1
    |> Enum.find(&(String.trim(elem(lines, &1)) != ""))
    |> case do
      nil -> index
      k -> if Regex.match?(@rule, elem(lines, k)), do: k, else: index
    end
  end

  # ---------- HTML ----------

  # Returns the markup before the first quote (open elements closed), or nil
  # when no quote is found.
  defp cut_html(html) do
    tokens = html |> tokenize() |> body_scope()

    case find_quote(tokens, [], []) do
      nil -> nil
      {kept, open} -> IO.iodata_to_binary([Enum.reverse(kept) | Enum.map(open, &"</#{&1}>")])
    end
  end

  # A full document (Outlook, Apple Mail): work inside its <body>.
  defp body_scope(tokens) do
    case Enum.split_while(tokens, &(not match?({:start, "body", _, _}, &1))) do
      {all, []} ->
        all

      {_head, [_body | rest]} ->
        Enum.take_while(rest, &(not match?({:end, "body", _}, &1)))
    end
  end

  defp find_quote([], _kept, _open), do: nil

  defp find_quote([token | rest], kept, open) do
    if quote_start?(token, open) do
      {kept, open}
    else
      find_quote(rest, [raw(token) | kept], track(token, open))
    end
  end

  defp quote_start?({:start, _tag, _raw, _attrs} = element, _open), do: quote_container?(element)

  defp quote_start?({:text, _text}, [current | _]) when current in @raw_text_tags, do: false

  defp quote_start?({:text, text}, _open) do
    text
    |> decode_entities()
    |> String.split(@line_break)
    |> Enum.any?(
      &(marker?(&1) or Regex.match?(@original_message, &1) or Regex.match?(@wrote, &1))
    )
  end

  defp quote_start?(_token, _open), do: false

  defp quote_container?({:start, tag, _raw, attrs}) do
    class = " " <> String.downcase(Map.get(attrs, "class", "")) <> " "
    id = String.downcase(Map.get(attrs, "id", ""))
    style = attrs |> Map.get("style", "") |> String.replace(~r/\s+/, "") |> String.downcase()

    # Gmail; Apple Mail and Thunderbird; Thunderbird's attribution; Outlook on
    # the web and new Outlook; Outlook desktop's header block.
    String.contains?(class, " gmail_quote ") or
      (tag == "blockquote" and String.downcase(Map.get(attrs, "type", "")) == "cite") or
      String.contains?(class, " moz-cite-prefix ") or
      id in ["divrplyfwdmsg", "appendonsend"] or
      String.contains?(class, " outlookmessageheader ") or
      (tag == "div" and String.contains?(style, "border:none;border-top:solid"))
  end

  defp track({:start, tag, raw, _attrs}, open) do
    if tag in @void_tags or String.ends_with?(raw, "/>"), do: open, else: [tag | open]
  end

  defp track({:end, tag, _raw}, open) do
    case Enum.find_index(open, &(&1 == tag)) do
      nil -> open
      index -> Enum.drop(open, index + 1)
    end
  end

  defp track(_token, open), do: open

  defp raw({:start, _tag, raw, _attrs}), do: raw
  defp raw({:end, _tag, raw}), do: raw
  defp raw({:text, text}), do: text
  defp raw({:other, raw}), do: raw

  defp tokenize(html) do
    ~r/<!--.*?-->|<![^>]*>|<\?[^>]*>|<\/?[A-Za-z][^>]*>|[^<]+|</s
    |> Regex.scan(html)
    |> Enum.map(fn [token] -> classify(token) end)
  end

  defp classify("<!" <> _ = token), do: {:other, token}
  defp classify("<?" <> _ = token), do: {:other, token}

  defp classify("</" <> rest = token) do
    case Regex.run(~r/\A([A-Za-z][A-Za-z0-9:-]*)/, rest) do
      [_, tag] -> {:end, String.downcase(tag), token}
      _ -> {:text, token}
    end
  end

  defp classify("<" <> rest = token) do
    case Regex.run(~r/\A([A-Za-z][A-Za-z0-9:-]*)(.*)\z/s, rest) do
      [_, tag, attrs] -> {:start, String.downcase(tag), token, attributes(attrs)}
      _ -> {:text, token}
    end
  end

  defp classify(token), do: {:text, token}

  defp attributes(text) do
    ~r/([^\s="'\/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/
    |> Regex.scan(text)
    |> Enum.reduce(%{}, fn match, acc ->
      [_, name | values] = match
      value = values |> Enum.find("", &(&1 != "")) |> decode_entities()
      Map.put_new(acc, String.downcase(name), value)
    end)
  end

  @named_entities %{
    "amp" => "&",
    "lt" => "<",
    "gt" => ">",
    "quot" => "\"",
    "apos" => "'",
    "nbsp" => " "
  }

  defp decode_entities(text) do
    Regex.replace(~r/&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z]+);/, text, fn whole, entity ->
      case entity do
        "#x" <> hex -> codepoint(hex, 16, whole)
        "#X" <> hex -> codepoint(hex, 16, whole)
        "#" <> dec -> codepoint(dec, 10, whole)
        name -> Map.get(@named_entities, String.downcase(name), whole)
      end
    end)
  end

  defp codepoint(digits, base, whole) do
    case Integer.parse(digits, base) do
      {n, ""} when n in 1..0x10FFFF and n not in 0xD800..0xDFFF -> <<n::utf8>>
      _ -> whole
    end
  end
end
