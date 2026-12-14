defmodule Escalated.Services.Email.Inbound.Imap do
  @moduledoc """
  Poll one batch of unread mail over implicit TLS from a host-scheduled job.
  Run inside the target tenant. See docs/email.md for configuration.
  """

  alias Escalated.Controllers.InboundEmailController
  alias Escalated.Services.Email.Inbound.{InboundAttachment, Message}
  alias Escalated.Services.Email.SenderAuthentication

  @max_bytes 10 * 1024 * 1024

  def poll(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.get(opts, :port, 993)

    Enum.each(
      [host, opts[:username], opts[:password], Keyword.get(opts, :mailbox, "INBOX")],
      &validate!/1
    )

    unless port in 1..65_535 and Keyword.get(opts, :limit, 25) in 1..100 do
      raise ArgumentError, "invalid IMAP port or limit"
    end

    with {:ok, client} <- Plover.connect(host, port, []) do
      try do
        batch(client, opts, &InboundEmailController.process_message/1)
      after
        if Process.alive?(client), do: Plover.logout(client)
      end
    end
  end

  defp validate!(value) do
    unless is_binary(value) and value != "" and not String.contains?(value, ["\r", "\n", <<0>>]) do
      raise ArgumentError, "invalid IMAP configuration"
    end
  end

  @doc false
  def batch(client, opts, route) do
    mailbox = Keyword.get(opts, :mailbox, "INBOX")
    # This is a fixed IMAP expression, never user input or a quoted string.
    search = {:raw, "RETURN (ALL COUNT) UNSEEN SMALLER #{@max_bytes + 1}"}

    with {:ok, _} <- Plover.login(client, opts[:username], opts[:password]),
         {:ok, _} <- Plover.select(client, mailbox),
         %{uid_validity: epoch} when is_integer(epoch) and epoch > 0 <-
           Plover.Connection.mailbox_info(client),
         {:ok, %{count: count, all: ids}} when is_integer(count) <-
           Plover.uid_search(client, search) do
      scope = [opts[:host], Keyword.get(opts, :port, 993), opts[:username], mailbox, epoch]
      uids = uids(ids, Keyword.get(opts, :limit, 25))

      completed =
        Enum.count(uids, fn uid ->
          hash =
            :crypto.hash(:sha256, :erlang.term_to_binary([uid | scope]))
            |> Base.encode16(case: :lower)

          fallback = "<imap-#{hash}@escalated.local>"
          fetch(client, uid, fallback, route, opts[:save_attachments]) == :ok
        end)

      {:ok, %{completed: completed, left_unread: length(uids) - completed}}
    else
      _ -> {:error, :mailbox_unavailable}
    end
  end

  defp uids(nil, _limit), do: []

  defp uids(ids, limit) do
    ids
    |> String.split(",")
    |> Stream.flat_map(fn set ->
      case String.split(set, ":") |> Enum.map(&String.to_integer/1) do
        [one] -> [one]
        [first, last] -> Range.new(first, last)
      end
    end)
    |> Enum.take(limit)
  end

  defp fetch(client, uid, fallback, route, save) do
    id = Integer.to_string(uid)

    with {:ok, rows} <- Plover.uid_fetch(client, id, [:uid, {:body_peek, ""}]),
         %{attrs: %{body: %{"" => raw}}} <- Enum.find(rows, &(&1.attrs[:uid] == uid)) do
      deliver(raw, fallback, route, save, fn ->
        with {:ok, _} <- Plover.uid_store(client, id, :add, [:seen]), do: :ok
      end)
    else
      _ -> {:error, :fetch}
    end
  end

  @doc false
  def deliver(raw, fallback, route, save, ack) do
    with {:ok, message} <- parse(raw, fallback),
         {:ok, result} <- route.(message),
         :ok <- store(message, result, save) do
      ack.()
    end
  rescue
    _ -> {:error, :delivery}
  end

  defp store(%{attachments: []}, _, _), do: :ok
  defp store(_, %{outcome: outcome}, _) when outcome in [:ignored, :rejected, :skipped], do: :ok
  defp store(message, result, save) when is_function(save, 2), do: save.(message, result)
  defp store(_, _, _), do: {:error, :missing_attachment_store}

  defp parse(raw, fallback) when is_binary(raw) and byte_size(raw) <= @max_bytes do
    ordered = ordered_headers(raw)
    headers = Enum.group_by(ordered, &elem(&1, 0), &elem(&1, 1))
    first = fn key -> List.first(Map.get(headers, key, [])) end

    with [from] <- headers["from"],
         [sender] <- Mail.Parsers.RFC2822.parse_recipient_value(from) do
      {name, address} = if is_tuple(sender), do: sender, else: {nil, sender}
      mail = Mail.parse(raw)
      id = String.trim(first.("message-id") || "")
      parts = parts(mail, 0)
      if length(parts) > 100, do: raise(ArgumentError)

      files =
        for {filename, data} <- Mail.get_attachments(mail) do
          %InboundAttachment{
            name: filename,
            content: data,
            content_type: MIME.from_path(filename),
            size_bytes: byte_size(data)
          }
        end

      {:ok,
       %Message{
         from_email: address,
         from_name: name,
         to_email: first.("to") || "",
         subject: Mail.get_subject(mail) || "",
         message_id: if(id == "", do: fallback, else: id),
         in_reply_to: first.("in-reply-to"),
         references: first.("references"),
         body_text: body(parts, "text/plain"),
         body_html: body(parts, "text/html"),
         headers: headers,
         attachments: files,
         authentication: SenderAuthentication.from_ordered_headers(ordered)
       }}
    else
      _ -> {:error, :invalid_sender}
    end
  end

  defp parse(_, _), do: {:error, :invalid_size}

  defp ordered_headers(raw) do
    raw
    |> String.split(~r/\r?\n\r?\n/, parts: 2)
    |> hd()
    |> String.replace(~r/\r?\n[ \t]+/, " ")
    |> String.split(~r/\r?\n/)
    |> Enum.map(fn line ->
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(String.trim(name)), String.trim(value)}
    end)
  end

  defp parts(_, depth) when depth > 10, do: raise(ArgumentError)

  defp parts(%{multipart: true, parts: parts}, depth),
    do: Enum.flat_map(parts, &parts(&1, depth + 1))

  defp parts(part, _), do: [part]

  defp body(parts, type) do
    Enum.find_value(parts, fn part ->
      content_type = List.first(List.wrap(part.headers["content-type"])) || "text/plain"

      if content_type == type and not Mail.Message.is_attachment?(part, :attachment),
        do: part.body
    end)
  end
end
