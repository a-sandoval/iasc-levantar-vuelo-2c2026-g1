defmodule LevantarVuelo.CoreSupervisor do
  @moduledoc """
  Supervisor del dominio de negocio (Core Domain Supervisor).

  Aísla el radio de falla del estado en memoria y los actores de vuelos:
  - LevantarVuelo.Store.LocalStore (GenServer guardián de ETS)
  - LevantarVuelo.Store.GarbageCollector (Garbage Collection periódico de notificaciones y alertas vencidas)
  - LevantarVuelo.Store.Reconciler (Anti-Entropy y difusión de deltas del Data Store AP)
  - LevantarVuelo.VuelosRegistry (Registry de claves únicas `{id, réplica}`: una sola réplica por
    vuelo y número de réplica en este nodo)
  - LevantarVuelo.VuelosSupervisor (DynamicSupervisor de las réplicas Raft de los vuelos)
  """

  use Supervisor

  def start_link(init_arg \\ []) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    children = [
      LevantarVuelo.Store.LocalStore,
      LevantarVuelo.Store.GarbageCollector,
      LevantarVuelo.Store.Reconciler,
      {Registry, keys: :unique, name: LevantarVuelo.VuelosRegistry},
      LevantarVuelo.VuelosSupervisor
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
