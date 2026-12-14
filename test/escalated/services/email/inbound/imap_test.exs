defmodule Escalated.Services.Email.Inbound.ImapTest do
  use ExUnit.Case, async: true

  alias Escalated.Services.Email.Inbound.{Imap, Message}

  @raw "From: Reader <reader@example.org>\r\nTo: Support <help@example.org>\r\nSubject: New request\r\nDelivered-To: help@example.org\r\nDelivered-To: reply+1.a2.0000000000000000@example.org\r\nContent-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\nContent-Type: text/plain\r\n\r\nPlease help\r\n--x\r\nContent-Type: text/plain; name=test.txt\r\nContent-Disposition: attachment; filename=test.txt\r\nContent-Transfer-Encoding: base64\r\n\r\naGk=\r\n--x--\r\n"

  test "preserves routing headers and stores attachments before acknowledging" do
    route = fn message ->
      assert message.from_email == "reader@example.org"
      assert message.subject == "New request"
      assert message.message_id == "fallback"
      assert String.trim(message.body_text) == "Please help"
      assert "reply+1.a2.0000000000000000@example.org" in Message.recipient_addresses(message)
      {:ok, %{ticket_id: 9, outcome: :created_new}}
    end

    ack = fn ->
      send(self(), :ack)
      :ok
    end

    save = fn message, result ->
      assert result.ticket_id == 9
      assert [%{name: "test.txt", content: "hi"}] = message.attachments
      refute_received :ack
      :ok
    end

    assert :ok == Imap.deliver(@raw, "fallback", route, save, ack)
    assert_received :ack
  end

  test "uses UID search and PEEK, then stores Seen on the same UID" do
    alias Plover.Transport.Mock
    {:ok, socket} = Mock.connect("localhost", 993, [])
    Mock.enqueue_greeting(socket)
    Mock.enqueue(socket, "A0001 OK login\r\n")
    Mock.enqueue(socket, "* OK [UIDVALIDITY 8] Valid\r\nA0002 OK selected\r\n")
    Mock.enqueue(socket, "* ESEARCH UID ALL 35:40 COUNT 6\r\nA0003 OK searched\r\n")

    Mock.enqueue(
      socket,
      "* 2 FETCH (UID 35 BODY[] {#{byte_size(@raw)}}\r\n#{@raw})\r\nA0004 OK fetched\r\n"
    )

    Mock.enqueue(socket, "A0005 OK stored\r\n")
    {:ok, client} = Plover.connect("localhost", 993, transport: Mock, socket: socket)

    route = fn message ->
      assert message.message_id =~ "<imap-"
      {:ok, %{outcome: :ignored}}
    end

    opts = [host: "localhost", username: "account", password: "password", limit: 1]
    assert {:ok, %{completed: 1, left_unread: 0}} = Imap.batch(client, opts, route)
    commands = Mock.get_sent(socket) |> IO.iodata_to_binary()
    assert commands =~ "UID SEARCH RETURN (ALL COUNT) UNSEEN SMALLER 10485761"
    assert commands =~ "UID FETCH 35 (UID BODY.PEEK[])"
    assert commands =~ "UID STORE 35 +FLAGS (\\Seen)"
    GenServer.stop(client)
  end

  test "leaves failed deliveries and failed file storage unread" do
    ack = fn -> flunk("acked on failure") end
    assert {:error, :write} = Imap.deliver(@raw, "id", fn _ -> {:error, :write} end, nil, ack)
    route = fn _ -> {:ok, %{outcome: :created_new}} end

    assert {:error, :storage} =
             Imap.deliver(@raw, "id", route, fn _, _ -> {:error, :storage} end, ack)
  end
end
