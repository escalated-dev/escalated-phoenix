defmodule Escalated.Controllers.Agent.AiAssistController do
  @moduledoc """
  AI assist for agents (docs/ai-assist.md): `escalated.agent.tickets.ai.suggest-reply`,
  `escalated.agent.tickets.ai.summarize` and `escalated.agent.ai.rewrite`.

  The checks run in this order, so nothing is sent to a provider before all
  of them pass: 404 while AI assist or the feature is off, 404 for a ticket
  the agent cannot see, 429 (with `retry-after`) over the per-agent rate
  limit, then the provider call, whose failure answers 422 with a readable
  message. Nothing is saved on the ticket: the answer goes back to the
  agent's browser only.
  """
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn

  alias Escalated.Ai.{Assist, ProviderError, Settings}
  alias Escalated.Services.TicketService

  def suggest_reply(conn, params) do
    with_ticket(conn, params, "suggest_reply", fn ticket, agent ->
      %{draft: Assist.suggest_reply(ticket, agent)}
    end)
  end

  def summarize(conn, params) do
    with_ticket(conn, params, "summarize", fn ticket, agent ->
      %{summary: Assist.summarize(ticket, agent)}
    end)
  end

  def rewrite(conn, params) do
    if Settings.feature_enabled?("rewrite") do
      case validate_rewrite(params) do
        {:ok, text, action, language} ->
          answer(conn, fn agent -> %{text: Assist.rewrite(text, action, language, agent)} end)

        {:error, errors} ->
          first = errors |> Map.values() |> List.first() |> List.first()
          conn |> put_status(422) |> json(%{message: first, errors: errors})
      end
    else
      not_found(conn)
    end
  end

  defp with_ticket(conn, %{"reference" => reference}, feature, call) do
    agent = conn.assigns[:current_user]

    with true <- Settings.feature_enabled?(feature),
         ticket when not is_nil(ticket) <- TicketService.find(reference),
         # The lookup already applies ticket visibility; this keeps the check
         # here too, so the endpoint never relies on that alone.
         true <- Escalated.TicketVisibility.can_view?(ticket, agent) do
      answer(conn, &call.(ticket, &1))
    else
      _ -> not_found(conn)
    end
  end

  defp answer(conn, call) do
    agent = conn.assigns[:current_user]

    case Assist.attempt(agent) do
      :ok ->
        try do
          json(conn, call.(agent))
        rescue
          error in ProviderError ->
            conn |> put_status(422) |> json(%{message: error.message})
        end

      {:deny, seconds} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(seconds))
        |> put_status(429)
        |> json(%{message: "Too many AI requests. Try again in a minute."})
    end
  end

  defp not_found(conn), do: conn |> put_status(404) |> json(%{message: "Not found."})

  defp validate_rewrite(params) do
    text = params["text"]
    action = params["action"]
    language = params["language"]
    max = Assist.max_rewrite_characters()

    errors =
      %{}
      |> check(
        "text",
        not (is_binary(text) and String.trim(text) != ""),
        "The text field is required."
      )
      |> check(
        "text",
        is_binary(text) and String.length(text) > max,
        "The text field must not be greater than #{max} characters."
      )
      |> check(
        "action",
        action not in Assist.rewrite_actions(),
        "The selected action is invalid."
      )
      |> check(
        "language",
        action == "translate" and not (is_binary(language) and String.trim(language) != ""),
        "The language field is required when action is translate."
      )
      |> check(
        "language",
        not is_nil(language) and not is_binary(language),
        "The language field must be a string."
      )
      |> check(
        "language",
        is_binary(language) and String.length(language) > 60,
        "The language field must not be greater than 60 characters."
      )

    if errors == %{},
      do: {:ok, text, action, if(action == "translate", do: language)},
      else: {:error, errors}
  end

  defp check(errors, field, true, message), do: Map.put_new(errors, field, [message])
  defp check(errors, _field, _failed, _message), do: errors
end
