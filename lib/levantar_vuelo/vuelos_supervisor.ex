defmodule LevantarVuelo.VuelosSupervisor do
  @moduledoc """
  DynamicSupervisor de las réplicas de vuelos (`LevantarVuelo.Vuelo`) de este nodo.

  Las réplicas son `restart: :transient`: si una falla, este supervisor la reinicia con los
  mismos `attrs`. Como `:arranque_inicial` no viaja en los `attrs`, la réplica reiniciada nace
  en `recovering` y se pone al día con la líder.
  """

  use DynamicSupervisor

  alias LevantarVuelo.Vuelo

  def start_link(init_arg \\ []) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @doc """
  Inicia un vuelo como grupo de una sola réplica en este nodo (sin `:peers`). Se usa en tests y
  para crear un vuelo directamente, sin pasar por `Vuelo.publicar/1`.
  """
  def iniciar_vuelo(attrs) do
    DynamicSupervisor.start_child(__MODULE__, {Vuelo, attrs})
  end

  @doc """
  Inicia en este nodo una réplica de un grupo. `attrs` trae `:replica` y `:peers`.
  """
  def iniciar_replica(attrs) do
    DynamicSupervisor.start_child(__MODULE__, {Vuelo, attrs})
  end

  @doc """
  Levanta las réplicas de un vuelo nuevo y les manda `:arranque_inicial`.

    1. Elige los nodos (regla 10 del plan): uno distinto por réplica, empezando por este. Si no
       hay `cluster_size` nodos conectados, no crea nada y responde `{:error, :no_disponible}`:
       sin disco, las réplicas en nodos distintos son lo que reemplaza al almacenamiento estable
       de Raft, y un grupo más chico no lo cumple. Con `mismo_nodo: true` (tests) crea todas las
       réplicas en este nodo.
    2. Crea primero la réplica local: si ya existe, el vuelo ya existe y no crea nada más.
    3. Crea las demás réplicas, todas en `recovering`.
    4. Recién con todas creadas, les manda `:arranque_inicial` (son nuevas, pueden votar). A la
       local, además, le pide postularse enseguida y avisarle a `notificar` cuando el vuelo
       esté listo.

  Devuelve `{:ok, [{peer, pid}]}`, con la réplica local primero.
  """
  def iniciar_vuelo_en_cluster(attrs, notificar) do
    with {:ok, nodos} <- elegir_nodos(Vuelo.raft_config(:cluster_size)) do
      iniciar_replicas(attrs, Enum.with_index(nodos, 1), notificar)
    end
  end

  defp iniciar_replicas(attrs, peers, notificar) do
    attrs = Map.put(attrs, :peers, peers)
    [local | remotas] = peers

    case iniciar_replica(Map.put(attrs, :replica, local)) do
      {:ok, pid_local} ->
        otras =
          for peer <- remotas,
              {:ok, pid} <- [iniciar_en(peer, Map.put(attrs, :replica, peer))],
              do: {peer, pid}

        for {_peer, pid} <- otras, do: GenServer.cast(pid, {:arranque_inicial, false, nil})
        GenServer.cast(pid_local, {:arranque_inicial, true, notificar})

        {:ok, [{local, pid_local} | otras]}

      {:error, {:already_started, _pid}} ->
        {:error, :vuelo_ya_existe}

      :ignore ->
        {:error, :vuelo_ya_existe}

      {:error, motivo} ->
        {:error, motivo}
    end
  end

  defp elegir_nodos(cantidad) do
    cond do
      Vuelo.raft_config(:mismo_nodo) -> {:ok, List.duplicate(node(), cantidad)}
      length(Node.list()) < cantidad - 1 -> {:error, :no_disponible}
      true -> {:ok, [node() | Enum.take_random(Node.list(), cantidad - 1)]}
    end
  end

  defp iniciar_en({nodo, _numero}, attrs) when nodo == node(), do: iniciar_replica(attrs)

  defp iniciar_en({nodo, _numero}, attrs) do
    :erpc.call(nodo, __MODULE__, :iniciar_replica, [attrs], 5_000)
  catch
    _tipo, _motivo -> {:error, :nodo_no_disponible}
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(
      strategy: :one_for_one,
      max_restarts: 100,
      max_seconds: 10
    )
  end
end
