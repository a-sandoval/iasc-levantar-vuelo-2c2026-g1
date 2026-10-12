defmodule LevantarVuelo.Vuelo.Core do
  @moduledoc """
  Functional Core para la gestión del inventario y estado de un vuelo.

  Diseño estricto para Consenso Raft (:ra en Fase 3):
  - Determinismo matemático absoluto: sin efectos colaterales, sin llamadas a reloj del sistema
    ni generadores de números pseudoaleatorios.
  - Toda la metadata no determinista (id de vuelo, timestamp, compra_id) es provista desde la frontera.
  - Inventario estricto y monotónicamente decreciente por tipo de asiento (:ventana, :pasillo, :entre_asientos).
  - Idempotencia transaccional pura: las compras procesadas viajan en el estado replicado.
  - Máquina de estados finita: :activo -> :agotado | :expirado.
  """

  @tipos [:ventana, :pasillo, :entre_asientos]

  @enforce_keys [:id, :origen, :destino, :tipo_avion, :fecha_hora, :tiempo_oferta_ms]
  defstruct [
    :id,
    :origen,
    :destino,
    :tipo_avion,
    :fecha_hora,
    :tiempo_oferta_ms,
    disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0},
    estado: :activo,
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
  Asume que `attrs` contiene `:id`, `:origen`, `:destino`, `:tipo_avion`, `:fecha_hora`, `:tiempo_oferta_ms` y opcionalmente `:asientos`.
  Cero generación de IDs aleatorios: el ID debe ser provisto por el llamador.
  """
  def new(attrs) do
    id = to_string(attrs[:id] || attrs["id"] || raise(ArgumentError, "Se requiere :id para construir Vuelo.Core"))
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
      origen: origen,
      destino: destino,
      tipo_avion: tipo_avion,
      fecha_hora: fecha_hora,
      tiempo_oferta_ms: tiempo_oferta_ms,
      disponibles: disponibles,
      estado: estado,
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

  `seleccion` es un tipo de asiento (un asiento) o un mapa `%{tipo => cantidad}`,
  por ejemplo `%{ventana: 2, pasillo: 1}`. La compra es atómica: se confirman todos
  los asientos pedidos o ninguno.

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
  Normaliza una selección de asientos a un mapa `%{tipo => cantidad}` con cantidades positivas.
  Acepta un tipo suelto (un asiento) o un mapa con claves átomo o texto.
  """
  def normalizar_seleccion(seleccion) when is_map(seleccion) and not is_struct(seleccion) do
    seleccion
    |> Enum.reduce_while({:ok, %{}}, fn {tipo, cantidad}, {:ok, acc} ->
      case normalizar_tipo(tipo) do
        {:ok, tipo} when is_integer(cantidad) and cantidad > 0 ->
          {:cont, {:ok, Map.update(acc, tipo, cantidad, &(&1 + cantidad))}}

        {:ok, _tipo} when cantidad == 0 ->
          {:cont, {:ok, acc}}

        {:ok, _tipo} ->
          {:halt, {:error, :asientos_invalidos}}

        :error ->
          {:halt, {:error, :tipo_asiento_invalido}}
      end
    end)
    |> case do
      {:ok, asientos} when map_size(asientos) == 0 -> {:error, :asientos_invalidos}
      resultado -> resultado
    end
  end

  def normalizar_seleccion(tipo) do
    case normalizar_tipo(tipo) do
      {:ok, tipo} -> {:ok, %{tipo => 1}}
      :error -> {:error, :tipo_asiento_invalido}
    end
  end

  @doc """
  Transición pura de expiración. Conmuta el estado a :expirado si estaba :activo.
  Si el vuelo ya estaba agotado, permanece agotado.
  """
  def expirar(%__MODULE__{estado: :agotado} = core), do: {:ok, core}

  def expirar(%__MODULE__{} = core) do
    {:ok, %__MODULE__{core | estado: :expirado}}
  end

  @doc """
  Calcula la suma total de asientos disponibles en el vuelo.
  """
  def total_asientos(%__MODULE__{disponibles: disponibles}) do
    Enum.sum(Map.values(disponibles))
  end

  # Helpers privados
  defp buscar_idempotente(_idempotencias, nil, _usuario_id, _asientos), do: :nueva

  defp buscar_idempotente(idempotencias, idempotency_key, usuario_id, asientos) do
    case Map.get(idempotencias, idempotency_key) do
      nil -> :nueva
      %{usuario_id: ^usuario_id, asientos: ^asientos} = compra -> {:ok, compra}
      _otra -> :conflicto
    end
  end

  defp comprar_nueva(%__MODULE__{estado: :expirado} = core, _usuario_id, _tipo, _key, _metadata) do
    {:error, :vuelo_expirado, core}
  end

  defp comprar_nueva(%__MODULE__{estado: :agotado} = core, _usuario_id, _tipo, _key, _metadata) do
    {:error, :vuelo_agotado, core}
  end

  defp comprar_nueva(%__MODULE__{estado: :activo} = core, usuario_id, asientos, idempotency_key, metadata) do
    hay_cupo? =
      Enum.all?(asientos, fn {tipo, cantidad} -> Map.get(core.disponibles, tipo, 0) >= cantidad end)

    if hay_cupo? do
      nuevos_disponibles =
        Enum.reduce(asientos, core.disponibles, fn {tipo, cantidad}, acc ->
          Map.update!(acc, tipo, &(&1 - cantidad))
        end)

      # Compatibilidad: una compra de un único asiento conserva su tipo en :tipo_asiento
      tipo_asiento =
        case Map.to_list(asientos) do
          [{tipo, 1}] -> tipo
          _ -> nil
        end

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
        tipo_asiento: tipo_asiento,
        asientos: asientos,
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
          compras: Map.put(core.compras, compra_id, compra),
          idempotencias: nuevas_idempotencias
      }

      {:ok, compra, nuevo_core}
    else
      {:error, :sin_cupo_del_tipo, core}
    end
  end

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
