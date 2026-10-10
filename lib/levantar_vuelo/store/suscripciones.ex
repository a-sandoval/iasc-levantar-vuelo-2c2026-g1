defmodule LevantarVuelo.Store.Suscripciones do
  @moduledoc """
  Repositorio de Dominio para suscripciones de búsqueda y alertas (G-Set).

  Encapsula el acceso a la tabla :ets `:suscripciones_alertas`.
  """

  @tab_alertas :suscripciones_alertas

  @doc """
  Guarda el interés de un usuario en una ruta aérea (origen -> destino).
  """
  def guardar(usuario_id, origen, destino) do
    ruta = {to_string(origen), to_string(destino)}
    :ets.insert(@tab_alertas, {ruta, to_string(usuario_id)})
    :ok
  end

  @doc """
  Busca todos los usuario_ids suscritos a una ruta puntual en tiempo O(1).
  """
  def buscar_suscriptores(origen, destino) do
    ruta = {to_string(origen), to_string(destino)}

    :ets.lookup(@tab_alertas, ruta)
    |> Enum.map(fn {_ruta, usuario_id} -> usuario_id end)
    |> Enum.uniq()
  end

  @doc """
  Lista todas las alertas y rutas suscritas por un usuario determinado.
  """
  def listar_por_usuario(usuario_id) do
    usr = to_string(usuario_id)

    :ets.match_object(@tab_alertas, {:_, usr})
    |> Enum.map(fn {{origen, destino}, _usr} ->
      %{origen: origen, destino: destino}
    end)
    |> Enum.uniq()
  end
end
