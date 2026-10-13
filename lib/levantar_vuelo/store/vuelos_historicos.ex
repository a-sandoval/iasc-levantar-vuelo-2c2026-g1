defmodule LevantarVuelo.Store.VuelosHistoricos do
  @moduledoc """
  Repositorio de Dominio para el catálogo de vuelos históricos (Cold Path).

  Encapsula el acceso a la tabla :ets `:vuelos_historicos`.
  """

  @tab_historicos :vuelos_historicos

  @doc """
  Almacena el snapshot final de un vuelo cuando este agota sus asientos o expira.
  """
  def guardar(snapshot) do
    id = to_string(snapshot.id)
    data = if is_struct(snapshot), do: Map.from_struct(snapshot), else: snapshot
    :ets.insert(@tab_historicos, {id, data})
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
end
