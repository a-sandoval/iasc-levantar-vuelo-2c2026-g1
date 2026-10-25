defmodule LevantarVuelo.Application do
  @moduledoc """
  Árbol de supervisión raíz del nodo.

  Estrategia: :one_for_one en la raíz para garantizar aislamiento de radios de falla (blast radius).
  Supervisa los subsistemas mayores:
  1. Cluster.Supervisor (libcluster mesh)
  2. CoreSupervisor (LocalStore ETS + VuelosSupervisor)
  3. WebSupervisor (SseRegistry + SseDispatcher + Bandit)
  """

  use Application

  @impl true
  def start(_type, _args) do
    asegurar_pg()

    topologies = Application.get_env(:libcluster, :topologies, [])

    children = [
      # 1. Dominio de Negocio (LocalStore ETS + Reconciler + VuelosSupervisor)
      LevantarVuelo.CoreSupervisor,

      # 2. Capa Web y Streaming (SseRegistry + SseDispatcher + Bandit)
      LevantarVuelo.WebSupervisor,

      # 3. libcluster para formación y descubrimiento automático de la malla
      {Cluster.Supervisor, [topologies, [name: LevantarVuelo.ClusterSupervisor]]}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: LevantarVuelo.Supervisor)
  end

  defp asegurar_pg do
    case :pg.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end
end
