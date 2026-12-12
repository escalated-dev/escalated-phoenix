defmodule Escalated.Services.Email.SenderAuthentication do
  @moduledoc """
  Sender-authentication results for an inbound message, and the rule an
  agent's emailed reply must pass.

  Parsers fill `Escalated.Services.Email.Inbound.Message`'s `:authentication`
  with the map these helpers build:

      %{
        source: "ses" | "authentication-results",
        authserv_id: "mx.example.com" | nil,   # header source only
        spf: "pass" | "fail" | "softfail" | ... | nil,
        spf_domain: "bounce.example.com" | nil, # smtp.mailfrom domain
        dkim: "pass" | "fail" | ... | nil,
        dkim_domains: ["example.com"],          # d= of passing signatures
        dmarc: "pass" | "fail" | ... | nil,
        dmarc_domain: "example.com" | nil       # header.from
      }

  Which results count (`evaluate/3`): SES verdicts always; an
  Authentication-Results header only when its authserv-id is on the
  configured trusted list, so with no list set, header results never pass.

  The rule: DMARC passes, or SPF and DKIM both pass for domains aligned with
  the From domain. "Aligned" here is the From domain itself or a subdomain of
  it, which is how DMARC's relaxed mode treats the common case without
  needing the public suffix list.

  A port of escalated-laravel's `Mail\\SenderAuthentication`.
  """

  @source_ses "ses"
  @source_header "authentication-results"

  @type result :: map()
  @type verdict :: :pass | :fail | :not_configured

  @doc "The source value for SES receipt verdicts."
  def source_ses, do: @source_ses

  @doc "The source value for a parsed Authentication-Results header."
  def source_header, do: @source_header

  @doc """
  Parse one Authentication-Results header value (RFC 8601).

  Only pass the first such header on the message: the receiving MTA adds its
  own at the top, and anything below it came with the message and could have
  been written by the sender. Even the first one is only trusted once its
  authserv-id is configured (see `evaluate/3`), because not every provider
  adds a header of its own.
  """
  @spec from_authentication_results(String.t() | nil) :: result() | nil
  def from_authentication_results(header) when is_binary(header) do
    if String.trim(header) == "" do
      nil
    else
      [first | parts] =
        header |> strip_comments() |> String.split(";") |> Enum.map(&String.trim/1)

      authserv_id =
        first |> String.split(~r/\s+/, trim: true) |> List.first("") |> String.downcase()

      initial = %{
        source: @source_header,
        authserv_id: if(authserv_id == "", do: nil, else: authserv_id),
        spf: nil,
        spf_domain: nil,
        dkim: nil,
        dkim_domains: [],
        dmarc: nil,
        dmarc_domain: nil
      }

      result = Enum.reduce(parts, initial, &read_method/2)
      %{result | dkim_domains: Enum.uniq(result.dkim_domains)}
    end
  end

  def from_authentication_results(_), do: nil

  defp read_method(part, result) do
    case Regex.run(~r/\A([a-z0-9_-]+)\s*=\s*([a-z0-9_-]+)(.*)\z/is, part) do
      [_, method, value, rest] ->
        apply_method(String.downcase(method), String.downcase(value), properties(rest), result)

      _ ->
        result
    end
  end

  defp apply_method("spf", value, props, %{spf: nil} = result) do
    %{
      result
      | spf: value,
        spf_domain: domain_of(props["smtp.mailfrom"] || props["smtp.helo"])
    }
  end

  # A message can carry several signatures; any one that passes counts, and
  # its domain is what alignment checks.
  defp apply_method("dkim", "pass", props, result) do
    domains =
      case domain_of(props["header.d"] || props["header.i"]) do
        nil -> result.dkim_domains
        domain -> result.dkim_domains ++ [domain]
      end

    %{result | dkim: "pass", dkim_domains: domains}
  end

  defp apply_method("dkim", value, _props, %{dkim: nil} = result), do: %{result | dkim: value}

  defp apply_method("dmarc", value, props, %{dmarc: nil} = result) do
    %{result | dmarc: value, dmarc_domain: domain_of(props["header.from"])}
  end

  defp apply_method(_method, _value, _props, result), do: result

  @doc """
  Build results from an SES receipt (`receipt.spfVerdict.status` and so on).
  SES signs the SNS notification, so these verdicts are trusted.

  SES reports verdicts without domains. The SPF domain is taken from the
  envelope sender (`mail.source`). A DKIM domain is recorded only when the
  message carries exactly one DKIM-Signature, so the passing signature is
  known to be that one.
  """
  @spec from_ses_receipt(map(), String.t() | nil, [String.t()]) :: result() | nil
  def from_ses_receipt(receipt, envelope_from, dkim_signatures \\ [])

  def from_ses_receipt(receipt, envelope_from, dkim_signatures) when is_map(receipt) do
    spf = verdict(receipt, "spfVerdict")
    dkim = verdict(receipt, "dkimVerdict")
    dmarc = verdict(receipt, "dmarcVerdict")

    if is_nil(spf) and is_nil(dkim) and is_nil(dmarc) do
      nil
    else
      %{
        source: @source_ses,
        authserv_id: nil,
        spf: spf,
        spf_domain: domain_of(envelope_from),
        dkim: dkim,
        dkim_domains: ses_dkim_domains(dkim, dkim_signatures),
        dmarc: dmarc,
        dmarc_domain: nil
      }
    end
  end

  def from_ses_receipt(_receipt, _envelope_from, _dkim_signatures), do: nil

  @doc """
  What the SES parser records for a notification that carries no verdicts at
  all: still SES, so no header inside the message is consulted, and judged
  `:not_configured` by `evaluate/3` (the receipt rule is not scanning).
  """
  @spec ses_without_verdicts() :: result()
  def ses_without_verdicts do
    %{
      source: @source_ses,
      authserv_id: nil,
      spf: nil,
      spf_domain: nil,
      dkim: nil,
      dkim_domains: [],
      dmarc: nil,
      dmarc_domain: nil
    }
  end

  defp verdict(receipt, key) do
    case receipt[key] do
      %{"status" => status} when is_binary(status) -> String.downcase(status)
      _ -> nil
    end
  end

  defp ses_dkim_domains("pass", [signature]) when is_binary(signature) do
    case Regex.run(~r/(?:\A|;)\s*d\s*=\s*([^;\s]+)/i, signature) do
      [_, domain] -> [domain |> String.trim_trailing(".") |> String.downcase()]
      _ -> []
    end
  end

  defp ses_dkim_domains(_dkim, _signatures), do: []

  @doc """
  Find the first Authentication-Results header in an ordered list of
  `{name, value}` pairs (top of the message first) and parse it.
  """
  @spec from_ordered_headers(Enumerable.t()) :: result() | nil
  def from_ordered_headers(ordered_headers) do
    Enum.find_value(ordered_headers, fn
      {name, value} when is_binary(name) ->
        if String.downcase(String.trim(name)) == "authentication-results",
          do: {:found, from_authentication_results(to_string(value))}

      _ ->
        nil
    end)
    |> case do
      {:found, result} -> result
      nil -> nil
    end
  end

  @doc """
  Judge the sender of a message: `:pass`, `:fail` or `:not_configured`.

  SES receipt verdicts come from Amazon in a signed notification and are
  always used. An Authentication-Results header is only trusted when
  `trusted_authserv_ids` is set and names the header's authserv-id: a
  provider that adds no header of its own would otherwise pass on a header
  the sender wrote. With the list empty, header results (and missing
  results) give `:not_configured`.

  Passing means DMARC passed (for the From domain, when the result names
  one), or SPF and DKIM both passed with domains aligned to the From domain
  (equal, or a subdomain of it).
  """
  @spec evaluate(result() | nil, String.t(), [String.t()]) :: verdict()
  def evaluate(authentication, from_domain, trusted_authserv_ids \\ []) do
    cond do
      source(authentication) == @source_ses and no_verdicts?(authentication) ->
        :not_configured

      source(authentication) == @source_ses ->
        judge(authentication, from_domain)

      trusted_authserv_ids == [] ->
        :not_configured

      is_nil(authentication) or
          String.downcase(to_string(authentication[:authserv_id] || "")) not in trusted_authserv_ids ->
        :fail

      true ->
        judge(authentication, from_domain)
    end
  end

  @doc "Shorthand for `evaluate/3 == :pass`."
  @spec passes?(result() | nil, String.t(), [String.t()]) :: boolean()
  def passes?(authentication, from_domain, trusted_authserv_ids \\ []),
    do: evaluate(authentication, from_domain, trusted_authserv_ids) == :pass

  defp source(%{source: source}), do: source
  defp source(_), do: nil

  defp no_verdicts?(authentication),
    do: Enum.all?([:spf, :dkim, :dmarc], &is_nil(authentication[&1]))

  defp judge(authentication, from_domain),
    do: if(results_pass?(authentication, from_domain), do: :pass, else: :fail)

  defp results_pass?(authentication, from_domain) do
    from_domain = from_domain |> to_string() |> String.trim() |> String.downcase()

    cond do
      from_domain == "" ->
        false

      authentication[:dmarc] == "pass" ->
        dmarc_domain = authentication[:dmarc_domain]
        is_nil(dmarc_domain) or aligned?(dmarc_domain, from_domain)

      authentication[:spf] != "pass" or authentication[:dkim] != "pass" ->
        false

      true ->
        spf_domain = authentication[:spf_domain]

        not is_nil(spf_domain) and aligned?(spf_domain, from_domain) and
          Enum.any?(
            List.wrap(authentication[:dkim_domains]),
            &aligned?(to_string(&1), from_domain)
          )
    end
  end

  @doc "The authenticated domain is the From domain or a subdomain of it."
  @spec aligned?(String.t(), String.t()) :: boolean()
  def aligned?(authenticated_domain, from_domain) do
    authenticated = normalize_domain(authenticated_domain)
    from = normalize_domain(from_domain)

    authenticated != "" and from != "" and
      (authenticated == from or String.ends_with?(authenticated, "." <> from))
  end

  @doc "The domain part of an address, `@domain`, or a bare domain."
  @spec domain_of(String.t() | nil) :: String.t() | nil
  def domain_of(value) when is_binary(value) do
    value = trim_chars(value, ~c" \t\"<>")

    domain =
      value
      |> String.split("@")
      |> List.last()
      |> String.trim_trailing(".")
      |> String.downcase()

    if domain == "", do: nil, else: domain
  end

  def domain_of(_), do: nil

  defp normalize_domain(value),
    do: value |> to_string() |> String.trim() |> String.trim_trailing(".") |> String.downcase()

  defp trim_chars(value, chars) do
    value
    |> String.to_charlist()
    |> Enum.drop_while(&(&1 in chars))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 in chars))
    |> Enum.reverse()
    |> List.to_string()
  end

  # property => value, e.g. "header.d" => "example.com". The first one wins.
  defp properties(text) do
    ~r/([a-z]+\.[a-z0-9_-]+)\s*=\s*("[^"]*"|[^\s;]+)/i
    |> Regex.scan(text)
    |> Enum.reduce(%{}, fn [_, key, value], acc ->
      Map.put_new(acc, String.downcase(key), String.trim(value, "\""))
    end)
  end

  # Remove RFC 5322 comments, e.g. "(sender IP is 192.0.2.1)".
  defp strip_comments(value), do: strip_comments(value, 0, false, [])

  defp strip_comments(<<"\\", char::utf8, rest::binary>>, 0, quoted, acc),
    do: strip_comments(rest, 0, quoted, [<<char::utf8>>, "\\" | acc])

  defp strip_comments(<<"\\", _char::utf8, rest::binary>>, depth, quoted, acc),
    do: strip_comments(rest, depth, quoted, acc)

  defp strip_comments(<<"\"", rest::binary>>, 0, quoted, acc),
    do: strip_comments(rest, 0, not quoted, ["\"" | acc])

  defp strip_comments(<<"(", rest::binary>>, depth, false, acc),
    do: strip_comments(rest, depth + 1, false, acc)

  defp strip_comments(<<")", rest::binary>>, depth, false, acc) when depth > 0,
    do: strip_comments(rest, depth - 1, false, acc)

  defp strip_comments(<<char::utf8, rest::binary>>, 0, quoted, acc),
    do: strip_comments(rest, 0, quoted, [<<char::utf8>> | acc])

  defp strip_comments(<<_char::utf8, rest::binary>>, depth, quoted, acc),
    do: strip_comments(rest, depth, quoted, acc)

  defp strip_comments(<<_byte, rest::binary>>, depth, quoted, acc),
    do: strip_comments(rest, depth, quoted, acc)

  defp strip_comments(<<>>, _depth, _quoted, acc),
    do: acc |> Enum.reverse() |> IO.iodata_to_binary()
end
