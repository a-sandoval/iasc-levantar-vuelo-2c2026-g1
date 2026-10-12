defmodule LevantarVuelo.Store.VuelosRespaldo do
  @moduledoc """
  Repositorio del último estado conocido de cada vuelo activo.

  Encapsula el acceso a la tabla :ets `:vuelos_respaldo`. El actor `Vuelo` respalda su estado
  después de cada cambio; si falla y su supervisor lo reinicia, lo recupera de acá en lugar de
  volver al inventario publicado originalmente.
  """

  @tab_respaldo :vuelos_respaldo

  @doc """
  Guarda el estado del vuelo junto con la instancia del actor y el instante monotónico de vencimiento.
  """
  def guardar(id, instancia, core, vence_en) do
    :ets.insert(@tab_respaldo, {to_string(id), instancia, core, vence_en})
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
end
