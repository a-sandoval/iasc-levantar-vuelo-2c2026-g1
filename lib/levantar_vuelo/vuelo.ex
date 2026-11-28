defmodule LevantarVuelo.Vuelo do
  @moduledoc """
  Fachada de dominio y réplica (GenServer) de un vuelo activo.

  Cada vuelo activo tiene N réplicas (`RAFT_CLUSTER_SIZE`, por defecto 3), una por nodo, que
  forman un grupo Raft. Cada réplica es un proceso `Vuelo` que guarda en su estado el protocolo
  (`%LevantarVuelo.Raft{}`) y el vuelo (`%LevantarVuelo.Vuelo.Core{}`):

    * `LevantarVuelo.Raft` decide (elecciones, replicación, qué quedó confirmado) y devuelve
      efectos.
    * Este proceso los ejecuta: timers, mensajes a las otras réplicas con `GenServer.cast/2`,
      aplicar las entradas confirmadas sobre `Core`, responder a quien compró, guardar el
      histórico y emitir eventos.

  Responsabilidades de la fachada (corren en el proceso de quien llama):

    * `publicar/1`: levanta las réplicas y responde recién cuando el vuelo tiene líder.
    * `comprar/4`: busca una réplica, sigue la redirección hasta la líder y reintenta si hay una
      elección en curso. Si el vuelo ya cerró, resuelve contra el histórico.
    * `obtener/1` y `listar/1`: consultas (pueden estar levemente atrasadas si responde una
      seguidora sin líder conocida).
    * `crear_alerta/5` y `listar_alertas/1`.
  """

  use GenServer, restart: :transient

  alias LevantarVuelo.Raft
  alias LevantarVuelo.Store.Suscripciones
  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.Vuelo.Core
  alias LevantarVuelo.VuelosSupervisor
  alias LevantarVuelo.Web.SseDispatcher

  require Logger

  # Reintentos de una compra mientras no hay líder (espera creciente: 20, 40, 80, 160, 320 ms)
  @reintentos_compra 5
  @espera_inicial_ms 20

  # Una réplica de otro nodo que falta en :pg por más de este tiempo se vuelve a crear
  @recrear_replica_tras_ms 1_000

  @config_raft_por_defecto [
    cluster_size: 3,
    mismo_nodo: false,
    heartbeat_ms: 50,
    election_min_ms: 150,
    election_max_ms: 300,
    election_short_ms: 10,
    publicar_timeout_ms: 1_000
  ]

  @doc false
  def raft_config(clave) do
    Application.get_env(:levantar_vuelo, :raft, [])
    |> Keyword.get(clave, Keyword.fetch!(@config_raft_por_defecto, clave))
  end

  # ============================================================================
  # 1. API Pública de Alto Nivel (Casos de Uso del Dominio)
  # ============================================================================

  @doc """
  Publica un nuevo vuelo: valida los datos, fija `publicado_en` y `vence_en` una sola vez,
  levanta las réplicas y espera a que el grupo tenga líder con su `:no_op` confirmado. Recién
  entonces emite el evento al bus SSE. Si no se forma un grupo con mayoría a tiempo, detiene
  las réplicas y responde `{:error, :no_disponible}`.

  Un vuelo se identifica por aerolínea, número de vuelo y fecha y hora de salida. El `id` es
  interno: se deriva de esa clave (ver `id_para/3`) y se ignora cualquier `id` que mande el
  cliente. Así la publicación se puede reintentar sin duplicar el vuelo:

    * Si el vuelo ya existe (activo o en el histórico) con los mismos datos, devuelve
      `{:ok, :ya_publicado, vuelo}` sin crear nada ni volver a emitir el evento.
    * Si existe con otros datos, responde `{:error, :vuelo_ya_existe}`.
    * Si existe pero no hay líder que responda, no se puede comparar: `{:error, :no_disponible}`.
  """
  def publicar(params) when is_map(params) do
    aerolinea = params["aerolinea"] || params[:aerolinea]
    numero_vuelo = params["numero_vuelo"] || params[:numero_vuelo]
    origen = params["origen"] || params[:origen]
    destino = params["destino"] || params[:destino]
    tipo_avion = params["tipo_avion"] || params[:tipo_avion]
    fecha_hora = params["fecha_hora"] || params[:fecha_hora]
    asientos = params["asientos"] || params[:asientos]
    tiempo_oferta_ms = params["tiempo_oferta_ms"] || params[:tiempo_oferta_ms]

    if texto?(aerolinea) and texto?(numero_vuelo) and
         texto?(origen) and texto?(destino) and texto?(tipo_avion) and texto?(fecha_hora) and
         asientos_validos?(asientos) and
         is_integer(tiempo_oferta_ms) and tiempo_oferta_ms > 0 do
      id = id_para(aerolinea, numero_vuelo, fecha_hora)

      if fecha_hora_valida?(fecha_hora) do
        case vuelo_existente(id) do
          :no_existe ->
            crear_vuelo(params, id, tiempo_oferta_ms)

          {:existe, vuelo} ->
            if misma_publicacion?(vuelo, Core.new(Map.put(params, :id, id))),
              do: {:ok, :ya_publicado, vuelo},
              else: {:error, :vuelo_ya_existe}

          # Activo pero sin líder que responda: no se puede comparar, que reintente
          :existe_sin_estado ->
            {:error, :no_disponible}
        end
      else
        {:error, :fecha_invalida}
      end
    else
      {:error, :parametros_invalidos}
    end
  end

  @doc """
  El `id` interno del vuelo con esa aerolínea, número y fecha y hora de salida: `VUE-` más 16
  caracteres del SHA-256 de la clave. Es el mismo en cualquier nodo, así que un reintento cae
  siempre sobre el mismo vuelo. Aerolínea y número no distinguen mayúsculas ni espacios en los
  extremos.
  """
  def id_para(aerolinea, numero_vuelo, fecha_hora) do
    clave = {normalizar(aerolinea), normalizar(numero_vuelo), String.trim(fecha_hora)}

    hash =
      :crypto.hash(:sha256, :erlang.term_to_binary(clave))
      |> binary_part(0, 8)
      |> Base.encode16(case: :lower)

    "VUE-" <> hash
  end

  defp normalizar(texto), do: texto |> String.trim() |> String.upcase()

  defp crear_vuelo(params, id, tiempo_oferta_ms) do
    # Datos no deterministas fijados una sola vez, en la frontera: viajan en los attrs
    # de todas las réplicas, así un reinicio no vuelve a empezar la oferta.
    publicado_en = System.system_time(:millisecond)

    vuelo_params =
      params
      |> Map.put("id", id)
      |> Map.put(:id, id)
      |> Map.put(:publicado_en, publicado_en)
      |> Map.put(:vence_en, publicado_en + tiempo_oferta_ms)

    case VuelosSupervisor.iniciar_vuelo_en_cluster(vuelo_params, self()) do
      {:ok, replicas} ->
        nodos = Enum.map(replicas, fn {{n, _}, _} -> n end)

        Logger.info(
          "[Raft] Publicando vuelo #{id}: #{length(replicas)} réplicas creadas en #{inspect(nodos)}. Esperando líder..."
        )

        case esperar_lider(id, replicas) do
          :ok ->
            # Con ofertas muy cortas el vuelo puede haber cerrado: se resuelve vía histórico
            with {:ok, _origen_datos, estado_vuelo} <- obtener(id) do
              evento_vuelo = Map.put(estado_vuelo, :publicado_en, publicado_en)
              SseDispatcher.publicar_evento({:vuelo_publicado, evento_vuelo})

              Logger.info(
                "[Raft] Vuelo #{id} publicado exitosamente con quórum y listo para compras"
              )

              {:ok, estado_vuelo}
            end

          {:error, motivo} ->
            Logger.error(
              "[Raft] Vuelo #{id} no pudo formar quórum a tiempo (#{inspect(motivo)}). Abortando réplicas..."
            )

            detener_replicas(replicas)
            {:error, motivo}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `{:existe, vuelo}` con su estado, `:existe_sin_estado` si está activo pero no se pudo
  # leer (sin líder), o `:no_existe`.
  defp vuelo_existente(id) do
    with :error <- donde_esta(id),
         :error <- VuelosHistoricos.obtener(id) do
      :no_existe
    else
      {:ok, pid} when is_pid(pid) ->
        case obtener(id) do
          {:ok, _origen_datos, vuelo} -> {:existe, vuelo}
          {:error, _} -> :existe_sin_estado
        end

      {:ok, historico} ->
        {:existe, historico}
    end
  end

  # Mismos datos de publicación. Se comparan los asientos iniciales y no los disponibles,
  # que bajan con cada compra. `vuelo` puede ser el struct activo o el mapa del histórico.
  @campos_publicacion [
    :aerolinea,
    :numero_vuelo,
    :origen,
    :destino,
    :tipo_avion,
    :fecha_hora,
    :tiempo_oferta_ms,
    :asientos_iniciales
  ]
  defp misma_publicacion?(vuelo, %Core{} = pedido) do
    Enum.all?(@campos_publicacion, &(Map.get(vuelo, &1) == Map.get(pedido, &1)))
  end

  @doc """
  Realiza la compra atómica de uno o más asientos.

  El tercer argumento es la selección de asientos, en cualquiera de las formas de
  `Core.normalizar_seleccion/1`. Se compran todos los asientos pedidos o ninguno. Si falta cupo,
  retorna `{:error, :sin_cupo_del_tipo, disponibles}` con el cupo que vio la líder. Si ya con su
  estado aplicado no alcanza, la líder responde sin anotar el pedido en el log.

  La compra se le pide a cualquier réplica del vuelo; si es seguidora, se sigue la redirección
  hasta la líder. Mientras hay una elección en curso se reintenta con espera creciente, siempre
  con la misma clave de idempotencia. Si el vuelo ya cerró, se resuelve contra el histórico.

  La `idempotency_key` es obligatoria y la elige el cliente: es lo que permite reintentar la
  misma compra (tras un timeout o un `503`) sin comprar dos veces. El sistema no inventa una:
  un contador local como `System.unique_integer/1` se repite entre nodos y tras un reinicio, y
  dos compras distintas del mismo vuelo podían terminar con la misma clave (la segunda se
  rechazaba como conflicto o se tomaba por un reintento de la primera). Sin clave, retorna
  `{:error, :idempotency_key_requerida}`.
  """
  def comprar(vuelo_id, usuario_id, tipo_asiento, idempotency_key) do
    cond do
      not (texto?(vuelo_id) and texto?(usuario_id)) -> {:error, :parametros_invalidos}
      not texto?(idempotency_key) -> {:error, :idempotency_key_requerida}
      true -> comprar_con_clave(vuelo_id, usuario_id, tipo_asiento, idempotency_key)
    end
  end

  defp comprar_con_clave(vuelo_id, usuario_id, tipo_asiento, idempotency_key) do
    pedido = %{
      vuelo_id: vuelo_id,
      usuario_id: usuario_id,
      seleccion: tipo_asiento,
      clave: idempotency_key,
      metadata: %{compra_id: idempotency_key, timestamp: System.system_time(:millisecond)}
    }

    resultado =
      case donde_esta(vuelo_id) do
        {:ok, pid} -> pedir_compra(pid, pedido, @reintentos_compra)
        :error -> {:error, :no_activo}
      end

    case resultado do
      {:error, :no_activo} ->
        fallback_historico(vuelo_id, usuario_id, tipo_asiento, idempotency_key, :no_activo)

      {:error, :sin_replicas} ->
        fallback_historico(vuelo_id, usuario_id, tipo_asiento, idempotency_key, :no_disponible)

      otro ->
        otro
    end
  end

  @doc """
  Describe una selección de asientos como lista de ítems `%{tipo_asiento:, cantidad:}`.
  """
  defdelegate detalle_solicitado(seleccion), to: Core

  @doc """
  Consulta el estado de un vuelo:
  1. Si tiene réplicas vivas, retorna `{:ok, :memoria_activa, estado}` (preferentemente el de la
     líder, que es la réplica más al día).
  2. Si finalizó, retorna `{:ok, :historico_ets, historico}`.
  3. Si tiene réplicas pero la consultada no responde (timeout o caída) y no está en el
     histórico, retorna `{:error, :no_disponible}`: el vuelo existe, no se puede leer ahora.
  4. Si no existe, retorna `{:error, :vuelo_no_encontrado}`.
  """
  def obtener(vuelo_id) do
    case donde_esta(vuelo_id) do
      {:ok, pid} ->
        case estado_mas_reciente(pid) do
          {:ok, core} ->
            {:ok, :memoria_activa, core}

          # Si acaba de cerrar ya está en el histórico; si no, existe pero no respondió
          :error ->
            case buscar_en_historico(vuelo_id) do
              {:error, :vuelo_no_encontrado} -> {:error, :no_disponible}
              encontrado -> encontrado
            end
        end

      :error ->
        buscar_en_historico(vuelo_id)
    end
  end

  @doc """
  Retorna el catálogo unificado de vuelos activos e históricos.

  Como cada vuelo activo tiene varias réplicas en `:vuelos_activos`, se agrupan por `id` y se
  toma la de mayor `version` (la más al día). Se descartan los vuelos que ya están en el
  histórico. Acepta un mapa de filtros opcionales: origen, destino, estado, min_ventana,
  min_pasillo, min_entre_asientos.
  """
  def listar(filtros \\ %{}) do
    historicos_todos = VuelosHistoricos.listar()
    ids_historicos = MapSet.new(historicos_todos, &to_string(&1.id))

    activos =
      :pg.get_members(:pg, :vuelos_activos)
      |> Enum.map(fn pid ->
        try do
          estado(pid)
        catch
          _, _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.group_by(& &1.id)
      |> Enum.map(fn {_id, replicas} -> Enum.max_by(replicas, & &1.version) end)
      |> Enum.reject(&MapSet.member?(ids_historicos, to_string(&1.id)))
      |> Enum.filter(&aplicar_filtros(&1, filtros))

    historicos = Enum.filter(historicos_todos, &aplicar_filtros(&1, filtros))

    %{
      vuelos_activos: activos,
      vuelos_historicos: historicos,
      total_activos: length(activos),
      total_historicos: length(historicos)
    }
  end

  defp aplicar_filtros(vuelo, filtros) do
    disponibles = Map.get(vuelo, :disponibles) || %{}

    cumple_codigo?(filtros[:aerolinea], Map.get(vuelo, :aerolinea)) and
      cumple_codigo?(filtros[:numero_vuelo], Map.get(vuelo, :numero_vuelo)) and
      cumple_campo?(filtros[:origen], Map.get(vuelo, :origen)) and
      cumple_campo?(filtros[:destino], Map.get(vuelo, :destino)) and
      cumple_campo?(filtros[:estado], to_string(Map.get(vuelo, :estado))) and
      cumple_minimo?(filtros[:min_ventana], Map.get(disponibles, :ventana, 0)) and
      cumple_minimo?(filtros[:min_pasillo], Map.get(disponibles, :pasillo, 0)) and
      cumple_minimo?(filtros[:min_entre_asientos], Map.get(disponibles, :entre_asientos, 0))
  end

  defp cumple_campo?(nil, _), do: true
  defp cumple_campo?(esperado, valor), do: valor == esperado

  # Aerolínea y número se comparan como en la clave del vuelo (ver `id_para/3`)
  defp cumple_codigo?(nil, _), do: true
  defp cumple_codigo?(_esperado, nil), do: false
  defp cumple_codigo?(esperado, valor), do: normalizar(valor) == normalizar(esperado)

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
  # 2. API Cliente de una réplica
  # ============================================================================

  @doc """
  Inicia una réplica de un vuelo.

  `attrs` lleva los datos del vuelo y, cuando la réplica forma parte de un grupo, `:replica`
  (su identificador `{nodo, número}`) y `:peers` (todas las réplicas del grupo). Sin `:peers`,
  la réplica forma un grupo de una sola y arranca como nueva (útil para tests y uso directo).

  Si ya hay una réplica viva con el mismo identificador, devuelve `:ignore`.
  """
  def start_link(attrs) do
    clave = {id_de(attrs), replica_de(attrs)}

    if replica_viva?(clave) do
      :ignore
    else
      GenServer.start_link(__MODULE__, attrs,
        name: {:via, Registry, {LevantarVuelo.VuelosRegistry, clave}}
      )
    end
  end

  # Cuando el supervisor reinicia una réplica que acaba de morir, el Registry puede tener todavía
  # su pid: se entera de la salida en paralelo con el supervisor. Ese registro no es una réplica
  # viva, y devolver :ignore haría que el supervisor la descarte en lugar de reiniciarla. Se
  # espera a que el Registry lo borre, unos pocos milisegundos como mucho. El Registry es local,
  # así que el pid también lo es y Process.alive?/1 vale.
  defp replica_viva?(clave, intentos \\ 100) do
    case Registry.lookup(LevantarVuelo.VuelosRegistry, clave) do
      [] ->
        false

      [{pid, _}] ->
        cond do
          Process.alive?(pid) ->
            true

          intentos > 0 ->
            Process.sleep(1)
            replica_viva?(clave, intentos - 1)

          true ->
            false
        end
    end
  end

  @doc """
  Devuelve el estado (`Core`) de esta réplica.
  """
  def estado(vuelo) do
    GenServer.call(vuelo, :estado)
  end

  @doc """
  Compra sobre la réplica `vuelo` (o, si es seguidora, sobre su líder): un asiento del tipo
  indicado, o varios si se pasa un mapa `%{tipo => cantidad}`.

  Si la réplica finalizó ordenadamente o ya no existe, retorna `{:error, :no_activo}`.
  Si no hay líder disponible después de los reintentos, retorna `{:error, :no_disponible}`.
  La `idempotency_key` es obligatoria, igual que en `comprar/4`.
  """
  def reservar(vuelo, usuario_id, tipo_asiento, idempotency_key, metadata \\ %{})
      when is_binary(idempotency_key) and idempotency_key != "" do
    metadata =
      metadata
      |> Map.put_new(:compra_id, idempotency_key)
      |> Map.put_new(:timestamp, System.system_time(:millisecond))

    pedido = %{
      vuelo_id: nil,
      usuario_id: usuario_id,
      seleccion: tipo_asiento,
      clave: idempotency_key,
      metadata: metadata
    }

    case pedir_compra(vuelo, pedido, @reintentos_compra) do
      {:error, :sin_replicas} -> {:error, :no_disponible}
      otro -> otro
    end
  end

  @doc """
  Localiza una réplica viva del vuelo en el clúster a través de :pg.
  Retorna `{:ok, pid}` o `:error`.
  """
  def donde_esta(vuelo_id) do
    case :pg.get_members(:pg, {:vuelo, to_string(vuelo_id)}) do
      [pid | _] -> {:ok, pid}
      [] -> :error
    end
  end

  # ============================================================================
  # 3. Callbacks del GenServer (una réplica)
  # ============================================================================

  @impl true
  def init(attrs) do
    core = Core.new(attrs)

    # Guardia: si el vuelo ya cerró (por ejemplo, la réplica se reinicia tarde), no arranca
    case VuelosHistoricos.obtener(core.id) do
      {:ok, _historico} ->
        :ignore

      :error ->
        replica = replica_de(attrs)
        individual? = is_nil(attrs[:peers])
        peers = attrs[:peers] || [replica]

        {raft, efectos} = Raft.new(replica, peers)

        :pg.join(:pg, :vuelos_activos, self())
        :pg.join(:pg, {:vuelo, core.id}, self())
        :pg.join(:pg, {:vuelo, core.id, replica}, self())

        state = %{
          id: core.id,
          replica: replica,
          raft: raft,
          core: core,
          attrs: attrs,
          vence_en: vence_en_de(attrs),
          pendientes: %{},
          aplicado_hasta: 0,
          timers: %{eleccion: nil, heartbeat: nil, expiracion: nil},
          notificar_listo: nil,
          ausentes: %{},
          cerrado?: false
        }

        state = ejecutar_efectos(state, efectos)

        if individual? do
          # Grupo de una sola réplica creada directamente: es nueva y se postula enseguida
          GenServer.cast(self(), {:arranque_inicial, true, nil})
        else
          # Handshake de startup: si es un reinicio, la líder le manda todo el log
          anunciar_arranque(state)
        end

        {:ok, state}
    end
  end

  @impl true
  def handle_call(:estado, _from, state) do
    {:reply, state.core, state}
  end

  def handle_call(:estado_lider, _from, state) do
    if Raft.leader?(state.raft) do
      {:reply, {:ok, state.core}, state}
    else
      {:reply, {:redirect, state.id, state.raft.leader_id, state.core}, state}
    end
  end

  def handle_call({:reservar, usuario_id, seleccion, clave, metadata}, from, state) do
    cond do
      not Raft.leader?(state.raft) ->
        {:reply, {:redirect, state.id, state.raft.leader_id}, state}

      # Validación de forma antes de anotar en el log: lo que entra al log lo aplican todas
      # las réplicas, así que nunca puede ser algo que haga fallar a Core.
      not texto?(usuario_id) ->
        {:reply, {:error, :parametros_invalidos}, state}

      match?({:error, _}, Core.normalizar_seleccion(seleccion)) ->
        {:error, motivo} = Core.normalizar_seleccion(seleccion)
        {:reply, {:error, motivo}, state}

      true ->
        case sin_cupo_seguro(state, usuario_id, seleccion, clave, metadata) do
          {:error, :sin_cupo_del_tipo, _disponibles} = rechazo ->
            {:reply, rechazo, state}

          :proponer ->
            comando = {:reservar, usuario_id, seleccion, clave, metadata}
            {:ok, indice, raft, efectos} = Raft.propose(state.raft, comando)
            state = %{state | pendientes: Map.put(state.pendientes, indice, from)}
            procesar(state, {raft, efectos})
        end
    end
  end

  # Rechazo anticipado por falta de cupo. La líder evalúa el pedido contra su estado aplicado
  # con la misma función que usa al aplicar la entrada (idempotencia, vencimiento y cupo, en ese
  # orden) y descarta el resultado. Si da :sin_cupo_del_tipo responde sin proponer: los asientos
  # solo bajan y el estado aplicado es un prefijo de lo confirmado (también en una líder
  # depuesta), así que ninguna entrada posterior tendría cupo para esta selección.
  #
  # Si en el log hay una compra sin aplicar con la misma clave, se propone igual: la respuesta
  # depende de cómo termine esa compra (si se confirma con otro usuario u otra selección, esta
  # tiene que responder :idempotency_key_en_conflicto), y eso lo decide el log.
  #
  # Cualquier otro resultado se propone como siempre. Un "sí" no se puede adelantar: puede haber
  # entradas anteriores sin aplicar que se lleven ese cupo. Tampoco el vencimiento: un reintento
  # de una compra todavía sin confirmar tiene que responder la compra original si se confirma.
  #
  # No cambia Raft ni lo que aplican las réplicas: decide qué se propone, y Core sigue siendo la
  # autoridad al aplicar.
  defp sin_cupo_seguro(state, usuario_id, seleccion, clave, metadata) do
    with {{:error, :sin_cupo_del_tipo, _disponibles} = rechazo, _core} <-
           aplicar_compra(state, usuario_id, seleccion, clave, metadata),
         false <- clave_sin_aplicar?(state, clave) do
      rechazo
    else
      _otro -> :proponer
    end
  end

  # Busca la clave entre las entradas del log que esta réplica todavía no aplicó, propuestas por
  # ella o heredadas de una líder anterior. La posición en el log coincide con el índice.
  defp clave_sin_aplicar?(state, clave) do
    state.raft.log
    |> Enum.drop(state.aplicado_hasta)
    |> Enum.any?(&match?(%{command: {:reservar, _, _, ^clave, _}}, &1))
  end

  @impl true
  def handle_cast({:raft_rpc, rpc}, state) do
    procesar(state, Raft.handle_rpc(state.raft, rpc))
  end

  def handle_cast({:arranque_inicial, postularse?, notificar}, state) do
    state = %{state | notificar_listo: notificar}
    procesar(state, Raft.handle_arranque_inicial(state.raft, postularse?))
  end

  @impl true
  def handle_info({:timer, tipo, token}, state) do
    case state.timers[tipo] do
      {_ref, ^token} -> manejar_timer(tipo, %{state | timers: Map.put(state.timers, tipo, nil)})
      _ -> {:noreply, state}
    end
  end

  def handle_info(:revisar_vencimiento, state) do
    if Raft.leader?(state.raft), do: revisar_vencimiento(state), else: {:noreply, state}
  end

  def handle_info(:vuelo_cerrado_en_historico, state) do
    # El vuelo ya está en el histórico (lo cerró otra réplica): esta réplica sobra
    {:stop, :normal, cancelar_timers(state)}
  end

  def handle_info(:replica_duplicada, state) do
    # Durante una partición con >3 nodos la líder reubicó esta réplica en otro nodo conectado;
    # al sanar la partición esta instancia aislada sobra y termina limpiamente.
    Logger.info(
      "[Raft] Vuelo #{state.id} [#{node()}] Deteniendo réplica #{inspect(state.replica)} tras haber sido reubicada en otro nodo"
    )

    {:stop, :normal, cancelar_timers(state)}
  end

  def handle_info(_mensaje, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, _state), do: :ok

  # ============================================================================
  # 4. Ejecución de efectos de Raft
  # ============================================================================

  defp procesar(state, {raft, efectos}) do
    if state.raft.role != raft.role do
      Logger.info(
        "[Raft] Vuelo #{state.id} [#{node()}] Cambio de rol: #{state.raft.role} -> #{raft.role} (term: #{raft.current_term})"
      )
    end

    if state.raft.recovering and not raft.recovering do
      Logger.info(
        "[Raft] Vuelo #{state.id} [#{node()}] Catch-up completo: réplica sincronizada hasta commit index #{raft.commit_index} (recovering=false)"
      )
    end

    state = ejecutar_efectos(%{state | raft: raft}, efectos)

    if state.cerrado?,
      do: {:stop, :normal, state},
      else: {:noreply, state}
  end

  defp ejecutar_efectos(state, efectos), do: Enum.reduce(efectos, state, &ejecutar_efecto/2)

  defp ejecutar_efecto({:cast, peer, rpc}, state), do: enviar_a_replica(state, peer, rpc)

  defp ejecutar_efecto(:reset_election_timer, state) do
    minimo = raft_config(:election_min_ms)
    maximo = raft_config(:election_max_ms)
    programar(state, :eleccion, minimo + :rand.uniform(max(maximo - minimo, 1)))
  end

  defp ejecutar_efecto(:short_election_timer, state),
    do: programar(state, :eleccion, raft_config(:election_short_ms))

  defp ejecutar_efecto(:start_heartbeat_timer, state),
    do: programar(state, :heartbeat, raft_config(:heartbeat_ms))

  defp ejecutar_efecto(:stop_heartbeat_timer, state), do: cancelar(state, :heartbeat)

  defp ejecutar_efecto(:became_leader, state) do
    Logger.info(
      "[Raft] Vuelo #{state.id} [#{node()}] ¡ASUMIÓ COMO LÍDER! (term: #{state.raft.current_term})"
    )

    # Se revisa al terminar de procesar el evento actual, para no proponer en medio de otros efectos
    send(self(), :revisar_vencimiento)
    state
  end

  defp ejecutar_efecto(:lost_leadership, state) do
    Logger.warning(
      "[Raft] Vuelo #{state.id} [#{node()}] PERDIÓ EL LIDERAZGO (pérdida de quórum o término superado)"
    )

    # Nadie queda colgado: quien esperaba reintenta contra la nueva líder con la misma clave
    for {_indice, from} <- state.pendientes, do: GenServer.reply(from, {:error, :no_disponible})
    cancelar(%{state | pendientes: %{}}, :expiracion)
  end

  defp ejecutar_efecto({:committed, entradas}, state) do
    entradas
    |> Enum.filter(&(&1.index > state.aplicado_hasta))
    |> Enum.reduce(state, &aplicar_entrada/2)
  end

  defp ejecutar_efecto(_otro, state), do: state

  # ============================================================================
  # 5. Aplicación de entradas confirmadas (igual en todas las réplicas)
  # ============================================================================

  defp aplicar_entrada(entrada, state) do
    state = %{state | aplicado_hasta: entrada.index}

    case entrada.command do
      :no_op ->
        Logger.info(
          "[Raft] Vuelo #{state.id} [#{node()}] Entrada :no_op comprometida en log (líder establecido en term #{state.raft.current_term})"
        )

        # El :no_op confirmado indica que el grupo tiene líder y mayoría: el vuelo está listo
        if state.notificar_listo, do: send(state.notificar_listo, {:vuelo_listo, state.id})
        %{state | notificar_listo: nil}

      {:reservar, usuario_id, seleccion, clave, metadata} ->
        {resultado, core} = aplicar_compra(state, usuario_id, seleccion, clave, metadata)

        case resultado do
          {:ok, compra} ->
            Logger.info(
              "[Raft] Vuelo #{state.id} [#{node()}] Compra confirmada [log_idx=#{entrada.index}]: #{usuario_id} compró #{inspect(compra.asientos)} (disponibles: #{inspect(core.disponibles)})"
            )

          rechazo ->
            Logger.info(
              "[Raft] Vuelo #{state.id} [#{node()}] Compra rechazada [log_idx=#{entrada.index}]: #{inspect(elem(rechazo, 1))} para #{usuario_id}"
            )
        end

        state =
          if core.estado == :agotado and not state.cerrado?,
            do: cerrar(%{state | core: core}, :vuelo_agotado, metadata.timestamp),
            else: %{state | core: core}

        responder(state, entrada.index, resultado)

      {:expirar, cerrado_en} ->
        if state.cerrado? or state.core.estado != :activo do
          state
        else
          Logger.info("[Raft] Vuelo #{state.id} [#{node()}] Oferta expirada por tiempo")
          {:ok, core_expirado} = Core.expirar(state.core)
          cerrar(%{state | core: core_expirado}, :vuelo_expirado, cerrado_en)
        end

      _desconocido ->
        state
    end
  end

  defp aplicar_compra(state, usuario_id, seleccion, clave, metadata) do
    core = state.core

    # Un reintento de una compra ya registrada responde la original aunque la oferta haya
    # vencido; una compra nueva posterior a vence_en se rechaza, igual en todas las réplicas.
    case Core.compra_idempotente(core.idempotencias, clave, usuario_id, seleccion) do
      {:ok, compra} ->
        {{:ok, compra}, core}

      :conflicto ->
        {{:error, :idempotency_key_en_conflicto}, core}

      :nueva ->
        if state.vence_en && metadata.timestamp >= state.vence_en do
          {{:error, :vuelo_expirado}, core}
        else
          case Core.comprar_asientos(core, usuario_id, seleccion, clave, metadata) do
            {:ok, compra, nuevo_core} ->
              {{:ok, compra}, nuevo_core}

            # El cupo vigente viaja en la respuesta: quien compra elige otra selección sin
            # tener que volver a consultar a la líder
            {:error, :sin_cupo_del_tipo, nuevo_core} ->
              {{:error, :sin_cupo_del_tipo, nuevo_core.disponibles}, nuevo_core}

            {:error, motivo, nuevo_core} ->
              {{:error, motivo}, nuevo_core}
          end
        end
    end
  end

  defp responder(state, indice, resultado) do
    case Map.pop(state.pendientes, indice) do
      {nil, _} ->
        state

      {from, pendientes} ->
        GenServer.reply(from, resultado)
        %{state | pendientes: pendientes}
    end
  end

  # Cierre: cada réplica que aplica la entrada de cierre guarda el histórico y emite el evento
  # con el mismo cerrado_en (tomado del log). Las notificaciones se deduplican por id.
  defp cerrar(state, evento, cerrado_en) do
    Logger.info(
      "[Raft] Vuelo #{state.id} [#{node()}] CERRADO (#{evento}). Guardando histórico y finalizando réplica."
    )

    VuelosHistoricos.guardar(state.core)
    emitir_broadcast({evento, Map.put(state.core, :cerrado_en, cerrado_en)})

    # La líder manda un último AppendEntries con el commit final para que las seguidoras
    # apliquen el cierre sin esperar a su timer de elección.
    state =
      if Raft.leader?(state.raft) do
        {_raft, efectos} = Raft.handle_heartbeat_timeout(state.raft)

        Enum.reduce(efectos, state, fn
          {:cast, peer, rpc}, acc -> enviar_a_replica(acc, peer, rpc)
          _otro, acc -> acc
        end)
      else
        state
      end

    %{cancelar_timers(state) | cerrado?: true}
  end

  # ============================================================================
  # 6. Timers, vencimiento y red
  # ============================================================================

  defp manejar_timer(:eleccion, state) do
    # Guardia anti-zombies: si el vuelo ya cerró mientras esta réplica estaba aislada, termina
    case VuelosHistoricos.obtener(state.id) do
      {:ok, _} -> {:stop, :normal, cancelar_timers(state)}
      :error -> procesar(state, Raft.handle_election_timeout(state.raft))
    end
  end

  defp manejar_timer(:heartbeat, state),
    do: procesar(state, Raft.handle_heartbeat_timeout(state.raft))

  defp manejar_timer(:expiracion, state) do
    if Raft.leader?(state.raft), do: proponer_expiracion(state), else: {:noreply, state}
  end

  # Solo la líder tiene el timer de vencimiento. Al asumir, lo programa por el tiempo que resta
  # o, si ya pasó (la líder anterior cayó justo antes), propone :expirar de inmediato.
  defp revisar_vencimiento(%{vence_en: nil} = state), do: {:noreply, state}

  defp revisar_vencimiento(state) do
    restante = state.vence_en - System.system_time(:millisecond)

    if restante <= 0,
      do: proponer_expiracion(state),
      else: {:noreply, programar(state, :expiracion, restante)}
  end

  defp proponer_expiracion(state) do
    case Raft.propose(state.raft, {:expirar, System.system_time(:millisecond)}) do
      {:ok, _indice, raft, efectos} -> procesar(state, {raft, efectos})
      {:error, _no_lider} -> {:noreply, state}
    end
  end

  defp programar(state, tipo, ms) do
    state = cancelar(state, tipo)
    token = make_ref()
    ref = Process.send_after(self(), {:timer, tipo, token}, ms)
    %{state | timers: Map.put(state.timers, tipo, {ref, token})}
  end

  defp cancelar(state, tipo) do
    case state.timers[tipo] do
      {ref, _token} -> Process.cancel_timer(ref)
      nil -> :ok
    end

    %{state | timers: Map.put(state.timers, tipo, nil)}
  end

  defp cancelar_timers(state) do
    state |> cancelar(:eleccion) |> cancelar(:heartbeat) |> cancelar(:expiracion)
  end

  # Localiza la réplica destino en :pg y le manda el RPC por GenServer.cast. Si es la líder y la
  # réplica de otro nodo conectado falta hace rato (el nodo se cayó y volvió vacío, o fue
  # removido por scale-down), la recrea. Si tras sanar una partición aparecen dos procesos para
  # la misma identidad lógica `peer`, conserva la reubicada (al día) y detiene la duplicada.
  defp enviar_a_replica(state, peer, rpc) do
    case :pg.get_members(:pg, {:vuelo, state.id, peer}) do
      [pid] ->
        GenServer.cast(pid, {:raft_rpc, rpc})
        %{state | ausentes: Map.delete(state.ausentes, peer)}

      [_ | _] = pids ->
        {principal, duplicados} = elegir_replica_principal(pids, peer)

        if Raft.leader?(state.raft) do
          for dup <- duplicados, do: send(dup, :replica_duplicada)
        end

        GenServer.cast(principal, {:raft_rpc, rpc})
        %{state | ausentes: Map.delete(state.ausentes, peer)}

      [] ->
        recrear_si_corresponde(state, peer)
    end
  end

  defp elegir_replica_principal(pids, {nodo_orig, _}) do
    case Enum.split_with(pids, fn pid -> node(pid) != nodo_orig end) do
      {[reubicada | resto_reubicadas], aisladas} ->
        {reubicada, resto_reubicadas ++ aisladas}

      {[], [primera | resto]} ->
        {primera, resto}
    end
  end

  defp elegir_replica_principal([primera | resto], _peer), do: {primera, resto}

  defp recrear_si_corresponde(state, {nodo_orig, _numero} = peer) do
    ahora = System.monotonic_time(:millisecond)
    ausente_desde = Map.get(state.ausentes, peer, ahora)
    destino = nodo_destino_recreacion(state, nodo_orig)

    cond do
      not Raft.leader?(state.raft) or is_nil(destino) ->
        state

      ahora - ausente_desde >= @recrear_replica_tras_ms ->
        # Nace en recovering (sin :arranque_inicial) y se pone al día con la líder
        Logger.info(
          "[Raft] Vuelo #{state.id} [#{node()}] Recreando réplica #{inspect(peer)} en nodo #{inspect(destino)}..."
        )

        :erpc.cast(destino, VuelosSupervisor, :iniciar_replica, [
          Map.put(state.attrs, :replica, peer)
        ])

        %{state | ausentes: Map.put(state.ausentes, peer, ahora)}

      true ->
        %{state | ausentes: Map.put(state.ausentes, peer, ausente_desde)}
    end
  end

  defp recrear_si_corresponde(state, _peer), do: state

  # Si la réplica ausente era de un nodo que ya no está conectado (por ejemplo, scale-down de HPA),
  # busca un nodo conectado de Node.list() que todavía no aloje ninguna réplica de este vuelo.
  defp nodo_destino_recreacion(state, nodo_orig) do
    cond do
      nodo_orig == node() ->
        nodo_orig

      nodo_orig in Node.list() ->
        nodo_orig

      true ->
        nodos_ocupados =
          :pg.get_members(:pg, {:vuelo, state.id})
          |> Enum.map(&node/1)
          |> Enum.uniq()

        candidatos = (Node.list() -- nodos_ocupados) -- [node()]

        case candidatos do
          [destino | _] -> destino
          [] -> nil
        end
    end
  end

  defp anunciar_arranque(state) do
    if state.raft.recovering do
      Logger.info(
        "[Raft] Vuelo #{state.id} [#{node()}] Réplica #{inspect(state.replica)} inició en recovering: true. Notificando para catch-up..."
      )
    end

    handshake = %{type: :startup_handshake, from: state.replica}

    state.raft.peers
    |> List.delete(state.replica)
    |> Enum.reduce(state, &enviar_a_replica(&2, &1, handshake))
  end

  defp emitir_broadcast(evento) do
    # Se emite al grupo distribuido :cluster_eventos de :pg
    members = :pg.get_members(:pg, :cluster_eventos)
    for pid <- members, do: send(pid, {:evento_cluster, evento})
    :ok
  end

  # ============================================================================
  # 7. Helpers de la fachada
  # ============================================================================

  # Pide la compra a una réplica, siguiendo redirecciones hasta la líder y reintentando con
  # espera creciente mientras no haya líder. `pedido.vuelo_id` puede ser nil si solo se conoce
  # el pid (uso directo de reservar/5); se completa con la primera redirección.
  defp pedir_compra(destino, pedido, restantes) do
    mensaje =
      {:reservar, pedido.usuario_id, pedido.seleccion, pedido.clave, pedido.metadata}

    case llamar(destino, mensaje) do
      {:redirect, vuelo_id, lider} ->
        pedido = %{pedido | vuelo_id: vuelo_id}

        case pid_de_replica(vuelo_id, lider) do
          {:ok, pid_lider} when restantes > 0 ->
            Logger.info(
              "[Raft] Redirigiendo compra de #{pedido.usuario_id} hacia el líder en #{inspect(lider)}..."
            )

            pedir_compra(pid_lider, pedido, restantes - 1)

          _sin_lider ->
            Logger.info(
              "[Raft] Redirección hacia líder #{inspect(lider)}, pero aún no responde. Reintentando..."
            )

            reintentar_compra(destino, pedido, restantes)
        end

      {:error, :no_disponible} ->
        reintentar_compra(destino, pedido, restantes)

      :caida ->
        reintentar_compra(destino, pedido, restantes)

      :terminada ->
        # La réplica terminó ordenadamente (vuelo cerrado) o ya no existe: si quedan otras
        # réplicas se les pregunta; si no, se resuelve contra el histórico.
        case pedido.vuelo_id && donde_esta(pedido.vuelo_id) do
          {:ok, otra} when otra != destino and restantes > 0 ->
            pedir_compra(otra, pedido, restantes - 1)

          _ ->
            {:error, :no_activo}
        end

      resultado ->
        resultado
    end
  end

  defp reintentar_compra(_destino, _pedido, restantes) when restantes <= 0,
    do: {:error, :no_disponible}

  defp reintentar_compra(destino, pedido, restantes) do
    # Backoff exponencial con jitter (±25%) para evitar thundering herd contra la nueva líder
    base = @espera_inicial_ms * Integer.pow(2, @reintentos_compra - restantes)
    desvio = max(1, div(base, 4))
    Process.sleep(base - desvio + :rand.uniform(desvio * 2) - 1)

    siguiente =
      cond do
        pedido.vuelo_id -> donde_esta(pedido.vuelo_id)
        is_pid(destino) and Process.alive?(destino) -> {:ok, destino}
        true -> :error
      end

    case siguiente do
      {:ok, pid} -> pedir_compra(pid, pedido, restantes - 1)
      :error -> {:error, :sin_replicas}
    end
  end

  defp llamar(destino, mensaje) do
    GenServer.call(destino, mensaje)
  catch
    :exit, {:noproc, _} -> :terminada
    :exit, {:normal, _} -> :terminada
    :exit, {{:shutdown, _}, _} -> :terminada
    :exit, {:shutdown, _} -> :terminada
    :exit, _ -> :caida
  end

  defp pid_de_replica(_vuelo_id, nil), do: :error

  defp pid_de_replica(vuelo_id, replica) do
    case :pg.get_members(:pg, {:vuelo, to_string(vuelo_id), replica}) do
      [pid | _] -> {:ok, pid}
      [] -> :error
    end
  end

  # Estado de la líder si se la puede ubicar; si no, el de la réplica consultada
  defp estado_mas_reciente(pid) do
    case llamar(pid, :estado_lider) do
      {:ok, core} ->
        {:ok, core}

      {:redirect, vuelo_id, lider, core} ->
        with {:ok, pid_lider} <- pid_de_replica(vuelo_id, lider),
             %Core{} = core_lider <- llamar(pid_lider, :estado) do
          {:ok, core_lider}
        else
          _ -> {:ok, core}
        end

      _caida ->
        :error
    end
  end

  defp esperar_lider(id, [{_peer, pid_local} | _]) do
    ref = Process.monitor(pid_local)

    receive do
      {:vuelo_listo, ^id} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, _pid, :normal} ->
        # Una oferta muy corta pudo cerrar antes de avisar: alcanza con que esté en el histórico
        if match?({:ok, _}, VuelosHistoricos.obtener(id)),
          do: :ok,
          else: {:error, :no_disponible}

      {:DOWN, ^ref, :process, _pid, _motivo} ->
        {:error, :no_disponible}
    after
      raft_config(:publicar_timeout_ms) ->
        Process.demonitor(ref, [:flush])
        {:error, :no_disponible}
    end
  end

  defp detener_replicas(replicas) do
    for {_peer, pid} <- replicas, do: Process.exit(pid, :shutdown)
    :ok
  end

  defp fallback_historico(vuelo_id, usuario_id, tipo_asiento, idempotency_key, si_no_existe) do
    case VuelosHistoricos.obtener(vuelo_id) do
      {:ok, historico} ->
        idempotencias = Map.get(historico, :idempotencias, %{})

        # Un reintento de una compra ya confirmada sigue respondiendo la compra original
        case Core.compra_idempotente(idempotencias, idempotency_key, usuario_id, tipo_asiento) do
          {:ok, compra} -> {:ok, compra}
          :conflicto -> {:error, :idempotency_key_en_conflicto}
          :nueva -> {:error, :vuelo_finalizado, historico[:estado] || historico["estado"]}
        end

      :error when si_no_existe == :no_disponible ->
        # El vuelo existía (alguna réplica respondió) pero no queda ninguna disponible
        {:error, :no_disponible}

      :error ->
        {:error, :vuelo_no_encontrado}
    end
  end

  defp id_de(attrs), do: to_string(attrs[:id] || attrs["id"])

  defp replica_de(attrs), do: attrs[:replica] || {node(), 1}

  defp vence_en_de(attrs) do
    tiempo_oferta_ms =
      attrs[:tiempo_oferta_ms] || attrs["tiempo_oferta_ms"] || attrs[:tiempo_oferta] ||
        attrs["tiempo_oferta"]

    cond do
      is_integer(attrs[:vence_en]) ->
        attrs[:vence_en]

      is_integer(tiempo_oferta_ms) and tiempo_oferta_ms > 0 ->
        System.system_time(:millisecond) + tiempo_oferta_ms

      true ->
        nil
    end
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
end
