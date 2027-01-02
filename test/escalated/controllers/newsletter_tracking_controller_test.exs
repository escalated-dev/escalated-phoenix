defmodule Escalated.Controllers.NewsletterTrackingControllerTest do
  @moduledoc "Click-tracking URLs redirect only to links that were in the mail."
  use Escalated.NewsletterCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Escalated.Controllers.Public.NewsletterTrackingController
  alias Escalated.Schemas.Newsletter.NewsletterTemplate
  alias Escalated.Services.Newsletter.Renderer

  @link "https://landing.example/page?a=1"
  @other "https://other.example/"
  @body ~s(<a href="#{@link}">Offer</a>)

  setup %{repo: repo} do
    Application.put_env(:escalated, :newsletter_markdown_renderer, & &1)
    newsletter = insert_newsletter!(repo, %{status: "sent", body_markdown: @body})
    contact = insert_contact!(repo)
    # After everything a test sets up, however long that takes.
    sent_at = DateTime.add(DateTime.utc_now(:second), 60)

    delivery =
      repo.insert!(%NewsletterDelivery{
        newsletter_id: newsletter.id,
        contact_id: contact.id,
        email_at_send: contact.email,
        status: "sent",
        tracking_token: "tokABC123",
        sent_at: sent_at,
        created_at: sent_at
      })

    %{newsletter: newsletter, contact: contact, delivery: delivery}
  end

  defp request(action, params),
    do: conn(:get, "/", params) |> NewsletterTrackingController.call(action)

  defp click(url, extra \\ %{}) do
    params = %{"token" => "tokABC123", "u" => Base.url_encode64(url, padding: false)}
    request(:click, Map.merge(params, extra))
  end

  # The query of the first tracked link in the mail.
  defp mailed_link(ctx) do
    html = Renderer.render(ctx.delivery, ctx.newsletter, ctx.contact)
    [_, query] = Regex.run(~r{/escalated/n/c/tokABC123\?([^"]+)"}, html)
    query |> String.replace("&amp;", "&") |> URI.decode_query()
  end

  test "a link from the mail redirects, also when the newsletter is gone", ctx do
    link = mailed_link(ctx)

    conn = request(:click, Map.put(link, "token", "tokABC123"))
    assert get_resp_header(conn, "location") == [@link]
    assert ctx.repo.get!(NewsletterDelivery, ctx.delivery.id).clicks_count == 1

    ctx.repo.delete!(ctx.newsletter)
    conn = request(:click, Map.put(link, "token", "tokABC123"))
    assert get_resp_header(conn, "location") == [@link]
  end

  test "a link with several parameters opens as written, signed or not", ctx do
    url = "https://landing.example/page?a=1&b=2&c=it's&d=4&e=5"

    html =
      ~s(<a href="https://landing.example/page?a=1&amp;b=2&#38;c=it&#39;s&#x26;d=4&#038;e=5">Offer</a>)

    newsletter =
      ctx.newsletter |> Ecto.Changeset.change(body_markdown: html) |> ctx.repo.update!()

    link = mailed_link(%{ctx | newsletter: newsletter})
    conn = request(:click, Map.put(link, "token", "tokABC123"))
    assert get_resp_header(conn, "location") == [url]

    assert get_resp_header(click(url), "location") == [url]
  end

  test "an address that was not in the mail is not redirected to", ctx do
    signature = mailed_link(ctx)["s"]

    for conn <- [
          click(@other),
          click(@other, %{"s" => signature}),
          click(@other, %{"s" => %{"a" => "b"}}),
          click(@link, %{"token" => "unknown"}),
          request(:click, %{"token" => "tokABC123", "u" => %{"a" => "b"}})
        ] do
      assert conn.status == 400
      assert get_resp_header(conn, "location") == []
      refute conn.resp_body =~ "other.example"
    end

    assert click(@other).resp_body =~ "/escalated/n/v/tokABC123"
    assert ctx.repo.get!(NewsletterDelivery, ctx.delivery.id).clicks_count == 0
  end

  test "an unsigned link from earlier mail still redirects" do
    assert get_resp_header(click(@link), "location") == [@link]
  end

  test "a delivery that was not mailed does not vouch for unsigned links", ctx do
    for {status, answer} <- [
          {"pending", 400},
          {"queued", 400},
          {"failed", 400},
          {"sent", 302},
          {"bounced", 302}
        ] do
      ctx.repo.update_all(NewsletterDelivery, set: [status: status, sent_at: nil])
      assert click(@link).status == answer, status
    end
  end

  test "a template changed after the mail was sent does not vouch for unsigned links", ctx do
    sent_at = ctx.delivery.sent_at

    template =
      ctx.repo.insert!(%NewsletterTemplate{
        name: "T",
        theme: "default",
        body_markdown: @body,
        updated_at: sent_at
      })

    ctx.newsletter
    |> Ecto.Changeset.change(body_markdown: nil, template_id: template.id)
    |> ctx.repo.update!()

    assert get_resp_header(click(@link), "location") == [@link]

    template
    |> Ecto.Changeset.change(
      body_markdown: ~s(<a href="#{@other}">Offer</a>),
      updated_at: DateTime.add(sent_at, 60)
    )
    |> ctx.repo.update!()

    assert click(@other).status == 400
  end

  test "a changed template that gives only the theme does not vouch for unsigned links", ctx do
    sent_at = ctx.delivery.sent_at

    template =
      ctx.repo.insert!(%NewsletterTemplate{name: "T", body_markdown: "", updated_at: sent_at})

    ctx.newsletter
    |> Ecto.Changeset.change(theme: nil, template_id: template.id)
    |> ctx.repo.update!()

    assert get_resp_header(click(@link), "location") == [@link]

    template
    |> Ecto.Changeset.change(theme: "other", updated_at: DateTime.add(sent_at, 60))
    |> ctx.repo.update!()

    assert click(@link).status == 400
  end

  test "a newsletter changed after it was sent does not vouch for unsigned links", ctx do
    ctx.newsletter
    |> Ecto.Changeset.change(
      body_markdown: ~s(<a href="#{@other}">Offer</a>),
      updated_at: DateTime.add(ctx.delivery.sent_at, 60)
    )
    |> ctx.repo.update!()

    assert click(@other).status == 400
  end

  test "a contact changed after the mail was sent does not vouch for unsigned links", ctx do
    ctx.newsletter
    |> Ecto.Changeset.change(body_markdown: ~s(<a href="#{@other}{{contact.name}}">Offer</a>))
    |> ctx.repo.update!()

    contact = ctx.repo.update!(Ecto.Changeset.change(ctx.contact, name: "oslo"))
    assert get_resp_header(click(@other <> "oslo"), "location") == [@other <> "oslo"]

    contact
    |> Ecto.Changeset.change(name: "rome", updated_at: DateTime.add(ctx.delivery.sent_at, 60))
    |> ctx.repo.update!()

    assert click(@other <> "rome").status == 400
  end

  test "an unsigned link of a newsletter that no longer renders is unavailable", ctx do
    ctx.newsletter
    |> Ecto.Changeset.change(body_markdown: @body <> "{{contact.metadata.city}}")
    |> ctx.repo.update!()

    assert get_resp_header(click(@link), "location") == [@link]

    ctx.contact
    |> Ecto.Changeset.change(metadata: %{"city" => %{"name" => "Oslo"}})
    |> ctx.repo.update!()

    assert click(@link).status == 400

    page = request(:view, %{"token" => "tokABC123"})
    assert page.status == 200
    assert page.resp_body =~ "This email is no longer available."
  end

  test "view in browser has direct links" do
    html = request(:view, %{"token" => "tokABC123"}).resp_body
    assert html =~ ~s(href="#{@link}")
    refute html =~ "/escalated/n/c/"
  end
end
