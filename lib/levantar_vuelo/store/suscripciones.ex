defmodule LevantarVuelo.Store.Suscripciones do
  @moduledoc """
  Repositorio de Dominio para suscripciones de búsqueda y alertas (G-Set).

  Encapsula el acceso a la tabla :ets `:suscripciones_alertas`.

  Las alertas no se pueden borrar a pedido (G-Set), pero vencen solas: una vez pasado su
  rango de fechas, `limpiar_vencidas/1` las elimina. La regla depende solo de la `fecha_fin`
  que viaja en la propia alerta, así que cada réplica puede aplicarla por su cuenta.
  """

  @tab_alertas :suscripciones_alertas

  @doc """
  Guarda el interés de un usuario en una ruta aérea (origen -> destino) dentro de un rango de fechas.
  """
  def guardar(usuario_id, origen, destino, fecha_inicio, fecha_fin) do
    ruta = {to_string(origen), to_string(destino)}

    :ets.insert(
      @tab_alertas,
      {ruta, to_string(usuario_id), to_string(fecha_inicio), to_string(fecha_fin)}
    )

    :ok
  end

  @doc """
  Busca los usuario_ids suscritos a la ruta cuya ventana [fecha_inicio, fecha_fin] incluye la fecha del vuelo.
  """
  def buscar_suscriptores(origen, destino, fecha_hora) do
    ruta = {to_string(origen), to_string(destino)}
    fecha_vuelo = String.slice(to_string(fecha_hora), 0, 10)

    :ets.lookup(@tab_alertas, ruta)
    |> Enum.filter(fn {_ruta, _usr, f_inicio, f_fin} ->
      f_inicio <= fecha_vuelo and fecha_vuelo <= f_fin
    end)
    |> Enum.map(fn {_ruta, usuario_id, _f_inicio, _f_fin} -> usuario_id end)
    |> Enum.uniq()
  end

  @doc """
  Elimina las alertas cuyo rango de fechas ya terminó: ningún vuelo futuro puede coincidir.

  Una alerta se considera vencida cuando su `fecha_fin` es anterior al día previo a `hoy`
  (un día de margen, porque las fechas de los vuelos no llevan zona horaria).
  Retorna cuántas alertas se eliminaron.
  """
  def limpiar_vencidas(hoy \\ Date.utc_today()) do
    # Con fechas en formato AAAA-MM-DD, el orden alfabético es el cronológico
    corte = hoy |> Date.add(-1) |> Date.to_iso8601()

    :ets.select_delete(@tab_alertas, [
      {{:_, :_, :_, :"$1"}, [{:<, :"$1", corte}], [true]}
    ])
  end

  @doc """
  Lista todas las alertas suscritas por un usuario determinado.
  """
  def listar_por_usuario(usuario_id) do
    usr = to_string(usuario_id)

    :ets.match_object(@tab_alertas, {:_, usr, :_, :_})
    |> Enum.map(fn {{origen, destino}, _usr, f_inicio, f_fin} ->
      %{origen: origen, destino: destino, fecha_inicio: f_inicio, fecha_fin: f_fin}
    end)
    |> Enum.uniq()
  end
end
