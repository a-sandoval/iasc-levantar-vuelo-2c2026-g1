defmodule LevantarVuelo.Store.Notificaciones do
  @moduledoc """
  Repositorio de Dominio para notificaciones aplicando la semántica CvRDT (2P-Set).

  Encapsula el acceso a las tablas :ets `:notificaciones_recibidas` y `:notificaciones_leidas`.
  La consulta de pendientes resuelve la resta de conjuntos: Pendientes = Recibidas \\ Leídas.

  Garbage Collection: cada notificación lleva su instante de vencimiento (`expira_en`, en
  milisegundos de reloj de sistema) y su marca de leída hereda el mismo valor. Una entrada
  vencida se ignora en las lecturas y `limpiar_vencidas/1` la elimina de ambas tablas. Como
  la regla depende solo de un dato que viaja con la notificación, es segura para un 2P-Set:
  borrar la marca de leída no puede "revivir" la notificación, porque ya está vencida.
  """

  @tab_recibidas :notificaciones_recibidas
  @tab_leidas :notificaciones_leidas

  @retencion_por_defecto_ms 600_000

  @doc """
  Tiempo que una notificación sigue disponible después de que deja de tener sentido
  (configurable con `config :levantar_vuelo, retencion_notificaciones_ms: ...`).
  """
  def retencion_ms do
    Application.get_env(:levantar_vuelo, :retencion_notificaciones_ms, @retencion_por_defecto_ms)
  end

  @doc """
  Inserta una notificación generada en el conjunto de recibidas (Add-set).
  Si no trae `:expira_en`, vence pasado el tiempo de retención desde ahora.
  """
  def registrar_recibida(notificacion) do
    id = to_string(notificacion.id)
    usuario_id = to_string(notificacion.usuario_id)
    timestamp = System.system_time(:millisecond)
    orden = System.unique_integer([:monotonic])
    expira_en = Map.get(notificacion, :expira_en) || timestamp + retencion_ms()

    :ets.insert(@tab_recibidas, {id, usuario_id, notificacion, timestamp, orden, expira_en})
    :ok
  end

  @doc """
  Marca una notificación como leída insertando su tombstone en el conjunto de leídas (Remove-set).
  El tombstone vence junto con la notificación que marca.
  """
  def marcar_leida(notificacion_id, usuario_id) do
    id = to_string(notificacion_id)
    usr = to_string(usuario_id)
    timestamp = System.system_time(:millisecond)

    expira_en =
      case :ets.lookup(@tab_recibidas, id) do
        [{_id, _usr, _notif, _ts, _orden, expira_en}] -> expira_en
        [] -> timestamp + retencion_ms()
      end

    :ets.insert(@tab_leidas, {id, usr, timestamp, expira_en})
    :ok
  end

  @doc """
  Calcula las notificaciones pendientes de un usuario aplicando la resta CvRDT del 2P-Set:
  Pendientes = Recibidas(usuario) \\ Leídas(usuario)

  Las devuelve en el orden en que fueron registradas y omite las vencidas, se hayan
  limpiado o no.
  """
  def obtener_pendientes(usuario_id, ahora \\ System.system_time(:millisecond)) do
    usr = to_string(usuario_id)

    # 1. Obtener las notificaciones vigentes recibidas para este usuario, en orden de registro
    recibidas =
      :ets.match_object(@tab_recibidas, {:_, usr, :_, :_, :_, :_})
      |> Enum.filter(fn {_id, _usr, _notif, _ts, _orden, expira_en} -> expira_en > ahora end)
      |> Enum.sort_by(fn {_id, _usr, _notif, _ts, orden, _expira_en} -> orden end)
      |> Enum.map(fn {id, _usr, notif, _ts, _orden, _expira_en} -> {id, notif} end)

    # 2. Obtener IDs leídos para este usuario
    leidos =
      :ets.match_object(@tab_leidas, {:_, usr, :_, :_})
      |> Enum.map(fn {id, _usr, _ts, _expira_en} -> id end)
      |> MapSet.new()

    # 3. Resta de conjuntos (A \\ B)
    recibidas
    |> Enum.reject(fn {id, _notif} -> MapSet.member?(leidos, id) end)
    |> Enum.map(fn {_id, notif} -> notif end)
  end

  @doc """
  Elimina de ambas tablas las entradas vencidas a `ahora`.
  Retorna cuántas notificaciones y cuántas marcas de leída se eliminaron.
  """
  def limpiar_vencidas(ahora \\ System.system_time(:millisecond)) do
    recibidas =
      :ets.select_delete(@tab_recibidas, [
        {{:_, :_, :_, :_, :_, :"$1"}, [{:"=<", :"$1", ahora}], [true]}
      ])

    leidas =
      :ets.select_delete(@tab_leidas, [
        {{:_, :_, :_, :"$1"}, [{:"=<", :"$1", ahora}], [true]}
      ])

    %{recibidas: recibidas, leidas: leidas}
  end
end
