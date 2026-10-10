defmodule LevantarVuelo.Vuelo do
  @moduledoc """
  Actor OTP (GenServer) y Fachada de Dominio para el ciclo de vida de vuelos.

  Responsabilidades:
  1. Fachada de Casos de Uso (Client API de alto nivel):
     - `Vuelo.publicar/1`: asigna ID en frontera, levanta el proceso en `VuelosSupervisor` y notifica por SSE.
     - `Vuelo.comprar/4`: compra atómica con metadata en frontera y Two-Step Fallback (memoria activa -> histórico en ETS).
     - `Vuelo.obtener/1`: consulta Two-Step Fallback (memoria activa -> histórico en ETS -> 404).
     - `Vuelo.listar/0`: catálogo unificado de vuelos activos e históricos.
     - `Vuelo.crear_alerta/3` y `Vuelo.listar_alertas/1`: repositorio G-Set de suscripciones.

  2. Imperative Shell (Actor GenServer por vuelo individual):
     - Custodia en RAM la máquina de estados pura `LevantarVuelo.Vuelo.Core`.
     - Serializa compras concurrentes en su mailbox (evita condiciones de carrera y sobreventas).
     - Publica su ubicación transparente en :pg (`:vuelos_activos` y `{:vuelo, id}`).
     - Temporizador monotónico de oferta con `Process.send_after/3`.
     - Graceful Exit ante :agotado o :expirado volcando al histórico en ETS y emitiendo broadcast.
  """

  use GenServer, restart: :transient

  alias LevantarVuelo.Vuelo.Core
  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.Store.Suscripciones
  alias LevantarVuelo.VuelosSupervisor
  alias LevantarVuelo.Web.SseDispatcher

  # ============================================================================
  # 1. API Pública de Alto Nivel (Casos de Uso del Dominio)
  # ============================================================================

  @doc """
  Publica un nuevo vuelo: valida requerimientos, asigna ID en frontera si falta,
  inicia el actor bajo `VuelosSupervisor` y emite el evento al bus SSE.
  """
  def publicar(params) when is_map(params) do
    origen = params["origen"] || params[:origen]
    destino = params["destino"] || params[:destino]
    tipo_avion = params["tipo_avion"] || params[:tipo_avion]
    fecha_hora = params["fecha_hora"] || params[:fecha_hora]
    asientos = params["asientos"] || params[:asientos]
    tiempo_oferta_ms = params["tiempo_oferta_ms"] || params[:tiempo_oferta_ms]

    if is_binary(origen) and origen != "" and
         is_binary(destino) and destino != "" and
         is_binary(tipo_avion) and tipo_avion != "" and
         is_binary(fecha_hora) and fecha_hora != "" and
         is_map(asientos) and
         is_integer(tiempo_oferta_ms) and tiempo_oferta_ms > 0 do
      id =
        case params["id"] || params[:id] do
          val when is_binary(val) and val != "" -> val
          _ -> generar_id()
        end

      cond do
        donde_esta(id) != :error ->
          {:error, :vuelo_ya_existe}

        match?({:ok, _}, VuelosHistoricos.obtener(id)) ->
          {:error, :vuelo_ya_existe}

        true ->
          vuelo_params =
            params
            |> Map.put("id", id)
            |> Map.put(:id, id)

          case VuelosSupervisor.iniciar_vuelo(vuelo_params) do
            {:ok, pid} ->
              estado_core = estado(pid)
              SseDispatcher.publicar_evento({:vuelo_publicado, estado_core})
              {:ok, estado_core}

            {:error, reason} ->
              {:error, reason}
          end
      end
    else
      {:error, :parametros_invalidos}
    end
  end

  @doc """
  Realiza la compra atómica de un asiento resolviendo el Two-Step Fallback.
  """
  def comprar(vuelo_id, usuario_id, tipo_asiento \\ "ventana", idempotency_key \\ nil) do
    if vuelo_id && usuario_id do
      metadata = %{
        compra_id: idempotency_key || "compra_#{vuelo_id}_#{System.unique_integer([:positive])}",
        timestamp: System.system_time(:millisecond)
      }

      # 1. Hot Path: consultar proceso vivo en :pg
      case donde_esta(vuelo_id) do
        {:ok, pid} ->
          case reservar(pid, usuario_id, tipo_asiento, idempotency_key, metadata) do
            {:ok, compra} ->
              {:ok, compra}

            {:error, :sin_cupo_del_tipo} ->
              {:error, :sin_cupo_del_tipo}

            {:error, :vuelo_agotado} ->
              {:error, :vuelo_agotado}

            {:error, :vuelo_expirado} ->
              {:error, :vuelo_expirado}

            {:error, :no_activo} ->
              # El proceso finalizó justo durante la llamada -> Two-Step Fallback
              fallback_historico(vuelo_id)
          end

        :error ->
          # No existe proceso vivo -> Two-Step Fallback hacia ETS
          fallback_historico(vuelo_id)
      end
    else
      {:error, :parametros_invalidos}
    end
  end

  @doc """
  Consulta el estado de un vuelo con Two-Step Fallback:
  1. Si vive en memoria activa, retorna `{:ok, :memoria_activa, estado}`.
  2. Si finalizó, retorna `{:ok, :historico_ets, historico}`.
  3. Si no existe, retorna `{:error, :vuelo_no_encontrado}`.
  """
  def obtener(vuelo_id) do
    case donde_esta(vuelo_id) do
      {:ok, pid} ->
        try do
          {:ok, :memoria_activa, estado(pid)}
        catch
          _, _ -> buscar_en_historico(vuelo_id)
        end

      :error ->
        buscar_en_historico(vuelo_id)
    end
  end

  @doc """
  Retorna el catálogo unificado de vuelos activos en RAM e históricos en ETS.
  """
  def listar do
    pids = :pg.get_members(:pg, :vuelos_activos)

    activos =
      pids
      |> Enum.map(fn pid ->
        try do
          estado(pid)
        catch
          _, _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    historicos = VuelosHistoricos.listar()

    %{
      vuelos_activos: activos,
      vuelos_historicos: historicos,
      total_activos: length(activos),
      total_historicos: length(historicos)
    }
  end

  @doc """
  Crea una alerta de ruta y rango de fechas [fecha_inicio, fecha_fin] para un usuario en Suscripciones.
  """
  def crear_alerta(usuario_id, origen, destino, fecha_inicio, fecha_fin) do
    valido? =
      is_binary(usuario_id) and usuario_id != "" and
        is_binary(origen) and origen != "" and
        is_binary(destino) and destino != "" and
        is_binary(fecha_inicio) and fecha_inicio != "" and
        is_binary(fecha_fin) and fecha_fin != "" and
        fecha_inicio <= fecha_fin

    if valido? do
      Suscripciones.guardar(usuario_id, origen, destino, fecha_inicio, fecha_fin)

      {:ok,
       %{
         usuario_id: to_string(usuario_id),
         ruta: %{origen: origen, destino: destino},
         fecha_inicio: fecha_inicio,
         fecha_fin: fecha_fin
       }}
    else
      {:error, :parametros_invalidos}
    end
  end

  @doc """
  Lista todas las alertas y rutas seguidas por un usuario.
  """
  def listar_alertas(usuario_id) do
    if usuario_id && usuario_id != "" do
      {:ok, Suscripciones.listar_por_usuario(usuario_id)}
    else
      {:error, :parametro_faltante}
    end
  end

  # ============================================================================
  # 2. API Cliente del Proceso Actor (GenServer)
  # ============================================================================

  @doc """
  Inicia el actor de un vuelo supervisado.
  """
  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs)
  end

  @doc """
  Devuelve el estado actual del vuelo en memoria RAM.
  """
  def estado(vuelo) do
    GenServer.call(vuelo, :estado)
  end

  @doc """
  Ejecuta una compra atómica de asiento sobre el vuelo.
  Si el proceso finalizó ordenadamente o ya no existe, retorna `{:error, :no_activo}`.
  """
  def reservar(vuelo, usuario_id, tipo_asiento \\ :ventana, idempotency_key \\ nil, metadata \\ %{}) do
    try do
      GenServer.call(vuelo, {:reservar, usuario_id, tipo_asiento, idempotency_key, metadata})
    catch
      :exit, {:noproc, _} ->
        {:error, :no_activo}

      :exit, {:normal, _} ->
        {:error, :no_activo}
    end
  end

  @doc """
  Location Transparency: Localiza el PID del proceso de un vuelo en el clúster a través de :pg.
  Retorna {:ok, pid} o :error.
  """
  def donde_esta(vuelo_id) do
    case :pg.get_members(:pg, {:vuelo, to_string(vuelo_id)}) do
      [pid | _] -> {:ok, pid}
      [] -> :error
    end
  end

  # ============================================================================
  # 3. Callbacks del GenServer
  # ============================================================================

  @impl true
  def init(attrs) do
    # El core puro asume que los IDs ya fueron inyectados desde la frontera
    core = Core.new(attrs)

    # Inscribe su PID en los grupos distribuidos de :pg
    :pg.join(:pg, :vuelos_activos, self())
    :pg.join(:pg, {:vuelo, to_string(core.id)}, self())

    # Temporizador monotónico de expiración
    tiempo_oferta_ms =
      attrs[:tiempo_oferta_ms] ||
        attrs["tiempo_oferta_ms"] ||
        attrs[:tiempo_oferta] ||
        attrs["tiempo_oferta"]

    timer_ref =
      if is_integer(tiempo_oferta_ms) and tiempo_oferta_ms > 0 do
        Process.send_after(self(), :timeout_expiracion, tiempo_oferta_ms)
      else
        nil
      end

    {:ok, %{core: core, timer_ref: timer_ref, tiempo_oferta_ms: tiempo_oferta_ms}}
  end

  @impl true
  def handle_call(:estado, _from, state) do
    {:reply, state.core, state}
  end

  def handle_call({:reservar, usuario_id, tipo_asiento, idempotency_key, metadata}, _from, state) do
    case Core.comprar_asiento(state.core, usuario_id, tipo_asiento, idempotency_key, metadata) do
      {:ok, compra, %Core{estado: :agotado} = nuevo_core} ->
        # El vuelo agotó todos sus asientos: vuelco al histórico y broadcast
        cancelar_timer(state.timer_ref)
        VuelosHistoricos.guardar(nuevo_core)
        emitir_broadcast({:vuelo_agotado, nuevo_core})

        # Responde al cliente y termina ordenadamente (Graceful exit)
        {:stop, :normal, {:ok, compra}, %{state | core: nuevo_core, timer_ref: nil}}

      {:ok, compra, nuevo_core} ->
        # Compra exitosa y quedan asientos disponibles
        {:reply, {:ok, compra}, %{state | core: nuevo_core}}

      {:error, motivo, nuevo_core} ->
        {:reply, {:error, motivo}, %{state | core: nuevo_core}}
    end
  end

  @impl true
  def handle_info(:timeout_expiracion, state) do
    {:ok, core_expirado} = Core.expirar(state.core)

    VuelosHistoricos.guardar(core_expirado)
    emitir_broadcast({:vuelo_expirado, core_expirado})

    {:stop, :normal, %{state | core: core_expirado, timer_ref: nil}}
  end

  @impl true
  def terminate(_reason, _state) do
    # :pg utiliza monitores Erlang internos y desinscribe automáticamente los PIDs terminados.
    # El snapshot final ya fue persistido en VuelosHistoricos antes de retornar {:stop, :normal}.
    :ok
  end

  # ============================================================================
  # 4. Helpers privados
  # ============================================================================

  defp cancelar_timer(nil), do: :ok
  defp cancelar_timer(ref), do: Process.cancel_timer(ref)

  defp emitir_broadcast(evento) do
    # Se emite al grupo distribuido :cluster_eventos de :pg
    members = :pg.get_members(:pg, :cluster_eventos)
    for pid <- members, do: send(pid, {:evento_cluster, evento})
    :ok
  end

  defp fallback_historico(vuelo_id) do
    case VuelosHistoricos.obtener(vuelo_id) do
      {:ok, historico} ->
        {:error, :vuelo_finalizado, historico[:estado] || historico["estado"]}

      :error ->
        {:error, :vuelo_no_encontrado}
    end
  end

  defp buscar_en_historico(vuelo_id) do
    case VuelosHistoricos.obtener(vuelo_id) do
      {:ok, historico} ->
        {:ok, :historico_ets, historico}

      :error ->
        {:error, :vuelo_no_encontrado}
    end
  end

  defp generar_id do
    "VUE-" <> (:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower))
  end
end
