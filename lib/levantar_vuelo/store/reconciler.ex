defmodule LevantarVuelo.Store.Reconciler do
  @moduledoc """
  Motor de Reconciliación, Difusión y Anti-Entropy para el Data Store AP (Leaderless).

  Garantiza la convergencia del estado en memoria (ETS) entre todos los nodos del clúster:
  1. Camino Rápido (Difusión asíncrona de Deltas):
     - Al ocurrir una mutación local (crear alerta, recibir/leer notificación, archivar vuelo),
       se envía un mensaje asíncrono a todos los `Reconciler` remotos por `:pg`.
     - La recepción de deltas aplica el merge CvRDT directamente y nunca re-difunde (anti-looping).
  2. Camino Reactivo (Handshake con `:pg.monitor`):
     - Monitorea el grupo `:store_reconcilers`. Cuando un nodo nuevo levanta o se cura un netsplit,
       detecta el `:join` e intercambia un snapshot completo Push-Pull inmediatamente.
  3. Camino Periódico (Gossip Anti-Entropy con Jitter):
     - Periódicamente selecciona 1 peer remoto al azar y realiza un intercambio Push-Pull bidireccional.
     - Aplica variación aleatoria en el timer (jitter ± 20%) para evitar sincronización de ráfagas.
  """

  use GenServer

  alias LevantarVuelo.Store.Suscripciones
  alias LevantarVuelo.Store.Notificaciones
  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.Store.VuelosRespaldo

  @grupo_pg :store_reconcilers
  @intervalo_defecto_ms 5_000

  # ============================================================================
  # API Cliente
  # ============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Difunde un delta a todos los procesos Reconciler en nodos remotos vía `:pg`.
  Se ejecuta directamente en el proceso del llamador para no congestionar la bandeja de Reconciler.
  """
  def difundir(delta) do
    case :pg.get_members(:pg, @grupo_pg) do
      members when is_list(members) ->
        for pid <- members, node(pid) != node() do
          send(pid, {:replicar_delta, delta})
        end

        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Exporta un snapshot completo de todas las tablas CvRDT del nodo local.
  """
  def exportar_snapshot_local do
    %{
      alertas: Suscripciones.exportar_vigentes(),
      notificaciones: Notificaciones.exportar_vigentes(),
      historicos: VuelosHistoricos.exportar_todos(),
      respaldos: VuelosRespaldo.exportar_todos()
    }
  end

  @doc """
  Aplica un snapshot completo remoto siguiendo el orden estricto de precedencia:
  1. Alertas
  2. Vuelos Históricos (Remove-Set de respaldos)
  3. Vuelos Respaldo (filtrando los que ya están en históricos)
  4. Notificaciones recibidas y leídas con extensión de TTL
  """
  def aplicar_snapshot(snapshot) when is_map(snapshot) do
    # 1. Alertas (G-Set)
    if alertas = snapshot[:alertas] || snapshot["alertas"] do
      Suscripciones.merge_registros(alertas)
    end

    # 2. Vuelos Históricos (SIEMPRE antes que respaldos)
    if historicos = snapshot[:historicos] || snapshot["historicos"] do
      VuelosHistoricos.merge_registros(historicos)
    end

    # 3. Vuelos Respaldo
    if respaldos = snapshot[:respaldos] || snapshot["respaldos"] do
      VuelosRespaldo.merge_registros(respaldos)
    end

    # 4. Notificaciones recibidas y leídas
    if notifs = snapshot[:notificaciones] || snapshot["notificaciones"] do
      if recibidas = notifs[:recibidas] || notifs["recibidas"],
        do: Notificaciones.merge_recibidas(recibidas)

      if leidas = notifs[:leidas] || notifs["leidas"],
        do: Notificaciones.merge_leidas(leidas)
    end

    :ok
  end

  # ============================================================================
  # Callbacks del GenServer
  # ============================================================================

  @impl true
  def init(_opts) do
    intervalo =
      Application.get_env(:levantar_vuelo, :anti_entropy_intervalo_ms, @intervalo_defecto_ms)

    # 1. Monitoreo de altas/bajas en el grupo distribuido :pg
    {ref, pids_existentes} = :pg.monitor(:pg, @grupo_pg)

    # 2. Incorporación de este proceso al grupo
    :pg.join(:pg, @grupo_pg, self())

    # 3. Handshake inicial si ya existen nodos en el clúster
    remotos = Enum.filter(pids_existentes, &(node(&1) != node()))

    unless Enum.empty?(remotos) do
      peer = Enum.random(remotos)
      send(peer, {:anti_entropy_request, self(), exportar_snapshot_local()})
    end

    # 4. Programación del tick periódico Gossip con Jitter
    timer_ref = programar_tick(intervalo)

    {:ok,
     %{
       monitor_ref: ref,
       intervalo: intervalo,
       timer_ref: timer_ref
     }}
  end

  @impl true
  def handle_info({ref, :join, @grupo_pg, nuevos_pids}, %{monitor_ref: ref} = state) do
    # Handshake reactivo dirigido exclusivamente a los nuevos PIDs remotos
    for pid <- nuevos_pids, node(pid) != node() do
      send(pid, {:anti_entropy_request, self(), exportar_snapshot_local()})
    end

    {:noreply, state}
  end

  def handle_info({ref, :leave, @grupo_pg, _pids}, %{monitor_ref: ref} = state) do
    {:noreply, state}
  end

  def handle_info({:replicar_delta, delta}, state) do
    # Aplicación local del delta sin re-difundir (anti-looping estricto)
    case delta do
      {:alerta, tupla} ->
        Suscripciones.merge_registros([tupla])

      {:notif_recibida, tupla} ->
        Notificaciones.merge_recibidas([tupla])

      {:notif_leida, tupla} ->
        Notificaciones.merge_leidas([tupla])

      {:vuelo_historico, tupla} ->
        VuelosHistoricos.merge_registros([tupla])

      {:vuelo_respaldo, tupla} ->
        VuelosRespaldo.merge_registros([tupla])

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({:anti_entropy_request, from_pid, remote_snapshot}, state) do
    aplicar_snapshot(remote_snapshot)
    send(from_pid, {:anti_entropy_response, exportar_snapshot_local()})
    {:noreply, state}
  end

  def handle_info({:anti_entropy_response, remote_snapshot}, state) do
    aplicar_snapshot(remote_snapshot)
    {:noreply, state}
  end

  def handle_info(:anti_entropy_tick, state) do
    remotos =
      case :pg.get_members(:pg, @grupo_pg) do
        members when is_list(members) -> Enum.filter(members, &(node(&1) != node()))
        _ -> []
      end

    unless Enum.empty?(remotos) do
      peer_aleatorio = Enum.random(remotos)
      send(peer_aleatorio, {:anti_entropy_request, self(), exportar_snapshot_local()})
    end

    timer_ref = programar_tick(state.intervalo)
    {:noreply, %{state | timer_ref: timer_ref}}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ============================================================================
  # Helpers privados
  # ============================================================================

  defp programar_tick(intervalo) do
    # Jitter ± 20% para desincronizar los ticks y evitar thundering herd
    min_int = max(500, trunc(intervalo * 0.8))
    max_int = max(min_int + 1, trunc(intervalo * 1.2))
    delta = max_int - min_int
    jitter_ms = min_int + :rand.uniform(delta)

    Process.send_after(self(), :anti_entropy_tick, jitter_ms)
  end
end
