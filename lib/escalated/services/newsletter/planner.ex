defmodule Escalated.Services.Newsletter.Planner do
  @moduledoc false
  import Ecto.Query
  require Logger
  alias Escalated.Schemas.Contact
  alias Escalated.Schemas.Newsletter.{Newsletter, NewsletterDelivery, NewsletterList}
  alias Escalated.Services.Newsletter.{BounceSuppressionStore, ContactSegmentResolver}

  @doc """
  Starts every scheduled newsletter that is due. One that cannot be planned is
  logged and stays scheduled; the others still start. Returns the ids of those
  that could not be planned.
  """
  def plan_due(now \\ DateTime.utc_now(:second)) do
    from(n in due(now), select: n.id)
    |> Escalated.repo().all()
    |> Enum.reject(&started?(&1, now))
  end

  defp started?(id, now) do
    match?({:ok, _}, start_scheduled(id, now))
  rescue
    error ->
      Logger.error("Newsletter ##{id} could not be started: #{inspect(error.__struct__)}")
      false
  end

  @doc """
  Starts one scheduled newsletter if it is still due. A single conditional
  UPDATE decides that, so two runs cannot both start it, and one that was
  edited or unscheduled since it was listed is left alone. No time limit: a
  large audience takes long, and a rollback would only start over.
  """
  def start_scheduled(id, now \\ DateTime.utc_now(:second)) do
    repo = Escalated.repo()

    repo.transaction(
      fn ->
        query = from(n in due(now), where: n.id == ^id)

        case repo.update_all(query, set: [status: "sending"]) do
          {1, _} -> Newsletter |> repo.get!(id) |> plan()
          _ -> :skipped
        end
      end,
      timeout: :infinity
    )
  end

  defp due(now) do
    from(n in Newsletter,
      where: n.status == "scheduled" and not is_nil(n.scheduled_at) and n.scheduled_at <= ^now
    )
  end

  def plan(%Newsletter{} = newsletter) do
    repo = Escalated.repo()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    repo.update_all(from(n in Newsletter, where: n.id == ^newsletter.id),
      set: [status: "sending"]
    )

    list =
      repo.one(
        from(l in NewsletterList,
          join: n in Newsletter,
          on: n.target_list_id == l.id,
          where: n.id == ^newsletter.id,
          select: l
        )
      )

    if is_nil(list) do
      repo.update_all(
        from(n in Newsletter, where: n.id == ^newsletter.id),
        set: [summary_total: 0]
      )

      :ok
    else
      contact_ids = ContactSegmentResolver.resolve_sendable(list)

      if contact_ids == [] do
        repo.update_all(
          from(n in Newsletter, where: n.id == ^newsletter.id),
          set: [summary_total: 0]
        )
      else
        contacts =
          from(c in Contact, where: c.id in ^contact_ids, select: %{id: c.id, email: c.email})
          |> repo.all()

        sendable =
          contacts
          |> Enum.map(& &1.email)
          |> BounceSuppressionStore.filter_sendable()
          |> MapSet.new(&String.downcase/1)

        rows =
          Enum.flat_map(contacts, &delivery_row(&1, sendable, newsletter.id, now))

        Enum.chunk_every(rows, 500)
        |> Enum.each(fn chunk ->
          repo.insert_all(NewsletterDelivery, chunk)
        end)

        repo.update_all(
          from(n in Newsletter, where: n.id == ^newsletter.id),
          set: [summary_total: length(rows)]
        )
      end

      :ok
    end
  end

  defp delivery_row(contact, sendable, newsletter_id, now) do
    if String.downcase(contact.email) in sendable do
      [
        %{
          newsletter_id: newsletter_id,
          contact_id: contact.id,
          email_at_send: contact.email,
          status: "pending",
          tracking_token: tracking_token(),
          attempt_count: 0,
          is_test: false,
          created_at: now
        }
      ]
    else
      []
    end
  end

  defp tracking_token do
    20 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end
end
