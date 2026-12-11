defmodule Escalated.AiHelpers do
  @moduledoc """
  Test helpers for AI assist: a fake provider (`config :escalated,
  :ai_http_client`) that records every request and answers from a queue, and
  a private rate limiter so one test's AI requests never count in another's.
  Nothing is ever sent to a real provider.
  """
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Escalated.Schemas.AiConnection

  @key "sk-test-9f8e7d6c5b4a3210"

  def key, do: @key

  @doc "Installs the fake provider, the test limiter and the encryption secret."
  def setup_ai do
    {:ok, store} = Agent.start_link(fn -> %{requests: [], responses: [], default: nil} end)
    limiter = start_supervised!({Escalated.RateLimiter, name: nil})

    Application.put_env(:escalated, :ai_http_client, fn method, url, headers, body ->
      Agent.get_and_update(store, fn state ->
        request = %{
          method: method,
          url: url,
          headers: Map.new(headers, fn {k, v} -> {String.downcase(k), v} end),
          body: if(body, do: Jason.decode!(body))
        }

        {answer, rest} =
          case state.responses do
            [next | rest] -> {next, rest}
            [] -> {state.default, []}
          end

        {reply(answer, request),
         %{state | requests: state.requests ++ [request], responses: rest}}
      end)
    end)

    Application.put_env(:escalated, :ai_test_limiter, limiter)
    Application.put_env(:escalated, :rate_limit_backend, Escalated.AiHelpers.Limiter)
    Application.put_env(:escalated, :guest_access_secret, String.duplicate("ai-test-secret-", 4))
    Escalated.Ai.Driver.forget_temperature_refusals()

    on_exit(fn ->
      Enum.each(
        [:ai_http_client, :ai_test_limiter, :rate_limit_backend, :guest_access_secret, :ai],
        &Application.delete_env(:escalated, &1)
      )

      Escalated.Ai.Driver.forget_temperature_refusals()
    end)

    Process.put(:ai_store, store)
    store
  end

  defp reply(nil, _request), do: {:ok, %{status: 200, body: Jason.encode!(openai("Hello"))}}
  defp reply(fun, request) when is_function(fun, 1), do: fun.(request)
  defp reply({:error, reason}, _request), do: {:error, reason}

  defp reply({status, body}, _request) when is_binary(body),
    do: {:ok, %{status: status, body: body}}

  defp reply({status, body}, _request), do: {:ok, %{status: status, body: Jason.encode!(body)}}

  @doc "Answers every request with `answer` (`{status, body}`, `{:error, reason}` or a fun)."
  def fake_always(answer), do: Agent.update(store(), &%{&1 | default: answer})

  @doc "Answers the next requests with these, in order."
  def fake_sequence(answers), do: Agent.update(store(), &%{&1 | responses: answers})

  @doc "Every request sent so far."
  def requests, do: Agent.get(store(), & &1.requests)

  @doc "The last request's decoded JSON body."
  def last_body do
    case requests() do
      [] -> raise "no request was sent to the provider"
      list -> List.last(list).body
    end
  end

  defp store, do: Process.get(:ai_store)

  @doc "An OpenAI Chat Completions answer."
  def openai(text) do
    %{
      "model" => "gpt-test-2026",
      "choices" => [
        %{"message" => %{"role" => "assistant", "content" => text}, "finish_reason" => "stop"}
      ],
      "usage" => %{"prompt_tokens" => 120, "completion_tokens" => 30}
    }
  end

  @doc "Inserts a connection (OpenAI by default) with the test key."
  def connection!(attrs \\ %{}) do
    {key, attrs} = Map.pop(Map.new(attrs), :api_key, @key)

    %AiConnection{
      name: "OpenAI",
      driver: "openai_compatible",
      base_url: "https://api.openai.com/v1",
      model: "gpt-test",
      is_active: true
    }
    |> Map.merge(attrs)
    |> Map.put(:api_key, if(key == "", do: nil, else: key))
    |> Escalated.repo().insert!()
  end

  @doc "Turns AI assist on, with any other settings."
  def enable!(settings \\ %{}),
    do: Escalated.Ai.Settings.save(Map.merge(%{"ai_enabled" => true}, settings))

  defmodule Limiter do
    @moduledoc false
    def check(bucket, key, max, window) do
      Escalated.RateLimiter.check(
        bucket,
        key,
        max,
        window,
        Application.fetch_env!(:escalated, :ai_test_limiter)
      )
    end
  end
end
