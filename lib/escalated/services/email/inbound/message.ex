defmodule Escalated.Services.Email.Inbound.Message do
  @moduledoc """
  Transport-agnostic representation of an inbound email, independent
  of the source adapter (Postmark, Mailgun, SES, IMAP, etc.).

  Adapters normalize their provider-specific webhook payload into this
  shape; `Escalated.Services.Email.Inbound.Router` then maps it to an
  existing ticket via canonical Message-ID parsing + signed Reply-To
  verification.

  `:authentication` holds the sender-authentication results the parser could
  read (SES receipt verdicts, or the first Authentication-Results header), in
  the shape `Escalated.Services.Email.SenderAuthentication` describes, or
  `nil` when there are none.
  """

  @enforce_keys [:from_email, :to_email, :subject]
  defstruct [
    :from_email,
    :from_name,
    :to_email,
    :subject,
    :body_text,
    :body_html,
    :message_id,
    :in_reply_to,
    :references,
    :authentication,
    headers: %{},
    attachments: []
  ]

  @type t :: %__MODULE__{
          from_email: String.t(),
          from_name: String.t() | nil,
          to_email: String.t(),
          subject: String.t(),
          body_text: String.t() | nil,
          body_html: String.t() | nil,
          message_id: String.t() | nil,
          in_reply_to: String.t() | nil,
          references: String.t() | nil,
          authentication: map() | nil,
          headers: map(),
          attachments: list()
        }

  @doc """
  Best body content — plain text preferred, HTML fallback.
  """
  @spec body(t()) :: String.t()
  def body(%__MODULE__{body_text: text}) when is_binary(text) and text != "", do: text
  def body(%__MODULE__{body_html: html}) when is_binary(html), do: html
  def body(_), do: ""

  @recipient_headers ~w(to delivered-to x-original-to)

  @doc """
  Every address the message was delivered to, as far as we can tell: the
  parser's recipient, then the To, Delivered-To and X-Original-To headers, in
  that order, without duplicates (compared ignoring case; the first spelling
  is kept, since a user id in the address may be case-sensitive).

  Works on the struct and on a plain map with the same keys.
  """
  @spec recipient_addresses(map()) :: [String.t()]
  def recipient_addresses(message) do
    headers = field(message, :headers) || %{}

    header_values =
      Enum.flat_map(headers, fn {name, value} ->
        if String.downcase(to_string(name)) in @recipient_headers, do: List.wrap(value), else: []
      end)

    [field(message, :to_email) | header_values]
    |> Enum.flat_map(fn value ->
      Regex.scan(~r/[^\s<>,;:"'()]+@[^\s<>,;:"'()]+/, to_string(value || ""))
    end)
    |> Enum.map(&hd/1)
    |> Enum.uniq_by(&String.downcase/1)
  end

  @doc "The domain of the From address, lower-cased, or `\"\"`."
  @spec from_domain(map()) :: String.t()
  def from_domain(message) do
    case String.split(to_string(field(message, :from_email) || ""), "@") do
      [_single] -> ""
      parts -> parts |> List.last() |> String.trim() |> String.downcase()
    end
  end

  @doc """
  A header value by name, compared ignoring case, or `nil`. A header given as
  a list yields its first value.
  """
  @spec header(map(), String.t()) :: String.t() | nil
  def header(message, name) do
    name = String.downcase(name)

    Enum.find_value(field(message, :headers) || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value |> List.wrap() |> List.first()
    end)
  end

  defp field(message, key), do: Map.get(message, key) || Map.get(message, Atom.to_string(key))
end
