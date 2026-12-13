defmodule Escalated.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [
        {Finch,
         name: Escalated.Ai.Finch,
         pools: %{
           default: [pool_max_idle_time: 60_000, conn_opts: [transport_opts: [timeout: 10_000]]]
         }},
        Escalated.RateLimiter,
        Escalated.Presence,
        {Task.Supervisor, name: Escalated.ImportTaskSupervisor}
      ],
      strategy: :one_for_one,
      name: Escalated.Supervisor
    )
  end
end
