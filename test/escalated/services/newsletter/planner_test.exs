defmodule Escalated.Services.Newsletter.PlannerTest do
  use Escalated.NewsletterCase, async: false

  import Ecto.Query
  alias Escalated.Schemas.Newsletter.NewsletterDelivery
  alias Escalated.Services.Newsletter.{BounceSuppressionStore, Planner}

  test "creates pending deliveries and skips opted-out + suppressed", %{repo: repo} do
    list = insert_list!(repo)
    ok = insert_contact!(repo, %{email: "ok@example.com"})

    opted =
      insert_contact!(repo, %{email: "opt@example.com", marketing_opt_out_at: DateTime.utc_now()})

    bounced = insert_contact!(repo, %{email: "bad@example.com"})

    for c <- [ok, opted, bounced] do
      repo.insert!(
        Escalated.Schemas.Newsletter.NewsletterListMember.changeset(
          %Escalated.Schemas.Newsletter.NewsletterListMember{},
          %{
            list_id: list.id,
            contact_id: c.id
          }
        )
      )
    end

    BounceSuppressionStore.mark_bounced("bad@example.com")
    newsletter = insert_newsletter!(repo, %{target_list_id: list.id, status: "draft"})
    Planner.plan(newsletter)

    deliveries = repo.all(from(d in NewsletterDelivery, where: d.newsletter_id == ^newsletter.id))
    assert length(deliveries) == 1
    assert hd(deliveries).email_at_send == "ok@example.com"

    newsletter = repo.get!(Escalated.Schemas.Newsletter.Newsletter, newsletter.id)
    assert newsletter.status == "sending"
    assert newsletter.summary_total == 1
  end

  test "a newsletter that cannot be planned does not hold up the others", %{repo: repo} do
    rule = %{"field" => "inserted_at", "op" => ">", "value" => "not a date"}
    broken = insert_list!(repo, %{kind: "dynamic", filter_json: %{"rules" => [rule]}})
    past = DateTime.add(DateTime.utc_now(:second), -60)

    [first, second] =
      for list <- [broken, insert_list!(repo)] do
        attrs = %{target_list_id: list.id, status: "scheduled", scheduled_at: past}
        insert_newsletter!(repo, attrs)
      end

    log = ExUnit.CaptureLog.capture_log(fn -> Planner.plan_due() end)

    assert log =~ "Newsletter ##{first.id} could not be started"
    assert repo.get!(Newsletter, first.id).status == "scheduled"
    assert repo.get!(Newsletter, second.id).status == "sending"
  end

  test "a due newsletter starts once, and not after it was unscheduled", %{repo: repo} do
    list = insert_list!(repo)
    contact = insert_contact!(repo)
    member = %{list_id: list.id, contact_id: contact.id}
    repo.insert!(NewsletterListMember.changeset(%NewsletterListMember{}, member))

    now = DateTime.utc_now(:second)
    due = %{target_list_id: list.id, status: "scheduled", scheduled_at: DateTime.add(now, -60)}
    [first, edited] = for _ <- 1..2, do: insert_newsletter!(repo, due)
    later = insert_newsletter!(repo, %{due | scheduled_at: DateTime.add(now, 3600)})

    # Two runs that both listed the newsletter before either started it.
    assert {:ok, :ok} = Planner.start_scheduled(first.id, now)
    assert {:ok, :skipped} = Planner.start_scheduled(first.id, now)

    repo.update_all(from(n in Newsletter, where: n.id == ^edited.id), set: [status: "draft"])
    assert {:ok, :skipped} = Planner.start_scheduled(edited.id, now)
    Planner.plan_due(now)

    statuses = for n <- [first, edited, later], do: repo.get!(Newsletter, n.id).status
    assert statuses == ["sending", "draft", "scheduled"]
    assert repo.aggregate(NewsletterDelivery, :count) == 1
  end
end
