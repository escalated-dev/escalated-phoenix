defmodule Mix.Tasks.Escalated.CloseIdleChats do
  @moduledoc """
  Ends chats with no activity for `:chat_idle_after_minutes` (default 30).
  Schedule it every five minutes (see `Escalated.Scheduler`).

  ## Usage

      mix escalated.close_idle_chats
      mix escalated.close_idle_chats --tenant ID
  """
  use Mix.Task

  @shortdoc "Ends idle chats"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    Escalated.Tenancy.Maintenance.run(args, &run_for_tenant/1)
  end

  defp run_for_tenant(_args) do
    count = Escalated.Scheduler.run_once(:close_idle_chats)
    Mix.shell().info("Escalated: closed #{count} idle chat(s).")
  end
end
