defmodule Escalated.Services.Email.QuotedReplyTest do
  use ExUnit.Case, async: true

  alias Escalated.Services.Email.QuotedReply

  @fixtures Path.expand("../../../fixtures/email-replies", __DIR__)

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  test "the text fixtures keep their CRLF line endings" do
    assert fixture("gmail.txt") =~ "\r\n"
    assert fixture("outlook.txt") =~ "\r\n"
  end

  for {name, file, expected} <- [
        {"Gmail, attribution wrapped over two lines", "gmail.txt",
         "I've reset the printer queue. Can you try again and let me know?\n\nDana"},
        {"Apple Mail on iOS, quoted attribution", "apple-ios.txt",
         "Thanks, that fixed it.\n\nSent from my iPhone"},
        {"Apple Mail on macOS", "apple-macos.txt", "Will do, I'll send the label today."},
        {"Outlook, From/Sent block under a rule", "outlook.txt",
         "Hi Sam,\n\nThe replacement ships Monday.\n\nRegards,\nDana Agent"},
        {"Outlook, Original Message line", "outlook-original-message.txt",
         "Approved, go ahead with the refund."}
      ] do
    test "keeps only the new text of a plain-text reply: #{name}" do
      assert QuotedReply.strip_text(fixture(unquote(file))) == unquote(expected)
    end
  end

  test "cuts at the marker line alone, in any wording" do
    assert QuotedReply.strip_text("Sounds good.\n\n##- Reply above this line -##\nOld text") ==
             "Sounds good."

    assert QuotedReply.strip_text("Ja.\n> ##- Oberhalb dieser Zeile antworten -##\n> Alt") ==
             "Ja."
  end

  test "leaves a body without quoted history unchanged" do
    body = "Line one\n\nOn second thought, keep it open.\nThanks"
    assert QuotedReply.strip_text(body) == body
  end

  test "keeps the whole body when nothing is above the quote, unless told not to" do
    body =
      "On Tue, Dec 9, 2026 at 10:15 AM Acme <a@b.c> wrote:\n> old\n\nMy answer below the quote."

    assert QuotedReply.strip_text(body) == body
    assert QuotedReply.strip_text(body, false) == ""
  end

  test "recognises the translated attribution and header lines" do
    assert QuotedReply.strip_text(
             "Merci.\n\nLe 9 déc. 2026 à 10:15, Acme <a@b.c> a écrit :\n> ancien"
           ) == "Merci."

    assert QuotedReply.strip_text(
             "Merci.\n\nDe : Acme <a@b.c>\nEnvoyé : mardi 9 décembre 2026 10:15\nÀ : Dana"
           ) == "Merci."
  end

  for {name, file, kept, removed} <- [
        {"Gmail", "gmail.html", ["<b>Can you try again</b>", "Dana"],
         ["gmail_quote", "wrote:", "Reply above this line", "still smoking"]},
        {"Outlook", "outlook.html", ["<i>Monday</i>", "Dana"],
         ["From:", "divRplyFwdMsg", "Reply above this line", "ESC-00042"]},
        {"Apple Mail", "apple.html", ["<u>fixed</u>", "Sent from my iPhone"],
         ["wrote:", "blockquote", "Reply above this line"]}
      ] do
    test "keeps the formatting above the cut in an HTML reply: #{name}" do
      html = QuotedReply.strip_html(fixture(unquote(file)))

      for fragment <- unquote(kept), do: assert(html =~ fragment)
      for fragment <- unquote(removed), do: refute(html =~ fragment)
    end
  end

  test "closes the elements still open at the cut" do
    html =
      ~s(<div dir="ltr">New text<div><br><blockquote type="cite">old</blockquote></div></div>)

    assert QuotedReply.strip_html(html) == ~s(<div dir="ltr">New text<div><br></div></div>)
  end

  test "keeps an HTML body whole when nothing is above the quote, unless told not to" do
    html = ~s(<blockquote type="cite">On Tue, Acme wrote:<br>old</blockquote>)

    assert QuotedReply.strip_html(html) == html
    assert QuotedReply.strip_html(html, false) == ""
  end

  test "leaves HTML without a quote unchanged" do
    html = "<p>Just <b>this</b>.</p>"
    assert QuotedReply.strip_html(html) == html
  end
end
