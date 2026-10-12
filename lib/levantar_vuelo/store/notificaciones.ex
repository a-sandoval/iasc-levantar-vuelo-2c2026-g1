defmodule LevantarVuelo.Store.Notificaciones do
  @moduledoc """
  Repositorio de Dominio para notificaciones aplicando la semántica CvRDT (2P-Set).

  Encapsula el acceso a las tablas :ets `:notificaciones_recibidas` y `:notificaciones_leidas`.
  La consulta de pendientes resuelve la resta de conjuntos: Pendientes = Recibidas \\ Leídas.
  """

  @tab_recibidas :notificaciones_recibidas
  @tab_leidas :notificaciones_leidas

  @doc """
  Inserta una notificación generada en el conjunto de recibidas (Add-set).
  """
  def registrar_recibida(notificacion) do
    id = to_string(notificacion.id)
    usuario_id = to_string(notificacion.usuario_id)
    timestamp = System.system_time(:millisecond)

    orden = System.unique_integer([:monotonic])

    :ets.insert(@tab_recibidas, {id, usuario_id, notificacion, timestamp, orden})
    :ok
  end

  @doc """
  Marca una notificación como leída insertando su tombstone en el conjunto de leídas (Remove-set).
  """
  def marcar_leida(notificacion_id, usuario_id) do
    id = to_string(notificacion_id)
    usr = to_string(usuario_id)
    timestamp = System.system_time(:millisecond)

    :ets.insert(@tab_leidas, {id, usr, timestamp})
    :ok
  end

  @doc """
  Calcula las notificaciones pendientes de un usuario aplicando la resta CvRDT del 2P-Set:
  Pendientes = Recibidas(usuario) \\ Leídas(usuario)
  """
  def obtener_pendientes(usuario_id) do
    usr = to_string(usuario_id)

    # 1. Obtener todas las notificaciones recibidas para este usuario, en orden de registro
    recibidas =
      :ets.match_object(@tab_recibidas, {:_, usr, :_, :_, :_})
      |> Enum.sort_by(fn {_id, _usr, _notif, _ts, orden} -> orden end)
      |> Enum.map(fn {id, _usr, notif, _ts, _orden} -> {id, notif} end)

    # 2. Obtener IDs leídos para este usuario
    leidos =
      :ets.match_object(@tab_leidas, {:_, usr, :_})
      |> Enum.map(fn {id, _usr, _ts} -> id end)
      |> MapSet.new()

    # 3. Resta de conjuntos (A \\ B)
    recibidas
    |> Enum.reject(fn {id, _notif} -> MapSet.member?(leidos, id) end)
    |> Enum.map(fn {_id, notif} -> notif end)
  end
end
