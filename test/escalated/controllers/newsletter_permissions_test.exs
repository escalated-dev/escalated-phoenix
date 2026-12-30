defmodule Escalated.Controllers.NewsletterPermissionsTest do
  @moduledoc """
  Who may change or send a newsletter, and in which state. The newsletter
  routes are mounted only when the package is compiled with
  `enable_newsletters`, so the controller is called with its plugs.
  """
  use Escalated.NewsletterCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Escalated.Controllers.Admin.{NewsletterController, NewsletterListController}

  setup do
    Application.put_env(:escalated, :newsletter_permission_check, &(&2 in &1.can))
    on_exit(fn -> Application.delete_env(:escalated, :newsletter_permission_check) end)
  end

  @manager %{id: 1, email: "m@example.com", can: ["newsletters.manage"]}
  @sender %{id: 2, email: "s@example.com", can: ["newsletters.manage", "newsletters.send"]}
  @other %{id: 3, email: "o@example.com", can: []}

  defp call(controller, action, user, params) do
    conn(:post, "/", params) |> assign(:current_user, user) |> controller.call(action)
  end

  defp form(newsletter, status) do
    %{
      "subject" => "After",
      "from_email" => "f@example.com",
      "target_list_id" => newsletter.target_list_id,
      "status" => status
    }
  end

  defp save(newsletter, user, status) do
    params = newsletter |> form(status) |> Map.put("newsletter", to_string(newsletter.id))
    call(NewsletterController, :update, user, params)
  end

  test "a newsletter that is going out or was sent cannot be changed", %{repo: repo} do
    for status <- ~w(sending paused sent failed) do
      newsletter = insert_newsletter!(repo, %{status: status})

      assert save(newsletter, @sender, "sending").status == 422
      assert %{subject: "Hi", status: ^status} = repo.get!(Newsletter, newsletter.id)
    end

    assert repo.aggregate(NewsletterDelivery, :count) == 0
  end

  test "changing a scheduled newsletter needs the send permission", %{repo: repo} do
    newsletter = insert_newsletter!(repo, %{status: "scheduled"})

    for status <- ~w(draft scheduled sending) do
      assert save(newsletter, @manager, status).status == 403
      assert %{subject: "Hi", status: "scheduled"} = repo.get!(Newsletter, newsletter.id)
    end

    assert save(newsletter, @sender, "draft").status == 302
    assert %{subject: "After", status: "draft"} = repo.get!(Newsletter, newsletter.id)
  end

  test "drafts can be edited with the manage permission, but not sent", %{repo: repo} do
    newsletter = insert_newsletter!(repo)

    assert save(newsletter, @manager, "sending").status == 403
    assert save(newsletter, @manager, "scheduled").status == 403
    assert %{subject: "Hi", status: "draft"} = repo.get!(Newsletter, newsletter.id)

    assert save(newsletter, @manager, "draft").status == 302
    assert repo.get!(Newsletter, newsletter.id).subject == "After"
  end

  test "a refused request writes nothing", %{repo: repo} do
    newsletter = insert_newsletter!(repo)
    store = &call(NewsletterController, :store, &1, form(newsletter, &2))

    assert store.(@manager, "sending").status == 403
    assert store.(@other, "draft").status == 403
    assert call(NewsletterListController, :store, @other, %{"name" => "L"}).status == 403

    delete = %{"newsletter" => to_string(newsletter.id)}
    assert call(NewsletterController, :delete, @other, delete).status == 403

    assert repo.aggregate(Newsletter, :count) == 1
    assert repo.aggregate(NewsletterList, :count) == 1
  end

  test "only a newsletter that is still a draft is deleted", %{repo: repo} do
    [draft, sending] = for s <- ~w(draft sending), do: insert_newsletter!(repo, %{status: s})
    source = Newsletter.__schema__(:source)
    test = self()

    :telemetry.attach(
      "newsletter-deletes",
      repo.config()[:telemetry_prefix] ++ [:query],
      fn _, _, meta, _ ->
        if self() == test and meta.source == source and meta.query =~ ~r/^DELETE/,
          do: send(test, {:deleted, meta.query})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("newsletter-deletes") end)
    delete = &call(NewsletterController, :delete, @sender, %{"newsletter" => to_string(&1)})

    assert delete.(sending.id).status == 422
    assert delete.(draft.id).status == 302
    assert delete.(draft.id).status == 404
    assert [%{status: "sending"}] = repo.all(Newsletter)

    # The statement itself checks the status, so a draft sent meanwhile stays.
    assert_received {:deleted, query}
    assert query =~ "status"
  end

  test "a draft is not sent or scheduled while no mail is configured", %{repo: repo} do
    newsletter = insert_newsletter!(repo)

    for status <- ~w(sending scheduled) do
      assert save(newsletter, @sender, status).status == 400
      assert %{subject: "Hi", status: "draft"} = repo.get!(Newsletter, newsletter.id)
    end

    Application.put_env(:escalated, :newsletter_mailer, fn _ -> :ok end)
    assert save(newsletter, @sender, "sending").status == 302
  end

  test "a newsletter that cannot be planned is not created", %{repo: repo} do
    Application.put_env(:escalated, :newsletter_mailer, fn _ -> :ok end)
    rule = %{"field" => "inserted_at", "op" => ">", "value" => "not a date"}
    list = insert_list!(repo, %{kind: "dynamic", filter_json: %{"rules" => [rule]}})
    params = form(%{target_list_id: list.id}, "sending")

    assert catch_error(call(NewsletterController, :store, @sender, params))
    assert repo.aggregate(Newsletter, :count) == 0
  end

  test "a test mail needs the send permission and has direct links", %{repo: repo} do
    test_pid = self()
    Application.put_env(:escalated, :newsletter_mailer, &send(test_pid, {:mail, &1}))
    Application.put_env(:escalated, :newsletter_markdown_renderer, & &1)

    params =
      insert_newsletter!(repo)
      |> form("draft")
      |> Map.put("body_markdown", ~s(<a href="https://landing.example/">Offer</a>))

    assert call(NewsletterController, :test_send, @manager, params).status == 403
    refute_received {:mail, _}

    assert call(NewsletterController, :test_send, @sender, params).status == 200
    assert_received {:mail, %{html: html}}
    assert html =~ ~s(href="https://landing.example/")

    preview = call(NewsletterController, :preview, @manager, params)
    refute Jason.decode!(preview.resp_body)["html"] =~ "/escalated/n/c/"
  end
end
