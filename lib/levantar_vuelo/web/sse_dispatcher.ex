defmodule LevantarVuelo.Web.SseDispatcher do
  @moduledoc """
  Consumidor de eventos del bus distribuido `:pg` (Patrón Fan-out on Write).

  Desacopla la persistencia de las conexiones vivas:
  - Escucha el tópico :cluster_eventos de :pg.
  - Al recibir eventos de vuelos (publicación o cierre), consulta `Suscripciones`.
  - Registra la notificación en `Notificaciones` (Add-set del 2P-Set).
  - Despacha el mensaje por RAM a los sockets conectados registrados en `SseRegistry`.
  """

  use GenServer

  alias LevantarVuelo.Store.Suscripciones
  alias LevantarVuelo.Store.Notificaciones

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Publica un evento directamente en el bus de :pg para ser procesado por todos los despachadores.
  """
  def publicar_evento(evento) do
    members = :pg.get_members(:pg, :cluster_eventos)
    for pid <- members, do: send(pid, {:evento_cluster, evento})
    :ok
  end

  # ============================================================================
  # Callbacks del GenServer
  # ============================================================================

  @impl true
  def init(_opts) do
    :pg.join(:pg, :cluster_eventos, self())
    {:ok, %{}}
  end

  @impl true
  def handle_info({:evento_cluster, {:vuelo_publicado, vuelo}}, state) do
    suscriptores =
      Suscripciones.buscar_suscriptores(vuelo.origen, vuelo.destino, vuelo.fecha_hora)

    timestamp =
      Map.get(vuelo, :publicado_en) ||
        Map.get(vuelo, "publicado_en") ||
        System.system_time(:millisecond)

    # El aviso de publicación deja de tener sentido cuando termina la oferta
    expira_en = timestamp + (vuelo.tiempo_oferta_ms || 0) + Notificaciones.retencion_ms()

    for usuario_id <- suscriptores do
      notif = %{
        id: "notif_pub_#{vuelo.id}_#{usuario_id}",
        usuario_id: usuario_id,
        tipo: "vuelo_publicado",
        vuelo_id: vuelo.id,
        origen: vuelo.origen,
        destino: vuelo.destino,
        tipo_avion: vuelo.tipo_avion,
        fecha_hora: vuelo.fecha_hora,
        tiempo_oferta_ms: vuelo.tiempo_oferta_ms,
        disponibles: vuelo.disponibles,
        timestamp: timestamp,
        expira_en: expira_en
      }

      case Notificaciones.registrar_recibida(notif) do
        {:ok, :nueva} -> despachar_a_registry(usuario_id, notif)
        _ -> :ok
      end
    end

    {:noreply, state}
  end

  def handle_info({:evento_cluster, {:vuelo_agotado, vuelo}}, state) do
    despachar_cierre(vuelo, "agotado")
    {:noreply, state}
  end

  def handle_info({:evento_cluster, {:vuelo_expirado, vuelo}}, state) do
    despachar_cierre(vuelo, "expirado")
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ============================================================================
  # Helpers privados
  # ============================================================================

  defp despachar_cierre(vuelo, motivo) do
    # Notificamos a los interesados en la ruta que coinciden con la fecha/mes
    destinatarios =
      Suscripciones.buscar_suscriptores(vuelo.origen, vuelo.destino, vuelo.fecha_hora)

    timestamp =
      Map.get(vuelo, :cerrado_en) ||
        Map.get(vuelo, "cerrado_en") ||
        System.system_time(:millisecond)

    # El aviso de cierre se conserva un margen para quien se reconecta poco después
    expira_en = timestamp + Notificaciones.retencion_ms()

    for usuario_id <- destinatarios do
      notif = %{
        id: "notif_cierre_#{vuelo.id}_#{motivo}_#{usuario_id}",
        usuario_id: usuario_id,
        tipo: "vuelo_cerrado",
        motivo: motivo,
        vuelo_id: vuelo.id,
        origen: vuelo.origen,
        destino: vuelo.destino,
        tipo_avion: vuelo.tipo_avion,
        fecha_hora: vuelo.fecha_hora,
        timestamp: timestamp,
        expira_en: expira_en
      }

      case Notificaciones.registrar_recibida(notif) do
        {:ok, :nueva} -> despachar_a_registry(usuario_id, notif)
        _ -> :ok
      end
    end
  end

  @doc """
  Despacha un evento SSE al registro local SseRegistry si el usuario está conectado a este nodo.
  """
  def despachar_a_registry(usuario_id, notificacion) do
    if GenServer.whereis(LevantarVuelo.SseRegistry) do
      Registry.dispatch(LevantarVuelo.SseRegistry, to_string(usuario_id), fn entries ->
        for {pid, _val} <- entries do
          send(pid, {:sse_event, notificacion})
        end
      end)
    end
  rescue
    ArgumentError -> :ok
  end
end
