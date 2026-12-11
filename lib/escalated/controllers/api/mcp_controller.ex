defmodule Escalated.Controllers.Api.McpController do
  @moduledoc """
  The MCP endpoint (docs/mcp.md): Streamable HTTP, stateless, one JSON-RPC 2.0
  message per POST and one JSON answer (no SSE stream, no session id). GET and
  DELETE answer 405, as the transport allows for a server that offers neither
  a server-to-client stream nor sessions.

  Notifications and client responses are accepted with 202 and no body. A body
  that is not JSON, not a JSON-RPC 2.0 message, or a batch (the 2025-06-18
  transport sends one message per POST) answers 400 with a JSON-RPC error.
  Method errors (unknown method or tool, bad params) answer 200 with the error
  in the body, as JSON-RPC does.

  The body is read here when no `Plug.Parsers` ran before (the pipeline
  docs/mcp.md recommends). When the host's pipeline already parsed it, the
  parsed body is used: a JSON array or scalar then arrives as `"_json"`.
  """
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn

  require Logger

  alias Escalated.Mcp.{JsonRpcError, Server, Settings}

  @doc "POST answers one message; GET and DELETE answer 405."
  def handle(%Plug.Conn{method: "POST"} = conn, _params) do
    case message(conn) do
      {:ok, message, conn} ->
        dispatch(conn, message)

      {:error, conn} ->
        error(conn, nil, parse_error(), 400)
    end
  end

  def handle(conn, _params) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_resp(405, "")
  end

  defp parse_error,
    do: JsonRpcError.new(JsonRpcError.parse_error(), "Parse error: the body is not valid JSON.")

  defp message(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn) do
    case read_body(conn, length: 4_000_000) do
      {:ok, body, conn} ->
        case Jason.decode(body) do
          {:ok, decoded} -> {:ok, decoded, conn}
          {:error, _} -> {:error, conn}
        end

      _ ->
        {:error, conn}
    end
  end

  defp message(%Plug.Conn{body_params: %{"_json" => json} = params} = conn)
       when map_size(params) == 1,
       do: {:ok, json, conn}

  defp message(%Plug.Conn{body_params: params} = conn) when is_map(params),
    do: {:ok, params, conn}

  defp dispatch(conn, message) when not is_map(message) or message == %{} do
    text =
      if is_list(message) and message != [],
        do: "Batch requests are not supported: send one JSON-RPC message per request.",
        else: "Invalid Request: expected a JSON-RPC 2.0 message object."

    error(conn, nil, JsonRpcError.new(JsonRpcError.invalid_request(), text), 400)
  end

  defp dispatch(conn, message) do
    id = message["id"]
    valid_id = if is_binary(id) or is_integer(id), do: id

    case kind(message, valid_id) do
      :request ->
        answer(conn, id, message["method"], message["params"] || %{})

      # A notification (no id: notifications/initialized, cancelled, ...) or a
      # client's response to a server request. This server sends no requests,
      # so there is nothing to act on: accept and drop it.
      :accepted ->
        send_resp(conn, 202, "")

      {:invalid, text} ->
        error(conn, valid_id, JsonRpcError.new(JsonRpcError.invalid_request(), text), 400)
    end
  end

  defp kind(message, valid_id) do
    has_id? = Map.has_key?(message, "id")
    method = message["method"]

    cond do
      message["jsonrpc"] != "2.0" or (has_id? and is_nil(valid_id)) ->
        {:invalid, ~s(Invalid Request: expected "jsonrpc": "2.0" and a string or number id.)}

      is_nil(method) and has_id? and response?(message) ->
        :accepted

      is_nil(method) ->
        {:invalid, "Invalid Request: no method."}

      not is_binary(method) or method == "" ->
        {:invalid, "Invalid Request: method must be a string."}

      has_id? ->
        :request

      true ->
        :accepted
    end
  end

  defp response?(message), do: Map.has_key?(message, "result") or Map.has_key?(message, "error")

  defp answer(conn, id, method, params) do
    version = conn |> get_req_header("mcp-protocol-version") |> List.first()

    cond do
      method != "initialize" and version != nil and not Server.supports_version?(version) ->
        error(
          conn,
          id,
          JsonRpcError.new(
            JsonRpcError.invalid_request(),
            "Unsupported MCP-Protocol-Version: #{version}.",
            %{"supported" => Server.versions()}
          ),
          400
        )

      not is_map(params) ->
        error(
          conn,
          id,
          JsonRpcError.new(
            JsonRpcError.invalid_params(),
            "Invalid params: params must be an object."
          )
        )

      true ->
        ctx = %{user: conn.assigns[:current_user], base_url: base_url(conn)}

        try do
          result = Server.call(method, params, ctx)
          send_json(conn, 200, [{"jsonrpc", "2.0"}, {"id", id}, {"result", result}])
        rescue
          error in JsonRpcError ->
            error(conn, id, error)

          exception ->
            Logger.error(
              "Escalated MCP #{method} failed: " <>
                Exception.format(:error, exception, __STACKTRACE__)
            )

            error(conn, id, JsonRpcError.new(JsonRpcError.internal_error(), "Internal error."))
        end
    end
  end

  defp error(conn, id, %JsonRpcError{} = error, status \\ 200) do
    send_json(conn, status, [
      {"jsonrpc", "2.0"},
      {"id", id},
      {"error", JsonRpcError.to_error(error)}
    ])
  end

  # The members in JSON-RPC's usual order: jsonrpc, id, then result or error.
  defp send_json(conn, status, pairs) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(status, Jason.encode_to_iodata!(Jason.OrderedObject.new(pairs)))
  end

  defp base_url(conn), do: Settings.base_url(conn)
end
