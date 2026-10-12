defmodule LevantarVuelo.CoreSupervisor do
  @moduledoc """
  Supervisor del dominio de negocio (Core Domain Supervisor).

  Aísla el radio de falla del estado en memoria y los actores de vuelos:
  - LevantarVuelo.Store.LocalStore (GenServer guardián de ETS)
  - LevantarVuelo.Store.LimpiadorNotificaciones (Garbage Collection periódico de notificaciones)
  - LevantarVuelo.VuelosRegistry (Registry de claves únicas: un solo actor por ID de vuelo)
  - LevantarVuelo.Vuelo.Supervisor (DynamicSupervisor de los actores Vuelo)
  """

  use Supervisor

  def start_link(init_arg \\ []) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    children = [
      LevantarVuelo.Store.LocalStore,
      LevantarVuelo.Store.LimpiadorNotificaciones,
      {Registry, keys: :unique, name: LevantarVuelo.VuelosRegistry},
      LevantarVuelo.VuelosSupervisor
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
