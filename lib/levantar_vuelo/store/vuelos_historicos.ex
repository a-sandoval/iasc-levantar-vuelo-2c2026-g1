defmodule LevantarVuelo.Store.VuelosHistoricos do
  @moduledoc """
  Repositorio de Dominio para el catálogo de vuelos históricos (Cold Path).

  Encapsula el acceso a la tabla :ets `:vuelos_historicos`. Cuando un vuelo llega al histórico
  (porque lo cerró una réplica local o porque llegó por replicación), se les avisa a las réplicas
  de ese vuelo que sigan vivas en este nodo, para que terminen.
  """

  @tab_historicos :vuelos_historicos

  @doc """
  Almacena el snapshot final de un vuelo cuando este agota sus asientos o expira.
  Avisa a las réplicas locales y difunde el delta al clúster.
  """
  def guardar(snapshot) do
    id = to_string(snapshot.id)
    data = if is_struct(snapshot), do: Map.from_struct(snapshot), else: snapshot

    :ets.insert(@tab_historicos, {id, data})
    avisar_replicas_locales(id)
    LevantarVuelo.Store.Reconciler.difundir({:vuelo_historico, {id, data}})

    :ok
  end

  @doc """
  Recupera un vuelo del archivo histórico por su ID.
  Retorna {:ok, snapshot} o :error.
  """
  def obtener(id) do
    case :ets.lookup(@tab_historicos, to_string(id)) do
      [{_id, snapshot}] -> {:ok, snapshot}
      [] -> :error
    end
  end

  @doc """
  Devuelve la lista completa de todos los vuelos que concluyeron su ciclo de vida.
  """
  def listar do
    :ets.tab2list(@tab_historicos)
    |> Enum.map(fn {_id, snapshot} -> snapshot end)
  end

  @doc """
  Exporta todas las tuplas `{id, data}` del histórico para sincronización Anti-Entropy.
  """
  def exportar_todos do
    :ets.tab2list(@tab_historicos)
  end

  @doc """
  Aplica el Join CvRDT con registros históricos remotos.
  En caso de colisión de ID, gana la versión estrictamente mayor.
  Al insertar o actualizar, avisa a las réplicas locales del vuelo. No re-difunde.
  """
  def merge_registros(registros) when is_list(registros) do
    for {id, data} <- registros do
      id_str = to_string(id)
      data_map = if is_struct(data), do: Map.from_struct(data), else: data
      nueva_version = Map.get(data_map, :version) || Map.get(data_map, "version", 0)

      case :ets.lookup(@tab_historicos, id_str) do
        [] ->
          :ets.insert(@tab_historicos, {id_str, data_map})
          avisar_replicas_locales(id_str)

        [{^id_str, actual}] ->
          actual_map = if is_struct(actual), do: Map.from_struct(actual), else: actual
          actual_version = Map.get(actual_map, :version) || Map.get(actual_map, "version", 0)

          if nueva_version > actual_version do
            :ets.insert(@tab_historicos, {id_str, data_map})
            avisar_replicas_locales(id_str)
          end
      end
    end

    :ok
  end

  # Una réplica que estuvo aislada durante el cierre termina apenas el histórico llega a su nodo
  defp avisar_replicas_locales(id) do
    for pid <- :pg.get_local_members(:pg, {:vuelo, id}), pid != self() do
      send(pid, :vuelo_cerrado_en_historico)
    end

    :ok
  end
end
