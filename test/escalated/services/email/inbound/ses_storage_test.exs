defmodule Escalated.Services.Email.Inbound.SESStorageTest do
  use ExUnit.Case, async: false

  alias Escalated.Services.Email.Inbound.SESParser

  alias Escalated.Services.Email.Inbound.SESStorage

  setup do
    key = "ESCALATED_SES_S3_BUCKET"
    previous = System.get_env(key)
    System.put_env(key, "mail.example.org")

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)
  end

  defp parse(action, more \\ %{}) do
    notification = Map.merge(%{"mail" => %{}, "receipt" => %{"action" => action}}, more)
    SESParser.parse(%{"Type" => "Notification", "Message" => Jason.encode!(notification)})
  end

  test "missing keys in the configured bucket fail before processing" do
    action = %{"type" => "S3", "bucketName" => "mail.example.org"}
    assert {:error, :ses_storage} = parse(action)
    assert {:ok, _} = parse(%{action | "bucketName" => "other"})
    content = Base.encode64("Content-Type: text/plain\r\n\r\nHello")
    assert {:ok, %{body_text: "Hello"}} = parse(action, %{"content" => content})
  end

  test "matches the AWS SDK signature including a temporary token" do
    headers =
      SESStorage.sign(
        "s3.us-east-1.amazonaws.com",
        "/mail.example.org/mail/a%20%2Bb",
        "us-east-1",
        "20261218T000000Z",
        "testkey",
        "testsecret",
        "temporary"
      )

    assert Map.new(headers)["authorization"] =~
             "0b9bbbbc16892bd6d367398b2c4feb3cbe2fc5d78a95f9c491e944beaa8143d5"
  end

  test "reads the exact object and rejects partial reads" do
    settings = %{
      "ESCALATED_SES_S3_REGION" => "us-east-1",
      "ESCALATED_SES_S3_KEY" => "testkey",
      "ESCALATED_SES_S3_SECRET" => "testsecret"
    }

    previous = Map.new(settings, fn {k, _} -> {k, System.get_env(k)} end)
    old_stream = Application.fetch_env(:escalated, :ses_s3_stream)

    on_exit(fn ->
      Enum.each(previous, fn {k, v} ->
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end)

      case old_stream do
        :error -> Application.delete_env(:escalated, :ses_s3_stream)
        {:ok, fun} -> Application.put_env(:escalated, :ses_s3_stream, fun)
      end
    end)

    System.put_env(settings)
    action = %{"type" => "S3", "bucketName" => "mail.example.org", "objectKey" => "mail/a +b"}
    stream(200)
    assert {:ok, %{body_text: "Hello"}} = parse(action)
    stream(206)
    assert {:error, :ses_storage} = parse(action)
  end

  @mixed "From: alice@example.com\r\nTo: support@example.com\r\nSubject: Invoice\r\n" <>
           "Content-Type: multipart/mixed; boundary=mix\r\n\r\n" <>
           "--mix\r\nContent-Type: text/plain\r\n\r\nSee the attached file\r\n" <>
           "--mix\r\nContent-Type: application/pdf; name=invoice.pdf\r\n" <>
           "Content-Disposition: attachment; filename=invoice.pdf\r\n" <>
           "Content-Transfer-Encoding: base64\r\n\r\nJVBERi0xLjQ=\r\n--mix--\r\n"

  test "returns the attachments of a stored message" do
    settings = %{
      "ESCALATED_SES_S3_REGION" => "us-east-1",
      "ESCALATED_SES_S3_KEY" => "testkey",
      "ESCALATED_SES_S3_SECRET" => "testsecret"
    }

    previous = Map.new(settings, fn {k, _} -> {k, System.get_env(k)} end)
    old_stream = Application.fetch_env(:escalated, :ses_s3_stream)

    on_exit(fn ->
      Enum.each(previous, fn {k, v} ->
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end)

      case old_stream do
        :error -> Application.delete_env(:escalated, :ses_s3_stream)
        {:ok, fun} -> Application.put_env(:escalated, :ses_s3_stream, fun)
      end
    end)

    System.put_env(settings)
    action = %{"type" => "S3", "bucketName" => "mail.example.org", "objectKey" => "mail/a +b"}
    stream(200, @mixed)

    assert {:ok, message} = parse(action)
    assert String.trim(message.body_text) == "See the attached file"
    assert [file] = message.attachments
    assert file.name == "invoice.pdf"
    assert file.content == "%PDF-1.4"
    assert file.content_type == "application/pdf"
    assert file.size_bytes == 8
  end

  test "returns the attachments of inline content" do
    action = %{"type" => "S3", "bucketName" => "mail.example.org"}

    assert {:ok, %{attachments: [%{name: "invoice.pdf", content: "%PDF-1.4"}]}} =
             parse(action, %{"content" => Base.encode64(@mixed)})
  end

  defp stream(status, data \\ "Content-Type: text/plain\r\n\r\nHello") do
    Application.put_env(:escalated, :ses_s3_stream, fn req, _, init, callback, _ ->
      assert req.host == "s3.us-east-1.amazonaws.com"
      assert req.path == "/mail.example.org/mail/a%20%2Bb"
      events = [status: status, headers: [], data: data]
      {:ok, Enum.reduce_while(events, init, callback)}
    end)
  end
end
