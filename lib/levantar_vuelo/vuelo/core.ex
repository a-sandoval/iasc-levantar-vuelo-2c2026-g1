defmodule LevantarVuelo.Vuelo.Core do
  @moduledoc """
  Functional Core para la gestión del inventario y estado de un vuelo.

  Diseño estricto para Consenso Raft en memoria (Fase 3):
  - Determinismo matemático absoluto: sin efectos colaterales, sin llamadas a reloj del sistema
    ni generadores de números pseudoaleatorios.
  - Toda la metadata no determinista (id de vuelo, timestamp, compra_id) es provista desde la frontera.
  - Inventario estricto y monotónicamente decreciente por tipo de asiento (:ventana, :pasillo, :entre_asientos).
  - Idempotencia transaccional pura: las compras procesadas viajan en el estado replicado.
  - Máquina de estados finita: :activo -> :agotado | :expirado.
  """

  @tipos [:ventana, :pasillo, :entre_asientos]

  # Orden en que se asignan los asientos pedidos sin preferencia (tipo nil)
  @orden_sin_preferencia [:entre_asientos, :pasillo, :ventana]

  @enforce_keys [:id, :origen, :destino, :tipo_avion, :fecha_hora, :tiempo_oferta_ms]
  defstruct [
    :id,
    :aerolinea,
    :numero_vuelo,
    :origen,
    :destino,
    :tipo_avion,
    :fecha_hora,
    :tiempo_oferta_ms,
    disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0},
    # Los asientos con que se publicó: no cambian con las compras. Permiten reconocer un
    # reintento de la misma publicación (ver `Vuelo.publicar/1`).
    asientos_iniciales: %{ventana: 0, pasillo: 0, entre_asientos: 0},
    estado: :activo,
    version: 0,
    compras: %{},
    idempotencias: %{}
  ]

  @type tipo_asiento :: :ventana | :pasillo | :entre_asientos
  @type estado_vuelo :: :activo | :agotado | :expirado

  @doc """
  Tipos de asiento válidos.
  """
  def tipos, do: @tipos

  @doc """
  Construye una instancia pura de Vuelo.Core.
  Asume que `attrs` contiene `:id`, `:origen`, `:destino`, `:tipo_avion`, `:fecha_hora`, `:tiempo_oferta_ms` y opcionalmente `:asientos`, `:aerolinea` y `:numero_vuelo` (la publicación los exige; los tests que arrancan un vuelo suelto pueden omitirlos).
  Cero generación de IDs aleatorios: el ID debe ser provisto por el llamador.
  """
  def new(attrs) do
    id =
      to_string(
        attrs[:id] || attrs["id"] ||
          raise(ArgumentError, "Se requiere :id para construir Vuelo.Core")
      )

    aerolinea = attrs[:aerolinea] || attrs["aerolinea"]
    numero_vuelo = attrs[:numero_vuelo] || attrs["numero_vuelo"]
    origen = to_string(attrs[:origen] || attrs["origen"])
    destino = to_string(attrs[:destino] || attrs["destino"])
    tipo_avion = to_string(attrs[:tipo_avion] || attrs["tipo_avion"])
    fecha_hora = to_string(attrs[:fecha_hora] || attrs["fecha_hora"])
    tiempo_oferta_ms = attrs[:tiempo_oferta_ms] || attrs["tiempo_oferta_ms"]

    asientos_raw = attrs[:asientos] || attrs["asientos"] || %{}

    disponibles =
      Map.new(@tipos, fn tipo ->
        cantidad =
          Map.get(asientos_raw, tipo) ||
            Map.get(asientos_raw, to_string(tipo)) ||
            0

        {tipo, max(0, cantidad)}
      end)

    total = Enum.sum(Map.values(disponibles))
    estado = if total == 0, do: :agotado, else: :activo

    %__MODULE__{
      id: id,
      aerolinea: aerolinea,
      numero_vuelo: numero_vuelo,
      origen: origen,
      destino: destino,
      tipo_avion: tipo_avion,
      fecha_hora: fecha_hora,
      tiempo_oferta_ms: tiempo_oferta_ms,
      disponibles: disponibles,
      asientos_iniciales: disponibles,
      estado: estado,
      version: 0,
      compras: %{},
      idempotencias: %{}
    }
  end

  @doc """
  Transición de estado pura para la compra de un asiento. Equivale a `comprar_asientos/5`
  con una selección de un solo asiento del tipo indicado.
  """
  def comprar_asiento(core, usuario_id, tipo, idempotency_key, metadata \\ %{}) do
    comprar_asientos(core, usuario_id, tipo, idempotency_key, metadata)
  end

  @doc """
  Transición de estado pura para la compra de uno o más asientos en una sola operación.

  `seleccion` admite las formas que acepta `normalizar_seleccion/1`: un tipo de asiento
  (un asiento), un mapa `%{tipo => cantidad}` o una lista de ítems con `tipo_asiento` y
  `cantidad`. La compra es atómica: se confirman todos los asientos pedidos o ninguno.

  Un tipo `nil` pide asientos sin preferencia: se asignan del cupo que quede después de los
  tipos pedidos explícitamente, en orden entre_asientos, pasillo, ventana. La compra registra
  en `:asientos` los tipos realmente asignados y en `:solicitado` el pedido original.

  Determinismo estricto:
  - Recibe `metadata` (mapa con `:timestamp` y `:compra_id`) inyectado desde la frontera.
  - Si `idempotency_key` ya fue procesada para el mismo usuario y la misma selección, retorna la
    compra previa sin mutar inventario (también con el vuelo agotado o expirado). Si fue usada por
    otro usuario o para otra selección, rechaza con `{:error, :idempotency_key_en_conflicto, core}`.
  - Si un tipo de asiento no existe, rechaza con `{:error, :tipo_asiento_invalido, core}`.
  - Si las cantidades no son enteros positivos, rechaza con `{:error, :asientos_invalidos, core}`.
  - Si falta stock de alguno de los tipos, rechaza con `{:error, :sin_cupo_del_tipo, core}`
    sin descontar nada.
  - Si el total de asientos remanentes llega a 0, muta a `:agotado`.
  """
  def comprar_asientos(core, usuario_id, seleccion, idempotency_key, metadata \\ %{})

  def comprar_asientos(%__MODULE__{} = core, usuario_id, _seleccion, _idempotency_key, _metadata)
      when not is_binary(usuario_id) or usuario_id == "" do
    {:error, :parametros_invalidos, core}
  end

  def comprar_asientos(%__MODULE__{} = core, usuario_id, seleccion, idempotency_key, metadata) do
    with {:ok, asientos} <- normalizar_seleccion(seleccion),
         :nueva <- buscar_idempotente(core.idempotencias, idempotency_key, usuario_id, asientos) do
      comprar_nueva(core, usuario_id, asientos, idempotency_key, metadata)
    else
      {:error, motivo} -> {:error, motivo, core}
      {:ok, compra} -> {:ok, compra, core}
      :conflicto -> {:error, :idempotency_key_en_conflicto, core}
    end
  end

  @doc """
  Resuelve un reintento contra el mapa de idempotencias de un vuelo (activo o histórico).

  - `{:ok, compra}` si la key ya fue procesada para el mismo usuario y la misma selección.
  - `:conflicto` si la key ya fue usada por otro usuario o para otra selección.
  - `:nueva` si la key no fue procesada (o no se envió key).
  """
  def compra_idempotente(idempotencias, idempotency_key, usuario_id, seleccion) do
    case normalizar_seleccion(seleccion) do
      {:ok, asientos} ->
        buscar_idempotente(idempotencias, idempotency_key, usuario_id, asientos)

      {:error, _motivo} ->
        if idempotency_key && Map.has_key?(idempotencias, idempotency_key),
          do: :conflicto,
          else: :nueva
    end
  end

  @doc """
  Normaliza una selección de asientos a un mapa `%{tipo => cantidad}` con cantidades positivas,
  donde el tipo `nil` representa asientos sin preferencia.

  Acepta:
  - un tipo suelto (un asiento), o `nil` (un asiento sin preferencia);
  - un mapa `%{tipo => cantidad}` con claves átomo o texto;
  - una lista de ítems `%{tipo_asiento: tipo | nil, cantidad: n}` (claves átomo o texto;
    `tipo_asiento` ausente o `nil` es sin preferencia, `cantidad` ausente es 1).
  """
  def normalizar_seleccion(seleccion) when is_map(seleccion) and not is_struct(seleccion) do
    acumular_seleccion(seleccion, fn {tipo, cantidad} -> {:ok, tipo, cantidad} end)
  end

  def normalizar_seleccion(items) when is_list(items) do
    acumular_seleccion(items, fn
      item when is_map(item) and not is_struct(item) ->
        tipo = Map.get(item, :tipo_asiento, Map.get(item, "tipo_asiento"))
        cantidad = Map.get(item, :cantidad, Map.get(item, "cantidad", 1))
        {:ok, tipo, cantidad}

      _otro ->
        :error
    end)
  end

  def normalizar_seleccion(tipo) do
    case normalizar_tipo(tipo) do
      {:ok, tipo} -> {:ok, %{tipo => 1}}
      :error -> {:error, :tipo_asiento_invalido}
    end
  end

  @doc """
  Describe una selección como lista ordenada de ítems `%{tipo_asiento: tipo | nil, cantidad: n}`,
  la forma en que se registra y se informa lo solicitado. Retorna `nil` si la selección es inválida.
  """
  def detalle_solicitado(seleccion) do
    case normalizar_seleccion(seleccion) do
      {:ok, asientos} -> detallar(asientos)
      {:error, _motivo} -> nil
    end
  end

  @doc """
  Transición pura de expiración. Conmuta el estado a :expirado si estaba :activo.
  Si el vuelo ya estaba agotado, permanece agotado.
  """
  def expirar(%__MODULE__{estado: :agotado} = core), do: {:ok, core}

  def expirar(%__MODULE__{} = core) do
    {:ok, %__MODULE__{core | estado: :expirado, version: core.version + 1}}
  end

  @doc """
  Calcula la suma total de asientos disponibles en el vuelo.
  """
  def total_asientos(%__MODULE__{disponibles: disponibles}) do
    Enum.sum(Map.values(disponibles))
  end

  # Helpers privados
  defp buscar_idempotente(_idempotencias, nil, _usuario_id, _seleccion), do: :nueva

  defp buscar_idempotente(idempotencias, idempotency_key, usuario_id, seleccion) do
    solicitado = detallar(seleccion)

    case Map.get(idempotencias, idempotency_key) do
      nil -> :nueva
      %{usuario_id: ^usuario_id, solicitado: ^solicitado} = compra -> {:ok, compra}
      _otra -> :conflicto
    end
  end

  # Recorre los ítems de una selección sumando cantidades por tipo ya normalizado.
  defp acumular_seleccion(items, extraer) do
    items
    |> Enum.reduce_while({:ok, %{}}, fn item, {:ok, acc} ->
      with {:ok, tipo_crudo, cantidad} <- extraer.(item),
           {:tipo, {:ok, tipo}} <- {:tipo, normalizar_tipo(tipo_crudo)},
           true <- is_integer(cantidad) and cantidad >= 0 do
        if cantidad > 0,
          do: {:cont, {:ok, Map.update(acc, tipo, cantidad, &(&1 + cantidad))}},
          else: {:cont, {:ok, acc}}
      else
        {:tipo, :error} -> {:halt, {:error, :tipo_asiento_invalido}}
        _ -> {:halt, {:error, :asientos_invalidos}}
      end
    end)
    |> case do
      {:ok, asientos} when map_size(asientos) == 0 -> {:error, :asientos_invalidos}
      resultado -> resultado
    end
  end

  # Lista ordenada de lo solicitado; el ítem sin preferencia (tipo nil) va al final.
  defp detallar(seleccion) do
    for tipo <- @tipos ++ [nil], cantidad = Map.get(seleccion, tipo) do
      %{tipo_asiento: tipo, cantidad: cantidad}
    end
  end

  # Reparte el cupo: primero los tipos pedidos explícitamente y después los asientos sin
  # preferencia (tipo nil), que toman lo que quede empezando por el tipo menos buscado.
  # Retorna {:ok, disponibles_restantes, asientos_asignados_por_tipo} o :sin_cupo.
  defp asignar(disponibles, seleccion) do
    {sin_preferencia, por_tipo} = Map.pop(seleccion, nil, 0)

    if Enum.all?(por_tipo, fn {tipo, cantidad} -> Map.get(disponibles, tipo, 0) >= cantidad end) do
      restantes =
        Enum.reduce(por_tipo, disponibles, fn {tipo, cantidad}, acc ->
          Map.update!(acc, tipo, &(&1 - cantidad))
        end)

      {restantes, asignados, faltan} =
        Enum.reduce(@orden_sin_preferencia, {restantes, por_tipo, sin_preferencia}, fn
          tipo, {disp, asignados, faltan} ->
            tomar = min(faltan, Map.get(disp, tipo, 0))

            if tomar > 0 do
              {Map.update!(disp, tipo, &(&1 - tomar)),
               Map.update(asignados, tipo, tomar, &(&1 + tomar)), faltan - tomar}
            else
              {disp, asignados, faltan}
            end
        end)

      if faltan == 0, do: {:ok, restantes, asignados}, else: :sin_cupo
    else
      :sin_cupo
    end
  end

  defp comprar_nueva(%__MODULE__{estado: :expirado} = core, _usuario_id, _tipo, _key, _metadata) do
    {:error, :vuelo_expirado, core}
  end

  defp comprar_nueva(%__MODULE__{estado: :agotado} = core, _usuario_id, _tipo, _key, _metadata) do
    {:error, :vuelo_agotado, core}
  end

  defp comprar_nueva(
         %__MODULE__{estado: :activo} = core,
         usuario_id,
         seleccion,
         idempotency_key,
         metadata
       ) do
    asignacion = asignar(core.disponibles, seleccion)

    if asignacion != :sin_cupo do
      {:ok, nuevos_disponibles, asientos} = asignacion

      total_remanente = Enum.sum(Map.values(nuevos_disponibles))
      nuevo_estado = if total_remanente == 0, do: :agotado, else: :activo

      compra_id =
        Map.get(metadata, :compra_id) ||
          Map.get(metadata, "compra_id") ||
          idempotency_key ||
          "compra_#{core.id}_#{map_size(core.compras) + 1}"

      timestamp =
        Map.get(metadata, :timestamp) ||
          Map.get(metadata, "timestamp") ||
          0

      compra = %{
        id: compra_id,
        vuelo_id: core.id,
        usuario_id: usuario_id,
        asientos: asientos,
        solicitado: detallar(seleccion),
        timestamp: timestamp
      }

      nuevas_idempotencias =
        if idempotency_key do
          Map.put(core.idempotencias, idempotency_key, compra)
        else
          core.idempotencias
        end

      nuevo_core = %__MODULE__{
        core
        | disponibles: nuevos_disponibles,
          estado: nuevo_estado,
          version: core.version + 1,
          compras: Map.put(core.compras, compra_id, compra),
          idempotencias: nuevas_idempotencias
      }

      {:ok, compra, nuevo_core}
    else
      {:error, :sin_cupo_del_tipo, core}
    end
  end

  # Tipos que se pueden pedir al comprar: los del vuelo, o nil (sin preferencia)
  defp normalizar_tipo(nil), do: {:ok, nil}
  defp normalizar_tipo(tipo) when tipo in @tipos, do: {:ok, tipo}

  defp normalizar_tipo(tipo) when is_binary(tipo) do
    case String.downcase(tipo) do
      "ventana" -> {:ok, :ventana}
      "pasillo" -> {:ok, :pasillo}
      "entre_asientos" -> {:ok, :entre_asientos}
      _ -> :error
    end
  end

  defp normalizar_tipo(_), do: :error
end
