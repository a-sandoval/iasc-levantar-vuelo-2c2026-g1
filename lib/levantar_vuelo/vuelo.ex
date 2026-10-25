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
  alias LevantarVuelo.Store.VuelosRespaldo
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
         asientos_validos?(asientos) and
         is_integer(tiempo_oferta_ms) and tiempo_oferta_ms > 0 do
      id =
        case params["id"] || params[:id] do
          val when is_binary(val) and val != "" -> val
          _ -> generar_id()
        end

      cond do
        not fecha_hora_valida?(fecha_hora) ->
          {:error, :fecha_invalida}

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
            {:ok, _pid} ->
              # Con ofertas muy cortas el actor puede haber cerrado: se resuelve igual vía histórico
              with {:ok, _origen_datos, estado_vuelo} <- obtener(id) do
                ahora = System.system_time(:millisecond)
                evento_vuelo = Map.put(estado_vuelo, :publicado_en, ahora)
                SseDispatcher.publicar_evento({:vuelo_publicado, evento_vuelo})
                {:ok, estado_vuelo}
              end

            {:error, {:already_started, _pid}} ->
              # Otra publicación concurrente con el mismo ID ganó el registro único
              {:error, :vuelo_ya_existe}

            {:error, reason} ->
              {:error, reason}
          end
      end
    else
      {:error, :parametros_invalidos}
    end
  end

  @doc """
  Realiza la compra atómica de uno o más asientos resolviendo el Two-Step Fallback.

  El tercer argumento es la selección de asientos, en cualquiera de las formas de
  `Core.normalizar_seleccion/1`: un tipo (un asiento), `nil` (un asiento sin preferencia,
  el valor por defecto), un mapa `%{tipo => cantidad}` o una lista de ítems con `tipo_asiento`
  (puede ser `nil`) y `cantidad`. Se compran todos los asientos pedidos o ninguno.
  """
  def comprar(vuelo_id, usuario_id, tipo_asiento \\ nil, idempotency_key \\ nil) do
    if texto?(vuelo_id) and texto?(usuario_id) and
         (is_nil(idempotency_key) or texto?(idempotency_key)) do
      metadata = %{
        compra_id: idempotency_key || "compra_#{vuelo_id}_#{System.unique_integer([:positive])}",
        timestamp: System.system_time(:millisecond)
      }

      # 1. Hot Path: consultar proceso vivo en :pg
      case donde_esta(vuelo_id) do
        {:ok, pid} ->
          case reservar(pid, usuario_id, tipo_asiento, idempotency_key, metadata) do
            {:error, :no_activo} ->
              # El proceso finalizó justo durante la llamada -> Two-Step Fallback
              fallback_historico(vuelo_id, usuario_id, tipo_asiento, idempotency_key)

            resultado ->
              resultado
          end

        :error ->
          # No existe proceso vivo -> Two-Step Fallback hacia ETS
          fallback_historico(vuelo_id, usuario_id, tipo_asiento, idempotency_key)
      end
    else
      {:error, :parametros_invalidos}
    end
  end

  @doc """
  Describe una selección de asientos como lista de ítems `%{tipo_asiento:, cantidad:}`.
  """
  defdelegate detalle_solicitado(seleccion), to: Core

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
  Acepta un mapa de filtros opcionales: origen, destino, estado, min_ventana,
  min_pasillo, min_entre_asientos.
  """
  def listar(filtros \\ %{}) do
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
      |> Enum.filter(&aplicar_filtros(&1, filtros))

    historicos =
      VuelosHistoricos.listar()
      |> Enum.filter(&aplicar_filtros(&1, filtros))

    %{
      vuelos_activos: activos,
      vuelos_historicos: historicos,
      total_activos: length(activos),
      total_historicos: length(historicos)
    }
  end

  defp aplicar_filtros(vuelo, filtros) do
    disponibles = Map.get(vuelo, :disponibles) || %{}

    cumple_campo?(filtros[:origen], Map.get(vuelo, :origen)) and
      cumple_campo?(filtros[:destino], Map.get(vuelo, :destino)) and
      cumple_campo?(filtros[:estado], to_string(Map.get(vuelo, :estado))) and
      cumple_minimo?(filtros[:min_ventana], Map.get(disponibles, :ventana, 0)) and
      cumple_minimo?(filtros[:min_pasillo], Map.get(disponibles, :pasillo, 0)) and
      cumple_minimo?(filtros[:min_entre_asientos], Map.get(disponibles, :entre_asientos, 0))
  end

  defp cumple_campo?(nil, _), do: true
  defp cumple_campo?(esperado, valor), do: valor == esperado

  defp cumple_minimo?(nil, _), do: true
  defp cumple_minimo?(minimo, disponible), do: disponible >= minimo

  @doc """
  Crea una alerta de ruta y rango de fechas [fecha_inicio, fecha_fin] para un usuario en Suscripciones.
  Las fechas deben ser días válidos en formato AAAA-MM-DD, con fecha_inicio <= fecha_fin.
  """
  def crear_alerta(usuario_id, origen, destino, fecha_inicio, fecha_fin) do
    completo? =
      texto?(usuario_id) and texto?(origen) and texto?(destino) and
        texto?(fecha_inicio) and texto?(fecha_fin)

    cond do
      not completo? ->
        {:error, :parametros_invalidos}

      not (fecha_valida?(fecha_inicio) and fecha_valida?(fecha_fin)) ->
        {:error, :fecha_invalida}

      # Con ambas fechas en formato AAAA-MM-DD, el orden alfabético es el cronológico
      fecha_inicio > fecha_fin ->
        {:error, :parametros_invalidos}

      true ->
        Suscripciones.guardar(usuario_id, origen, destino, fecha_inicio, fecha_fin)

        {:ok,
         %{
           usuario_id: to_string(usuario_id),
           ruta: %{origen: origen, destino: destino},
           fecha_inicio: fecha_inicio,
           fecha_fin: fecha_fin
         }}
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
    # Registro único por ID: un segundo actor para el mismo vuelo falla con :already_started
    opts =
      case attrs[:id] || attrs["id"] do
        nil -> []
        id -> [name: {:via, Registry, {LevantarVuelo.VuelosRegistry, to_string(id)}}]
      end

    GenServer.start_link(__MODULE__, attrs, opts)
  end

  @doc """
  Devuelve el estado actual del vuelo en memoria RAM.
  """
  def estado(vuelo) do
    GenServer.call(vuelo, :estado)
  end

  @doc """
  Ejecuta una compra atómica sobre el vuelo: un asiento del tipo indicado,
  o varios si se pasa un mapa `%{tipo => cantidad}`.
  Si el proceso finalizó ordenadamente o ya no existe, retorna `{:error, :no_activo}`.
  Si no responde (timeout, caída del actor o de su nodo), retorna `{:error, :no_disponible}`.
  """
  def reservar(vuelo, usuario_id, tipo_asiento \\ nil, idempotency_key \\ nil, metadata \\ %{}) do
    try do
      GenServer.call(vuelo, {:reservar, usuario_id, tipo_asiento, idempotency_key, metadata})
    catch
      :exit, {:noproc, _} ->
        {:error, :no_activo}

      :exit, {:normal, _} ->
        {:error, :no_activo}

      :exit, _ ->
        {:error, :no_disponible}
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
    core_inicial = Core.new(attrs)
    instancia = attrs[:instancia]
    ahora = System.system_time(:millisecond)

    tiempo_oferta_ms =
      attrs[:tiempo_oferta_ms] ||
        attrs["tiempo_oferta_ms"] ||
        attrs[:tiempo_oferta] ||
        attrs["tiempo_oferta"]

    # Si es un reinicio tras una falla, retoma el último estado respaldado (inventario, compras
    # y vencimiento original) en lugar de volver al estado de publicación.
    {core, vence_en} =
      case VuelosRespaldo.obtener(core_inicial.id, instancia) do
        {:ok, core_respaldado, vence_en_respaldado} ->
          {core_respaldado, vence_en_respaldado}

        :error ->
          vence_en =
            if is_integer(tiempo_oferta_ms) and tiempo_oferta_ms > 0,
              do: ahora + tiempo_oferta_ms,
              else: nil

          {core_inicial, vence_en}
      end

    # Inscribe su PID en los grupos distribuidos de :pg
    :pg.join(:pg, :vuelos_activos, self())
    :pg.join(:pg, {:vuelo, to_string(core.id)}, self())

    # Temporizador monotónico de expiración (por el tiempo que resta de la oferta)
    timer_ref =
      if vence_en do
        Process.send_after(self(), :timeout_expiracion, max(vence_en - ahora, 0))
      else
        nil
      end

    state = %{
      core: core,
      timer_ref: timer_ref,
      tiempo_oferta_ms: tiempo_oferta_ms,
      instancia: instancia,
      vence_en: vence_en
    }

    respaldar(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:estado, _from, state) do
    {:reply, state.core, state}
  end

  def handle_call({:reservar, usuario_id, tipo_asiento, idempotency_key, metadata}, _from, state) do
    case Core.comprar_asientos(state.core, usuario_id, tipo_asiento, idempotency_key, metadata) do
      {:ok, compra, %Core{estado: :agotado} = nuevo_core} ->
        # El vuelo agotó todos sus asientos: vuelco al histórico y broadcast
        cancelar_timer(state.timer_ref)
        VuelosHistoricos.guardar(nuevo_core)
        VuelosRespaldo.borrar(nuevo_core.id)
        ahora = System.system_time(:millisecond)
        emitir_broadcast({:vuelo_agotado, Map.put(nuevo_core, :cerrado_en, ahora)})

        # Responde al cliente y termina ordenadamente (Graceful exit)
        {:stop, :normal, {:ok, compra}, %{state | core: nuevo_core, timer_ref: nil}}

      {:ok, compra, nuevo_core} ->
        # Compra exitosa y quedan asientos disponibles
        nuevo_state = %{state | core: nuevo_core}
        respaldar(nuevo_state)
        {:reply, {:ok, compra}, nuevo_state}

      {:error, motivo, nuevo_core} ->
        {:reply, {:error, motivo}, %{state | core: nuevo_core}}
    end
  end

  @impl true
  def handle_info(:timeout_expiracion, state) do
    {:ok, core_expirado} = Core.expirar(state.core)

    VuelosHistoricos.guardar(core_expirado)
    VuelosRespaldo.borrar(core_expirado.id)
    ahora = System.system_time(:millisecond)
    emitir_broadcast({:vuelo_expirado, Map.put(core_expirado, :cerrado_en, ahora)})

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

  defp fallback_historico(vuelo_id, usuario_id, tipo_asiento, idempotency_key) do
    case VuelosHistoricos.obtener(vuelo_id) do
      {:ok, historico} ->
        idempotencias = Map.get(historico, :idempotencias, %{})

        # Un reintento de una compra ya confirmada sigue respondiendo la compra original
        case Core.compra_idempotente(idempotencias, idempotency_key, usuario_id, tipo_asiento) do
          {:ok, compra} -> {:ok, compra}
          :conflicto -> {:error, :idempotency_key_en_conflicto}
          :nueva -> {:error, :vuelo_finalizado, historico[:estado] || historico["estado"]}
        end

      :error ->
        # Sin actor ni histórico, pero con respaldo: el vuelo sigue abierto y su actor se está
        # reiniciando. No es un vuelo inexistente; quien compra puede reintentar.
        if VuelosRespaldo.existe?(vuelo_id),
          do: {:error, :no_disponible},
          else: {:error, :vuelo_no_encontrado}
    end
  end

  defp respaldar(state) do
    VuelosRespaldo.guardar(state.core.id, state.instancia, state.core, state.vence_en)
  end

  defp texto?(valor), do: is_binary(valor) and valor != ""

  # Fecha de calendario real en formato AAAA-MM-DD
  defp fecha_valida?(fecha), do: match?({:ok, _}, Date.from_iso8601(fecha))

  # Fecha y horario reales en formato AAAA-MM-DDTHH:MM, con segundos opcionales
  defp fecha_hora_valida?(fecha_hora) do
    match?({:ok, _}, NaiveDateTime.from_iso8601(fecha_hora)) or
      match?({:ok, _}, NaiveDateTime.from_iso8601(fecha_hora <> ":00"))
  end

  defp asientos_validos?(asientos) when is_map(asientos) do
    tipos = Enum.map(Core.tipos(), &to_string/1)

    Enum.all?(asientos, fn {tipo, cantidad} ->
      (is_binary(tipo) or is_atom(tipo)) and to_string(tipo) in tipos and
        is_integer(cantidad) and cantidad >= 0
    end) and Enum.any?(asientos, fn {_tipo, cantidad} -> cantidad > 0 end)
  end

  defp asientos_validos?(_), do: false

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
