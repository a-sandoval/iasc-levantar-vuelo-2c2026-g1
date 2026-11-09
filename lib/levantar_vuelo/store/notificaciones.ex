defmodule LevantarVuelo.Store.Notificaciones do
  @moduledoc """
  Repositorio de Dominio para notificaciones aplicando la semántica CvRDT (2P-Set).

  Encapsula el acceso a las tablas :ets `:notificaciones_recibidas` y `:notificaciones_leidas`.
  La consulta de pendientes resuelve la resta de conjuntos: Pendientes = Recibidas \\ Leídas.

  Garbage Collection y Convergencia CvRDT:
  - Cada notificación deriva su instante de vencimiento (`expira_en`, en milisegundos de reloj
    de sistema) a partir del evento canónico, garantizando determinismo entre réplicas.
  - La marca de leída (tombstone) hereda el mismo vencimiento. Se aplica extensión bidireccional
    de TTL para asegurar que un tombstone nunca venza antes que la notificación que cancela,
    independientemente del orden de llegada de los mensajes por la red.
  - Una entrada vencida se ignora en las lecturas y `limpiar_vencidas/1` la elimina de ambas tablas.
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
  Aplica el Join CvRDT determinista:
  - Retorna `{:ok, :nueva}` si no existía, insertando y difundiendo el delta a otros nodos.
  - Retorna `{:ok, :actualizada}` si ya existía pero con vencimiento mayor (extensión de TTL).
  - Retorna `:noop` si ya existía con vencimiento igual o mayor.
  """
  def registrar_recibida(notificacion) do
    id = to_string(notificacion.id)
    usuario_id = to_string(notificacion.usuario_id)
    timestamp = Map.get(notificacion, :timestamp) || System.system_time(:millisecond)
    orden = Map.get(notificacion, :orden) || System.unique_integer([:monotonic])
    expira_en = Map.get(notificacion, :expira_en) || timestamp + retencion_ms()

    tupla = {id, usuario_id, notificacion, timestamp, orden, expira_en}

    case :ets.lookup(@tab_recibidas, id) do
      [] ->
        :ets.insert(@tab_recibidas, tupla)

        # Extensión de tombstone si ya existía en leídas (llegada fuera de orden)
        leida? =
          case :ets.lookup(@tab_leidas, id) do
            [{^id, ^usuario_id, ts_leida, exp_leida}] ->
              if expira_en > exp_leida do
                :ets.insert(@tab_leidas, {id, usuario_id, ts_leida, expira_en})
              end

              true

            [] ->
              false
          end

        LevantarVuelo.Store.Reconciler.difundir({:notif_recibida, tupla})

        if leida?, do: {:ok, :ya_leida}, else: {:ok, :nueva}

      [{^id, _usr, _notif, _ts, _ord, exp_actual}] ->
        if expira_en > exp_actual do
          :ets.insert(@tab_recibidas, tupla)

          case :ets.lookup(@tab_leidas, id) do
            [{^id, ^usuario_id, ts_leida, exp_leida}] when expira_en > exp_leida ->
              :ets.insert(@tab_leidas, {id, usuario_id, ts_leida, expira_en})

            _ ->
              :ok
          end

          {:ok, :actualizada}
        else
          :noop
        end
    end
  end

  @doc """
  Marca una notificación como leída insertando su tombstone en el conjunto de leídas (Remove-set).
  Aplica extensión bidireccional de TTL con la notificación en `@tab_recibidas` si existe.
  """
  def marcar_leida(notificacion_id, usuario_id) do
    id = to_string(notificacion_id)
    usr = to_string(usuario_id)
    timestamp = System.system_time(:millisecond)

    exp_recibida =
      case :ets.lookup(@tab_recibidas, id) do
        [{_id, _usr, _notif, _ts, _orden, exp}] -> exp
        [] -> nil
      end

    exp_leida_actual =
      case :ets.lookup(@tab_leidas, id) do
        [{_id, _usr, _ts, exp}] -> exp
        [] -> nil
      end

    expira_final =
      case {exp_recibida, exp_leida_actual} do
        {nil, nil} -> timestamp + retencion_ms()
        {nil, exp_l} -> max(exp_l, timestamp + retencion_ms())
        {exp_r, nil} -> exp_r
        {exp_r, exp_l} -> max(exp_r, exp_l)
      end

    tupla = {id, usr, timestamp, expira_final}
    :ets.insert(@tab_leidas, tupla)
    LevantarVuelo.Store.Reconciler.difundir({:notif_leida, tupla})

    :ok
  end

  @doc """
  Calcula las notificaciones pendientes de un usuario aplicando la resta CvRDT del 2P-Set:
  Pendientes = Recibidas(usuario) \\ Leídas(usuario)

  Ordena determinísticamente por `{timestamp, orden, id}` y omite las vencidas, se hayan
  limpiado o no.
  """
  def obtener_pendientes(usuario_id, ahora \\ System.system_time(:millisecond)) do
    usr = to_string(usuario_id)

    # 1. Obtener las notificaciones vigentes recibidas para este usuario, ordenadas determinísticamente
    recibidas =
      :ets.match_object(@tab_recibidas, {:_, usr, :_, :_, :_, :_})
      |> Enum.filter(fn {_id, _usr, _notif, _ts, _orden, expira_en} -> expira_en > ahora end)
      |> Enum.sort_by(fn {id, _usr, _notif, ts, orden, _expira_en} -> {ts, orden, id} end)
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
  Exporta las notificaciones vigentes a `ahora`.
  """
  def exportar_vigentes(ahora \\ System.system_time(:millisecond)) do
    recibidas =
      :ets.tab2list(@tab_recibidas)
      |> Enum.filter(fn {_id, _usr, _notif, _ts, _orden, expira_en} -> expira_en > ahora end)

    leidas =
      :ets.tab2list(@tab_leidas)
      |> Enum.filter(fn {_id, _usr, _ts, expira_en} -> expira_en > ahora end)

    %{recibidas: recibidas, leidas: leidas}
  end

  @doc """
  Aplica el Join CvRDT de notificaciones recibidas provenientes de otro nodo.
  Si la notificación es nueva y no tiene tombstone, la despacha a SseRegistry local.
  No re-difunde los registros recibidos.
  """
  def merge_recibidas(registros, ahora \\ System.system_time(:millisecond))
      when is_list(registros) do
    for {id, usuario_id, notificacion, _timestamp, _orden, expira_en} = tupla <- registros,
        expira_en > ahora do
      case :ets.lookup(@tab_recibidas, id) do
        [] ->
          :ets.insert(@tab_recibidas, tupla)

          case :ets.lookup(@tab_leidas, id) do
            [{^id, ^usuario_id, ts_leida, exp_leida}] ->
              if expira_en > exp_leida do
                :ets.insert(@tab_leidas, {id, usuario_id, ts_leida, expira_en})
              end

            [] ->
              # Notificación nueva y no leída: despacho reactivo a sockets SSE conectados a este nodo
              LevantarVuelo.Web.SseDispatcher.despachar_a_registry(usuario_id, notificacion)
          end

        [{^id, _usr, _notif, _ts, _ord, exp_actual}] ->
          if expira_en > exp_actual do
            :ets.insert(@tab_recibidas, tupla)

            case :ets.lookup(@tab_leidas, id) do
              [{^id, ^usuario_id, ts_leida, exp_leida}] when expira_en > exp_leida ->
                :ets.insert(@tab_leidas, {id, usuario_id, ts_leida, expira_en})

              _ ->
                :ok
            end
          end
      end
    end

    :ok
  end

  @doc """
  Aplica el Join CvRDT de marcas de leídas (tombstones) provenientes de otro nodo.
  Aplica extensión de TTL contra `@tab_recibidas` y no re-difunde.
  """
  def merge_leidas(registros, ahora \\ System.system_time(:millisecond))
      when is_list(registros) do
    for {id, usr, timestamp, expira_en} <- registros, expira_en > ahora do
      exp_recibida =
        case :ets.lookup(@tab_recibidas, id) do
          [{_id, _usr, _notif, _ts, _orden, exp}] -> exp
          [] -> nil
        end

      exp_leida_actual =
        case :ets.lookup(@tab_leidas, id) do
          [{_id, _usr, _ts, exp}] -> exp
          [] -> nil
        end

      expira_final =
        [expira_en, exp_recibida, exp_leida_actual]
        |> Enum.reject(&is_nil/1)
        |> Enum.max()

      if is_nil(exp_leida_actual) or expira_final > exp_leida_actual do
        :ets.insert(@tab_leidas, {id, usr, timestamp, expira_final})
      end
    end

    :ok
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
