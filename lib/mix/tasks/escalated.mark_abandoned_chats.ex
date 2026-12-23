defmodule Mix.Tasks.Escalated.MarkAbandonedChats do
  @moduledoc """
  Marks chats nobody answered within `:chat_abandon_after_minutes` (default 10)
  as abandoned. Each chat's ticket becomes an open ticket and its requester
  gets the new-ticket email that was held back while the chat was live.
  Schedule it every minute (see `Escalated.Scheduler`).

  ## Usage

      mix escalated.mark_abandoned_chats
      mix escalated.mark_abandoned_chats --tenant ID
  """
  use Mix.Task

  @shortdoc "Marks unanswered chats as abandoned"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    Escalated.Tenancy.Maintenance.run(args, &run_for_tenant/1)
  end

  defp run_for_tenant(_args) do
    count = Escalated.Scheduler.run_once(:mark_abandoned_chats)
    Mix.shell().info("Escalated: marked #{count} chat(s) abandoned.")
  end
end
