defmodule LevantarVuelo.Store.VuelosRespaldo do
  @moduledoc """
  Repositorio del último estado conocido de cada vuelo activo.

  Encapsula el acceso a la tabla :ets `:vuelos_respaldo`. El actor `Vuelo` respalda su estado
  después de cada cambio; si falla y su supervisor lo reinicia, lo recupera de acá en lugar de
  volver al inventario publicado originalmente.
  """

  @tab_respaldo :vuelos_respaldo

  @doc """
  Guarda el estado del vuelo junto con la instancia del actor y el instante de vencimiento (en milisegundos de sistema).
  Difunde el delta al clúster para mitigar caídas de nodo durante la Fase 2.
  """
  def guardar(id, instancia, core, vence_en) do
    id_str = to_string(id)
    tupla = {id_str, instancia, core, vence_en}
    :ets.insert(@tab_respaldo, tupla)
    LevantarVuelo.Store.Reconciler.difundir({:vuelo_respaldo, tupla})
    :ok
  end

  @doc """
  Recupera el respaldo solo si pertenece a la misma instancia del actor.
  Retorna {:ok, core, vence_en} o :error.
  """
  def obtener(_id, nil), do: :error

  def obtener(id, instancia) do
    case :ets.lookup(@tab_respaldo, to_string(id)) do
      [{_id, ^instancia, core, vence_en}] -> {:ok, core, vence_en}
      _ -> :error
    end
  end

  @doc """
  Indica si hay un respaldo para el vuelo, es decir, si el vuelo sigue abierto aunque en este
  instante su actor no esté corriendo (por ejemplo, mientras el supervisor lo reinicia).
  """
  def existe?(id), do: :ets.member(@tab_respaldo, to_string(id))

  @doc """
  Elimina el respaldo de un vuelo que cerró.
  """
  def borrar(id) do
    :ets.delete(@tab_respaldo, to_string(id))
    :ok
  end

  @doc """
  Exporta todos los respaldos para sincronización Anti-Entropy.
  """
  def exportar_todos do
    :ets.tab2list(@tab_respaldo)
  end

  @doc """
  Aplica el Join CvRDT de respaldos remotos.
  Gana la mayor versión. Si el vuelo ya está en VuelosHistoricos, se descarta.
  No re-difunde los datos recibidos.
  """
  def merge_registros(registros) when is_list(registros) do
    for {id, _instancia, core, _vence_en} = tupla <- registros do
      id_str = to_string(id)

      if LevantarVuelo.Store.VuelosHistoricos.obtener(id_str) == :error do
        nueva_version = Map.get(core, :version, 0)

        case :ets.lookup(@tab_respaldo, id_str) do
          [] ->
            :ets.insert(@tab_respaldo, tupla)

          [{^id_str, _inst, actual_core, _vence}] ->
            actual_version = Map.get(actual_core, :version, 0)

            if nueva_version > actual_version do
              :ets.insert(@tab_respaldo, tupla)
            end
        end
      end
    end

    :ok
  end
end
