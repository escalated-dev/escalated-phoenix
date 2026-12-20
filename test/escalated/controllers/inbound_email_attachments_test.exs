defmodule Escalated.Controllers.InboundEmailAttachmentsTest do
  @moduledoc """
  Inline attachments on webhook mail (Postmark content, the raw MIME of SES
  mail) go to the host's `:save_inbound_attachments` callback inside the
  delivery, as the IMAP poller's `:save_attachments` does.
  """
  use Escalated.DataCase, async: false

  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test

  alias Escalated.Controllers.InboundEmailController
  alias Escalated.Schemas.Ticket
  alias Escalated.Services.Email.Inbound.{InboundAttachment, Message}

  @secret "inbound-attachments-secret"

  defmodule StubParser do
    def name, do: "stub"
    def parse(_params), do: {:ok, Process.get(:inbound_attachments_message)}
  end

  setup do
    keys = [:email_inbound_secret, :inbound_parsers, :save_inbound_attachments]
    previous = Map.new(keys, &{&1, Application.fetch_env(:escalated, &1)})
    Application.put_env(:escalated, :email_inbound_secret, @secret)
    Application.put_env(:escalated, :inbound_parsers, [StubParser])

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:escalated, key, value)
        {key, :error} -> Application.delete_env(:escalated, key)
      end)
    end)

    :ok
  end

  defp deliver(message) do
    Process.put(:inbound_attachments_message, message)

    conn =
      :post
      |> conn("/support/webhook/email/inbound", %{"adapter" => "stub"})
      |> put_req_header("x-escalated-inbound-secret", @secret)

    InboundEmailController.inbound(conn, conn.body_params)
  end

  defp message do
    %Message{
      from_email: "alice@example.com",
      from_name: "Alice",
      to_email: "support@example.com",
      subject: "Invoice",
      body_text: "See the attached file",
      message_id: "<invoice-1@example.com>",
      attachments: [
        %InboundAttachment{
          name: "invoice.pdf",
          content_type: "application/pdf",
          content: "%PDF-1.4",
          size_bytes: 8
        },
        %InboundAttachment{
          name: "large.zip",
          content_type: "application/zip",
          download_url: "https://files.example.com/large.zip"
        }
      ]
    }
  end

  test "hands the inline files to the host after the ticket is written" do
    test_pid = self()

    Application.put_env(:escalated, :save_inbound_attachments, fn message, result ->
      send(test_pid, {:saved, message.attachments, result})
      :ok
    end)

    conn = deliver(message())

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["status"] == "created"
    assert [%{"name" => "large.zip"}] = body["pending_attachment_downloads"]
    assert_received {:saved, [%InboundAttachment{name: "invoice.pdf"}], result}
    assert result.outcome == :created_new
    assert result.ticket_id == body["ticket_id"]
  end

  test "a failed save answers 500 and keeps no ticket, so the retry starts clean" do
    Application.put_env(:escalated, :save_inbound_attachments, fn _, _ -> {:error, :disk} end)

    assert deliver(message()).status == 500
    assert Escalated.repo().aggregate(Ticket, :count) == 0

    Application.put_env(:escalated, :save_inbound_attachments, fn _, _ -> :ok end)
    assert deliver(message()).status == 200
    assert Escalated.repo().aggregate(Ticket, :count) == 1
  end

  test "without a callback the mail is still delivered" do
    assert deliver(message()).status == 200
    assert Escalated.repo().aggregate(Ticket, :count) == 1
  end
end
