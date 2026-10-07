defmodule LevantarVuelo.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Los vuelos no se conocen al arrancar: cada uno se agrega con
      # DynamicSupervisor.start_child/2 cuando se publica.
      {DynamicSupervisor, name: LevantarVuelo.VuelosSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: LevantarVuelo.Supervisor)
  end
end
