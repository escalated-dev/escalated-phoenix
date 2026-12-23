defmodule Escalated.SchedulerTest do
  @moduledoc """
  The recurring jobs only run when something schedules them. The SLA check
  records a heartbeat; admins are warned (the `scheduler` prop on the admin
  Settings and Reports pages) when it is missing or more than 15 minutes old,
  with what to schedule. `Escalated.Scheduler` runs the jobs in-process when
  the host adds it to its supervision tree.
  """
  use Escalated.PageCase

  alias Escalated.Scheduler
  alias Escalated.Schemas.ChatSession
  alias Escalated.Services.TicketService

  @commands [
    "mix escalated.check_sla",
    "mix escalated.run_due_delayed_actions",
    "mix escalated.wake_snoozed_tickets",
    "mix escalated.mark_abandoned_chats",
    "mix escalated.evaluate_escalations",
    "mix escalated.run_automations",
    "mix escalated.close_idle_chats"
  ]

  setup do
    previous = Application.fetch_env(:escalated, :admin_check)
    Application.put_env(:escalated, :admin_check, &(&1[:is_admin] == true))

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:escalated, :admin_check, value)
        :error -> Application.delete_env(:escalated, :admin_check)
      end
    end)

    %{admin: host_user!(%{name: "Ada Admin", is_admin: true, is_agent: true})}
  end

  describe "heartbeat" do
    test "with no heartbeat the jobs are reported as not running" do
      status = Scheduler.status()

      refute status.healthy
      assert status.last_run_at == nil
      assert status.message =~ "not running"
      assert status.message =~ "Escalated.Scheduler"
      assert Enum.map(status.commands, & &1.command) == @commands
      assert Enum.all?(status.commands, &(&1.interval =~ "every"))
    end

    test "the SLA check records the heartbeat, and the jobs then count as running" do
      assert {_breached, _warned} = Scheduler.check_sla(30)

      status = Scheduler.status()
      assert status.healthy
      assert {:ok, _at, 0} = DateTime.from_iso8601(status.last_run_at)
      assert status.message =~ "running"
    end

    test "a heartbeat more than 15 minutes old is stale" do
      ran_at = ~U[2026-11-24 10:00:00Z]
      Scheduler.record_heartbeat(ran_at)

      assert Scheduler.status(DateTime.add(ran_at, 15 * 60, :second)).healthy

      stale = Scheduler.status(DateTime.add(ran_at, 15 * 60 + 1, :second))
      refute stale.healthy
      assert stale.last_run_at == "2026-11-24T10:00:00Z"
      assert stale.message =~ "more than 15 minutes"
    end

    test "mix escalated.check_sla records the heartbeat" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      Mix.Tasks.Escalated.CheckSla.run([])

      assert_received {:mix_shell, :info, ["Escalated: " <> _]}
      assert Scheduler.status().healthy
    end
  end

  describe "admin warning" do
    test "the Settings page carries the scheduler status", %{admin: admin} do
      props = visit(:get, "/support/admin/settings", admin) |> page!("Escalated/Admin/Settings")

      assert %{"healthy" => false, "last_run_at" => nil, "message" => message} =
               props["scheduler"]

      assert message =~ "not running"
      assert Enum.map(props["scheduler"]["commands"], & &1["command"]) == @commands

      Scheduler.record_heartbeat()
      props = visit(:get, "/support/admin/settings", admin) |> page!("Escalated/Admin/Settings")
      assert props["scheduler"]["healthy"] == true
    end

    test "the Reports overview and dashboard carry it too", %{admin: admin} do
      for {path, component} <- [
            {"/support/admin/reports", "Escalated/Admin/Reports"},
            {"/support/admin/reports/dashboard", "Escalated/Admin/Reports/Dashboard"}
          ] do
        props = visit(:get, path, admin) |> page!(component)
        assert props["scheduler"]["healthy"] == false, path
      end
    end
  end

  describe "in-process runner" do
    test "runs each job at its interval and records the heartbeat" do
      start_supervised!(
        {Scheduler,
         name: :escalated_scheduler_test, jobs: [:check_sla], intervals: %{check_sla: 10}}
      )

      assert eventually(fn -> Scheduler.status().healthy end)
    end

    test "a job that raises is logged and scheduled again" do
      # Tenancy on with no tenant catalog: the sweep raises before any work.
      Application.put_env(:escalated, :tenancy_enabled, true)
      on_exit(fn -> Application.delete_env(:escalated, :tenancy_enabled) end)

      state = %{intervals: %{check_sla: 0}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:noreply, ^state} = Scheduler.handle_info({:run, :check_sla}, state)
        end)

      assert log =~ "Escalated.Scheduler: check_sla failed"
      assert_receive {:run, :check_sla}
    end

    test "an unknown job name is refused" do
      assert_raise ArgumentError, ~r/unknown Escalated.Scheduler jobs/, fn ->
        Scheduler.init(jobs: [:nope])
      end

      assert_raise ArgumentError, ~r/unknown Escalated.Scheduler jobs/, fn ->
        Scheduler.init(except: [:nope])
      end
    end
  end

  # Unanswered chats stay "waiting" and their tickets stay live (with the
  # opening email held back) until mark_abandoned_sessions runs; idle chats
  # stay open until close_idle_sessions runs. The scheduler runs both.
  describe "chat cleanup" do
    test "both chat jobs are scheduled by default" do
      assert :mark_abandoned_chats in Scheduler.jobs()
      assert :close_idle_chats in Scheduler.jobs()

      assert {:ok, %{intervals: intervals}} = Scheduler.init([])
      assert intervals.mark_abandoned_chats == 60_000
      assert intervals.close_idle_chats == 5 * 60_000
    end

    test "the in-process runner abandons unanswered chats and closes idle ones" do
      long_ago = DateTime.add(DateTime.utc_now(:second), -3600, :second)
      waiting = chat_session!("waiting", inserted_at: long_ago)
      idle = chat_session!("active", last_activity_at: long_ago)

      start_supervised!(
        {Scheduler,
         name: :escalated_chat_cleanup_test,
         intervals: %{mark_abandoned_chats: 10, close_idle_chats: 10}}
      )

      assert eventually(fn -> status_of(waiting) == "abandoned" end)
      assert eventually(fn -> status_of(idle) == "ended" end)
      assert Escalated.repo().get!(Escalated.Schemas.Ticket, waiting.ticket_id).status == "open"
    end

    test "app config sets intervals and switches chat jobs off" do
      put_env(:scheduler, except: [:mark_abandoned_chats], intervals: %{close_idle_chats: 1234})

      assert {:ok, %{intervals: intervals}} = Scheduler.init([])
      refute Map.has_key?(intervals, :mark_abandoned_chats)
      assert intervals.close_idle_chats == 1234
      assert intervals.check_sla == 60_000
    end

    test "child options win over app config" do
      put_env(:scheduler, except: [:mark_abandoned_chats, :close_idle_chats])

      assert {:ok, %{intervals: intervals}} = Scheduler.init(except: [])
      assert Map.has_key?(intervals, :mark_abandoned_chats)
      assert Map.has_key?(intervals, :close_idle_chats)
    end

    test "the abandon threshold comes from app config, and a second run is a no-op" do
      waiting = chat_session!("waiting", inserted_at: minutes_ago(60))

      put_env(:chat_abandon_after_minutes, 90)
      assert Scheduler.run_once(:mark_abandoned_chats) == 0
      assert status_of(waiting) == "waiting"

      put_env(:chat_abandon_after_minutes, 30)
      assert Scheduler.run_once(:mark_abandoned_chats) == 1
      assert status_of(waiting) == "abandoned"
      assert Scheduler.run_once(:mark_abandoned_chats) == 0
    end

    test "the idle threshold comes from app config, and a second run is a no-op" do
      idle = chat_session!("active", last_activity_at: minutes_ago(60))

      put_env(:chat_idle_after_minutes, 90)
      assert Scheduler.run_once(:close_idle_chats) == 0
      assert status_of(idle) == "active"

      put_env(:chat_idle_after_minutes, 30)
      assert Scheduler.run_once(:close_idle_chats) == 1
      assert status_of(idle) == "ended"
      assert Scheduler.run_once(:close_idle_chats) == 0
    end

    test "the default thresholds are 10 minutes waiting and 30 minutes idle" do
      fresh_wait = chat_session!("waiting", inserted_at: minutes_ago(5))
      old_wait = chat_session!("waiting", inserted_at: minutes_ago(11))
      fresh_idle = chat_session!("active", last_activity_at: minutes_ago(20))
      old_idle = chat_session!("active", last_activity_at: minutes_ago(31))

      assert Scheduler.run_once(:mark_abandoned_chats) == 1
      assert Scheduler.run_once(:close_idle_chats) == 1

      assert status_of(fresh_wait) == "waiting"
      assert status_of(old_wait) == "abandoned"
      assert status_of(fresh_idle) == "active"
      assert status_of(old_idle) == "ended"
    end

    test "each has a mix task" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      chat_session!("waiting", inserted_at: minutes_ago(60))

      Mix.Tasks.Escalated.MarkAbandonedChats.run([])
      assert_received {:mix_shell, :info, ["Escalated: marked 1 chat(s) abandoned."]}

      Mix.Tasks.Escalated.CloseIdleChats.run([])
      assert_received {:mix_shell, :info, ["Escalated: closed 0 idle chat(s)."]}
    end
  end

  defp chat_session!(status, changes) do
    customer = host_user!(%{name: "Cara"})

    {:ok, ticket} =
      TicketService.create(%{
        subject: "Live chat",
        description: "Hello",
        requester_id: customer.id,
        requester_type: "user",
        channel: "chat",
        status: "live"
      })

    %ChatSession{}
    |> ChatSession.changeset(%{ticket_id: ticket.id, status: status})
    |> Escalated.repo().insert!()
    |> Ecto.Changeset.change(changes)
    |> Escalated.repo().update!()
  end

  defp status_of(session), do: Escalated.repo().get!(ChatSession, session.id).status

  defp minutes_ago(minutes), do: DateTime.add(DateTime.utc_now(:second), -minutes * 60, :second)

  defp put_env(key, value) do
    previous = Application.fetch_env(:escalated, key)
    Application.put_env(:escalated, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:escalated, key, old)
        :error -> Application.delete_env(:escalated, key)
      end
    end)
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, tries - 1)
    end
  end
end
