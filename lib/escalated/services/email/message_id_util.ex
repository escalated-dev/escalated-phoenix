defmodule Escalated.Services.Email.MessageIdUtil do
  @moduledoc """
  Pure helpers for RFC 5322 Message-ID threading and signed Reply-To
  addresses. Mirrors the NestJS reference
  `escalated-nestjs/src/services/email/message-id.ts` and the Spring /
  WordPress / .NET ports.

  ## Message-ID format

      <ticket-{ticketId}@{domain}>             initial ticket email
      <ticket-{ticketId}-reply-{replyId}@{domain}>  agent reply

  ## Signed Reply-To format

      reply+{ticketId}.{hmac8}@{domain}

  The signed Reply-To carries ticket identity even when clients strip
  our Message-ID / In-Reply-To headers — the inbound provider webhook
  verifies the 8-character HMAC-SHA256 prefix before routing a reply
  to its ticket.

  ## Agent Reply-To format (agent reply by email)

      reply+{ticketId}.a{userId}.{mac16}@{domain}

  Given only to a staff member's notifications. It names the ticket and the
  recipient, and the MAC (the first 16 hex characters of HMAC-SHA256 over
  `"{ticketId}|{userId}|agent"`) binds the two, so it cannot be edited to
  point at another ticket or another person. The requester format above is
  unchanged. See `docs/agent-email-replies.md`.
  """

  # Hex characters of HMAC-SHA256 kept in an agent Reply-To (64 bits).
  @agent_mac_length 16

  # User ids that may appear in an agent Reply-To. Anything else would not be
  # a valid email local part, so such a user keeps the requester format.
  @agent_user_id ~r/\A[A-Za-z0-9-]{1,64}\z/
  @agent_local ~r/\Areply\+(\d+)\.a([A-Za-z0-9-]{1,64})\.([a-f0-9]{16})\z/i

  @doc """
  Build an RFC 5322 Message-ID. Pass `nil` for `reply_id` on the initial
  ticket email; the `-reply-{id}` tail is appended only when `reply_id`
  is non-nil.
  """
  @spec build_message_id(integer(), integer() | nil, String.t()) :: String.t()
  def build_message_id(ticket_id, nil, domain) when is_integer(ticket_id) do
    "<ticket-#{ticket_id}@#{domain}>"
  end

  def build_message_id(ticket_id, reply_id, domain)
      when is_integer(ticket_id) and is_integer(reply_id) do
    "<ticket-#{ticket_id}-reply-#{reply_id}@#{domain}>"
  end

  @doc """
  Extract the ticket id from a Message-ID we issued. Accepts the header
  value with or without angle brackets. Returns `nil` when the input
  doesn't match our shape.
  """
  @spec parse_ticket_id_from_message_id(String.t() | nil) :: integer() | nil
  def parse_ticket_id_from_message_id(nil), do: nil
  def parse_ticket_id_from_message_id(""), do: nil

  def parse_ticket_id_from_message_id(raw) when is_binary(raw) do
    case Regex.run(~r/ticket-(\d+)(?:-reply-\d+)?@/i, raw) do
      [_, id_str] -> String.to_integer(id_str)
      _ -> nil
    end
  end

  def parse_ticket_id_from_message_id(_), do: nil

  @doc """
  Build a signed Reply-To address of the form
  `reply+{ticket_id}.{hmac8}@{domain}`.
  """
  @spec build_reply_to(integer(), String.t(), String.t()) :: String.t()
  def build_reply_to(ticket_id, secret, domain)
      when is_integer(ticket_id) and is_binary(secret) and is_binary(domain) do
    "reply+#{ticket_id}.#{sign(ticket_id, secret)}@#{domain}"
  end

  @doc """
  Verify a reply-to address (full `local@domain` or just the local part).
  Returns the ticket id on match, `nil` otherwise. Uses constant-time
  comparison on the HMAC prefix.
  """
  @spec verify_reply_to(String.t() | nil, String.t()) :: integer() | nil
  def verify_reply_to(nil, _), do: nil
  def verify_reply_to("", _), do: nil

  def verify_reply_to(address, secret) when is_binary(address) and is_binary(secret) do
    local =
      case String.split(address, "@", parts: 2) do
        [l, _] -> l
        [l] -> l
      end

    case Regex.run(~r/^reply\+(\d+)\.([a-f0-9]{8})$/i, local) do
      [_, id_str, sig] ->
        ticket_id = String.to_integer(id_str)
        expected = sign(ticket_id, secret)

        if Plug.Crypto.secure_compare(String.downcase(expected), String.downcase(sig)) do
          ticket_id
        end

      _ ->
        nil
    end
  end

  def verify_reply_to(_, _), do: nil

  @doc """
  Build an agent Reply-To of the form `reply+{ticket_id}.a{user_id}.{mac16}@{domain}`,
  or `nil` when the user id cannot be written into an address (it must match
  `[A-Za-z0-9-]{1,64}`).
  """
  @spec build_agent_reply_to(integer(), integer() | String.t(), String.t(), String.t()) ::
          String.t() | nil
  def build_agent_reply_to(ticket_id, user_id, secret, domain)
      when is_integer(ticket_id) and is_binary(secret) and is_binary(domain) do
    user_id = to_string(user_id)

    if Regex.match?(@agent_user_id, user_id) do
      "reply+#{ticket_id}.a#{user_id}.#{sign_agent(ticket_id, user_id, secret)}@#{domain}"
    end
  end

  @doc """
  Whether an address has the agent Reply-To shape. Says nothing about whether
  its MAC is valid: use `verify_agent_reply_to/2` for that.
  """
  @spec agent_reply_to?(String.t() | nil) :: boolean()
  def agent_reply_to?(address), do: not is_nil(parse_agent_reply_to(address))

  @doc """
  Verify an agent Reply-To (full address or local part). Returns
  `{ticket_id, user_id}` when the MAC matches, `nil` otherwise. The MAC is
  compared in constant time and without regard to case; the user id is
  returned as written (it may be an integer, a UUID or a ULID).
  """
  @spec verify_agent_reply_to(String.t() | nil, String.t()) :: {integer(), String.t()} | nil
  def verify_agent_reply_to(_address, ""), do: nil

  def verify_agent_reply_to(address, secret) when is_binary(secret) do
    with {ticket_id, user_id, mac} <- parse_agent_reply_to(address),
         true <-
           Plug.Crypto.secure_compare(
             sign_agent(ticket_id, user_id, secret),
             String.downcase(mac)
           ) do
      {ticket_id, user_id}
    else
      _ -> nil
    end
  end

  def verify_agent_reply_to(_, _), do: nil

  defp parse_agent_reply_to(address) when is_binary(address) and address != "" do
    local =
      case :binary.matches(address, "@") do
        [] -> address
        matches -> binary_part(address, 0, matches |> List.last() |> elem(0))
      end

    case Regex.run(@agent_local, local) do
      [_, ticket_id, user_id, mac] -> {String.to_integer(ticket_id), user_id, mac}
      _ -> nil
    end
  end

  defp parse_agent_reply_to(_), do: nil

  # HMAC-SHA256 over "{ticket_id}|{user_id}|agent", first 16 hex characters.
  # The "agent" suffix keeps it from ever equalling a MAC made for another
  # purpose with the same key.
  defp sign_agent(ticket_id, user_id, secret) do
    :crypto.mac(:hmac, :sha256, secret, "#{ticket_id}|#{user_id}|agent")
    |> Base.encode16(case: :lower)
    |> binary_part(0, @agent_mac_length)
  end

  # 8-character HMAC-SHA256 prefix over the ticket id.
  defp sign(ticket_id, secret) do
    :crypto.mac(:hmac, :sha256, secret, Integer.to_string(ticket_id))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end
end
