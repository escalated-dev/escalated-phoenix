defmodule Mix.Tasks.Escalated.Newsletters.Dispatch do
  @shortdoc "Plan due scheduled newsletters and dispatch a delivery batch"
  @moduledoc false
  use Mix.Task

  alias Escalated.Services.Newsletter.{Dispatcher, Planner}

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    Escalated.Tenancy.Maintenance.run(args, &run_for_tenant/1)
  end

  defp run_for_tenant(_args) do
    if newsletters_enabled?() do
      failed = Planner.plan_due()
      Dispatcher.dispatch_batch()

      if failed != [],
        do: Mix.raise("Escalated: newsletters not started: #{Enum.join(failed, ", ")}")

      Mix.shell().info("Escalated: newsletter dispatch tick complete.")
    else
      Mix.shell().info("Newsletter feature disabled — skipping.")
      :ok
    end
  end

  defp newsletters_enabled? do
    Application.get_env(:escalated, :enable_newsletters, false) in [true, "true", 1, "1"]
  end
end
