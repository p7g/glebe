defmodule Glebe.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([Glebe.Watchdog, Glebe.Census, Glebe.Collector],
      strategy: :one_for_one,
      name: Glebe.Supervisor
    )
  end
end
