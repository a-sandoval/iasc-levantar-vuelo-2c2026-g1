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
    tupla = {ruta, to_string(usuario_id), to_string(fecha_inicio), to_string(fecha_fin)}

    :ets.insert(@tab_alertas, tupla)
    LevantarVuelo.Store.Reconciler.difundir({:alerta, tupla})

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
  Exporta las alertas vigentes (cuya fecha_fin no sea anterior al día previo a `hoy`).
  """
  def exportar_vigentes(hoy \\ Date.utc_today()) do
    corte = hoy |> Date.add(-1) |> Date.to_iso8601()

    :ets.tab2list(@tab_alertas)
    |> Enum.filter(fn {_ruta, _usr, _f_inicio, f_fin} -> f_fin >= corte end)
  end

  @doc """
  Aplica la unión de conjuntos (CvRDT G-Set) con registros recibidos de otros nodos.
  Descarta entradas vencidas y no re-difunde los datos recibidos.
  """
  def merge_registros(registros, hoy \\ Date.utc_today()) when is_list(registros) do
    corte = hoy |> Date.add(-1) |> Date.to_iso8601()

    for {_ruta, _usr, _f_inicio, f_fin} = tupla <- registros, f_fin >= corte do
      :ets.insert(@tab_alertas, tupla)
    end

    :ok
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
