defmodule Escalated.Services.Email.AgentReplyRejection do
  @moduledoc """
  Tells a staff member that their emailed reply did not post, and why.

  Sent only to the address stored on their account, never to the From address
  of the rejected message, at most three times per person per hour (through
  the `:rate_limit_backend`, `Escalated.RateLimiter` by default). The message
  is marked `Auto-Submitted: auto-generated` so an out-of-office responder
  does not answer it, and carries no Reply-To, so replying to it cannot post
  on a ticket. Delivered like the ticket notifications
  (`Escalated.Notifications.deliver_message/1`).
  """

  require Logger

  alias Escalated.Emails.TicketEmail
  alias Escalated.Notifications

  @per_hour 3
  @window_ms 3_600_000

  @reasons %{
    "sender_mismatch" => "it was sent from an address that does not match your account.",
    "not_authenticated" =>
      "your mail server did not prove the message came from your domain " <>
        "(DMARC, or SPF and DKIM, did not pass).",
    "authentication_not_configured" =>
      "sender checks for replies by email are not set up yet. An administrator needs to " <>
        "finish the setup under Settings > Replies by Email.",
    "domain_not_allowed" => "replies by email are not accepted from your email domain.",
    "no_access" => "you no longer have access to this ticket.",
    "ticket_not_found" => "the ticket no longer exists.",
    "empty_body" => "no new text was found above the quoted message."
  }

  @doc "Notices one person can receive per hour."
  def per_hour, do: @per_hour

  @doc "The sentence that explains `reason` in the notice."
  def reason_text(reason), do: Map.get(@reasons, reason, "it could not be accepted.")

  @doc """
  Send the notice for a rejected reply, unless this person has had
  `per_hour/0` notices in the last hour. Returns `:sent`, `:rate_limited` or
  `:skipped` (no stored address, or the limiter failed).
  """
  def notify(%{user: user, reason: reason} = rejection) do
    email = user |> Map.get(:email) |> to_string() |> String.trim()
    ticket = Map.get(rejection, :ticket)
    reference = (ticket && ticket.reference) || "##{Map.get(rejection, :ticket_id) || "?"}"

    if email == "", do: :skipped, else: send_limited(user, email, reference, reason)
  end

  defp send_limited(user, email, reference, reason) do
    case allowed?(user) do
      :allow ->
        email
        |> TicketEmail.agent_reply_rejected_email(reference, reason_text(reason))
        |> Notifications.deliver_message()

        :sent

      :deny ->
        Logger.info(
          "[Inbound.AgentReply] rejection notice rate-limited for user #{inspect(Map.get(user, :id))}"
        )

        :rate_limited

      :error ->
        :skipped
    end
  end

  defp allowed?(user) do
    backend = Escalated.config(:rate_limit_backend, Escalated.RateLimiter)
    key = {tenant(), to_string(Map.get(user, :id))}

    case backend.check(:agent_reply_rejection_notice, key, @per_hour, @window_ms) do
      :allow -> :allow
      {:deny, _retry_ms} -> :deny
      other -> log_limiter_error(other)
    end
  rescue
    error -> log_limiter_error(Exception.message(error))
  catch
    :exit, reason -> log_limiter_error(reason)
  end

  defp log_limiter_error(reason) do
    Logger.warning(
      "[Inbound.AgentReply] rejection notice not sent: rate limiter failed (#{inspect(reason)})"
    )

    :error
  end

  defp tenant do
    if Escalated.Tenancy.enabled?(), do: Escalated.Tenancy.current_id!(), else: nil
  end
end
