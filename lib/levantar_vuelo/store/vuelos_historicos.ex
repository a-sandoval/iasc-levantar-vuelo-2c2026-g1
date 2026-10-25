defmodule LevantarVuelo.Store.VuelosHistoricos do
  @moduledoc """
  Repositorio de Dominio para el catálogo de vuelos históricos (Cold Path).

  Encapsula el acceso a la tabla :ets `:vuelos_historicos`.
  Actúa además como el Remove-Set (tombstone) formal de `:vuelos_respaldo`:
  cuando un vuelo se archiva en histórico, se elimina automáticamente de respaldos.
  """

  @tab_historicos :vuelos_historicos

  @doc """
  Almacena el snapshot final de un vuelo cuando este agota sus asientos o expira.
  Elimina el respaldo activo y difunde el delta al clúster.
  """
  def guardar(snapshot) do
    id = to_string(snapshot.id)
    data = if is_struct(snapshot), do: Map.from_struct(snapshot), else: snapshot

    :ets.insert(@tab_historicos, {id, data})
    LevantarVuelo.Store.VuelosRespaldo.borrar(id)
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
  Al insertar o actualizar en histórico, borra de :vuelos_respaldo y no re-difunde.
  """
  def merge_registros(registros) when is_list(registros) do
    for {id, data} <- registros do
      id_str = to_string(id)
      data_map = if is_struct(data), do: Map.from_struct(data), else: data
      nueva_version = Map.get(data_map, :version) || Map.get(data_map, "version", 0)

      case :ets.lookup(@tab_historicos, id_str) do
        [] ->
          :ets.insert(@tab_historicos, {id_str, data_map})
          LevantarVuelo.Store.VuelosRespaldo.borrar(id_str)

        [{^id_str, actual}] ->
          actual_map = if is_struct(actual), do: Map.from_struct(actual), else: actual
          actual_version = Map.get(actual_map, :version) || Map.get(actual_map, "version", 0)

          if nueva_version > actual_version do
            :ets.insert(@tab_historicos, {id_str, data_map})
            LevantarVuelo.Store.VuelosRespaldo.borrar(id_str)
          end
      end
    end

    :ok
  end
end
