defmodule Escalated.Services.Email.SenderAuthenticationTest do
  use ExUnit.Case, async: true

  alias Escalated.Services.Email.Inbound.{MailgunParser, PostmarkParser, SESParser}
  alias Escalated.Services.Email.SenderAuthentication

  @google "mx.google.com; dkim=pass header.i=@example.com header.s=s1 header.b=abc; " <>
            "spf=pass (google.com: domain of dana@example.com designates 192.0.2.1 as permitted sender) " <>
            "smtp.mailfrom=dana@example.com; " <>
            "dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=example.com"

  test "parses an Authentication-Results header" do
    assert SenderAuthentication.from_authentication_results(@google) == %{
             source: "authentication-results",
             authserv_id: "mx.google.com",
             spf: "pass",
             spf_domain: "example.com",
             dkim: "pass",
             dkim_domains: ["example.com"],
             dmarc: "pass",
             dmarc_domain: "example.com"
           }
  end

  test "passes when DMARC passes for the From domain" do
    result = SenderAuthentication.from_authentication_results(@google)

    assert SenderAuthentication.passes?(result, "example.com", ["mx.google.com"])
    refute SenderAuthentication.passes?(result, "other.test", ["mx.google.com"])
  end

  for {name, header, passes} <- [
        {"both aligned",
         "mx.test; spf=pass smtp.mailfrom=bounce.example.com; dkim=pass header.d=example.com; dmarc=none",
         true},
        {"dkim for another domain",
         "mx.test; spf=pass smtp.mailfrom=example.com; dkim=pass header.d=esp.test; dmarc=none",
         false},
        {"spf for another domain",
         "mx.test; spf=pass smtp.mailfrom=esp.test; dkim=pass header.d=example.com", false},
        {"spf softfail",
         "mx.test; spf=softfail smtp.mailfrom=example.com; dkim=pass header.d=example.com",
         false},
        {"no dkim", "mx.test; spf=pass smtp.mailfrom=example.com", false},
        {"dmarc fail",
         "mx.test; spf=fail smtp.mailfrom=example.com; dkim=fail header.d=example.com; dmarc=fail header.from=example.com",
         false},
        {"one of two signatures passes",
         "mx.test; dkim=fail header.d=esp.test; dkim=pass header.d=example.com; spf=pass smtp.mailfrom=example.com",
         true},
        {"look-alike domain",
         "mx.test; spf=pass smtp.mailfrom=notexample.com; dkim=pass header.d=notexample.com",
         false}
      ] do
    test "without DMARC, SPF and DKIM must both pass aligned: #{name}" do
      result = SenderAuthentication.from_authentication_results(unquote(header))
      assert SenderAuthentication.passes?(result, "example.com", ["mx.test"]) == unquote(passes)
    end
  end

  test "fails closed without results" do
    assert SenderAuthentication.evaluate(nil, "example.com", ["mx.google.com"]) == :fail
    assert SenderAuthentication.evaluate(nil, "example.com") == :not_configured
    assert SenderAuthentication.from_authentication_results("") == nil
    assert SenderAuthentication.from_authentication_results(nil) == nil
  end

  test "trusts an Authentication-Results header only from a configured authserv-id" do
    result = SenderAuthentication.from_authentication_results(@google)

    # No list: nothing says the header is our own server's, so it never passes.
    assert SenderAuthentication.evaluate(result, "example.com") == :not_configured
    refute SenderAuthentication.passes?(result, "example.com")
    # Listed, but this header names another server.
    assert SenderAuthentication.evaluate(result, "example.com", ["mx.example.net"]) == :fail

    assert SenderAuthentication.evaluate(result, "example.com", [
             "mx.example.net",
             "mx.google.com"
           ]) == :pass
  end

  test "uses SES verdicts without a trusted authserv-id" do
    pass =
      SenderAuthentication.from_ses_receipt(
        %{"dmarcVerdict" => %{"status" => "PASS"}},
        "dana@example.com"
      )

    fail =
      SenderAuthentication.from_ses_receipt(
        %{"dmarcVerdict" => %{"status" => "FAIL"}},
        "dana@example.com"
      )

    assert SenderAuthentication.evaluate(pass, "example.com") == :pass
    assert SenderAuthentication.evaluate(fail, "example.com") == :fail
  end

  test "reads SES receipt verdicts" do
    result =
      SenderAuthentication.from_ses_receipt(
        %{
          "spfVerdict" => %{"status" => "PASS"},
          "dkimVerdict" => %{"status" => "PASS"},
          "dmarcVerdict" => %{"status" => "FAIL"}
        },
        "bounce@example.com",
        ["v=1; a=rsa-sha256; d=example.com; s=s1; b=abc"]
      )

    assert %{
             source: "ses",
             spf: "pass",
             dkim: "pass",
             dmarc: "fail",
             spf_domain: "example.com",
             dkim_domains: ["example.com"]
           } = result

    assert SenderAuthentication.passes?(result, "example.com")
  end

  test "does not guess the SES DKIM domain when several signatures are present" do
    result =
      SenderAuthentication.from_ses_receipt(
        %{
          "spfVerdict" => %{"status" => "PASS"},
          "dkimVerdict" => %{"status" => "PASS"},
          "dmarcVerdict" => %{"status" => "GRAY"}
        },
        "bounce@example.com",
        ["v=1; d=example.com; b=a", "v=1; d=esp.test; b=b"]
      )

    assert result.dkim_domains == []
    refute SenderAuthentication.passes?(result, "example.com")
  end

  test "an SES receipt with no verdicts gives no results" do
    assert SenderAuthentication.from_ses_receipt(%{}, "dana@example.com") == nil
  end

  test "drops comments, including ones with semicolons" do
    result =
      SenderAuthentication.from_authentication_results(
        "mx.test (our server; really); dmarc=pass (p=none; sp=none) header.from=example.com"
      )

    assert result.authserv_id == "mx.test"
    assert result.dmarc == "pass"
    assert result.dmarc_domain == "example.com"
  end

  test "each parser trusts only the first Authentication-Results header" do
    forged = "attacker.test; dmarc=pass header.from=example.com"
    real = "mx.receiver.test; dmarc=fail header.from=example.com"

    {:ok, postmark} =
      PostmarkParser.parse(%{
        "FromFull" => %{"Email" => "dana@example.com"},
        "ToFull" => [%{"Email" => "support@d.test"}],
        "Subject" => "x",
        "TextBody" => "x",
        "Headers" => [
          %{"Name" => "Authentication-Results", "Value" => real},
          %{"Name" => "Authentication-Results", "Value" => forged}
        ]
      })

    {:ok, mailgun} =
      MailgunParser.parse(%{
        "sender" => "dana@example.com",
        "recipient" => "support@d.test",
        "subject" => "x",
        "body-plain" => "x",
        "message-headers" =>
          Jason.encode!([["Authentication-Results", real], ["Authentication-Results", forged]])
      })

    for message <- [postmark, mailgun] do
      assert message.authentication.dmarc == "fail"
      assert message.authentication.authserv_id == "mx.receiver.test"
    end
  end

  test "Mailgun's message-headers fill the headers the form fields leave out" do
    {:ok, message} =
      MailgunParser.parse(%{
        "sender" => "dana@example.com",
        "recipient" => "support@d.test",
        "subject" => "x",
        "Message-Id" => "<a@b>",
        "message-headers" =>
          Jason.encode!([
            ["Message-Id", "<other@b>"],
            ["Delivered-To", "reply+1.a2.0123456789abcdef@d.test"],
            ["Auto-Submitted", "auto-replied"]
          ])
      })

    assert message.headers["Message-ID"] == "<a@b>"
    refute Map.has_key?(message.headers, "Message-Id")
    assert message.headers["Delivered-To"] == "reply+1.a2.0123456789abcdef@d.test"
    assert message.headers["Auto-Submitted"] == "auto-replied"
  end

  test "SES verdicts come from the notification, not from headers inside the message" do
    notification = %{
      "mail" => %{
        "source" => "dana@example.com",
        "destination" => ["support@d.test"],
        "headers" => [
          %{
            "name" => "Authentication-Results",
            "value" => "attacker.test; dmarc=pass header.from=example.com"
          }
        ],
        "commonHeaders" => %{
          "from" => ["dana@example.com"],
          "to" => ["support@d.test"],
          "subject" => "x"
        }
      },
      "receipt" => %{
        "spfVerdict" => %{"status" => "PASS"},
        "dkimVerdict" => %{"status" => "FAIL"},
        "dmarcVerdict" => %{"status" => "FAIL"}
      }
    }

    {:ok, message} =
      SESParser.parse(%{"Type" => "Notification", "Message" => Jason.encode!(notification)})

    assert %{source: "ses", dmarc: "fail", dkim: "fail", spf: "pass"} = message.authentication
  end

  test "an SES notification with no verdicts is not configured, trusted servers or not" do
    notification = %{
      "mail" => %{
        "source" => "dana@example.com",
        "headers" => [
          %{
            "name" => "Authentication-Results",
            "value" => "mx.trusted.test; dmarc=pass header.from=example.com"
          }
        ],
        "commonHeaders" => %{
          "from" => ["dana@example.com"],
          "to" => ["support@d.test"],
          "subject" => "x"
        }
      },
      "receipt" => %{}
    }

    {:ok, message} =
      SESParser.parse(%{"Type" => "Notification", "Message" => Jason.encode!(notification)})

    for trusted <- [[], ["mx.trusted.test"]] do
      assert SenderAuthentication.evaluate(message.authentication, "example.com", trusted) ==
               :not_configured
    end
  end
end
