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

  defp stream(status) do
    Application.put_env(:escalated, :ses_s3_stream, fn req, _, init, callback, _ ->
      assert req.host == "s3.us-east-1.amazonaws.com"
      assert req.path == "/mail.example.org/mail/a%20%2Bb"
      events = [status: status, headers: [], data: "Content-Type: text/plain\r\n\r\nHello"]
      {:ok, Enum.reduce_while(events, init, callback)}
    end)
  end
end
