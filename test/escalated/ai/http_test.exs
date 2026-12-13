defmodule Escalated.Ai.HttpTest do
  use ExUnit.Case, async: false

  alias Escalated.Ai.Http

  test "the default client preserves a provider error status and its complete response body" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :line])

    {:ok, port} = :inet.port(listener)
    body = ~s({"error":"model unavailable"})

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        assert {:ok, "GET /models HTTP/1.1\r\n"} = :gen_tcp.recv(socket, 0, 5_000)
        read_headers(socket)

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 503 Service Unavailable\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
            body
          ])

        :gen_tcp.close(socket)
      end)

    assert Http.request(:get, "http://127.0.0.1:#{port}/models", [], nil) ==
             {:ok, %{status: 503, body: body}}

    Task.await(server)
    :gen_tcp.close(listener)
  end

  test "provider responses up to eight MiB are accepted and excess bytes return an error" do
    original = Application.fetch_env(:escalated, :ai_http_client)

    on_exit(fn ->
      case original do
        {:ok, client} -> Application.put_env(:escalated, :ai_http_client, client)
        :error -> Application.delete_env(:escalated, :ai_http_client)
      end
    end)

    limit = 8 * 1024 * 1024

    for {bytes, accepted?} <- [{limit, true}, {limit + 1, false}] do
      payload = :binary.copy(" ", bytes)

      Application.put_env(:escalated, :ai_http_client, fn _, _, _, _ ->
        {:ok, %{status: 200, body: payload}}
      end)

      case Http.request(:get, "https://provider.test/models", [], nil) do
        {:ok, %{body: body}} -> assert accepted? and byte_size(body) == bytes
        {:error, :response_too_large} -> refute accepted?
      end
    end
  end

  defp read_headers(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, "\r\n"} -> :ok
      {:ok, _header} -> read_headers(socket)
    end
  end
end
