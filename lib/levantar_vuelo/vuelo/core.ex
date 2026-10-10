defmodule LevantarVuelo.Vuelo.Core do
  @moduledoc """
  Functional Core para la gestión del inventario y estado de un vuelo.

  Diseño estricto para Consenso Raft (:ra en Fase 3):
  - Determinismo matemático absoluto: sin efectos colaterales, sin llamadas a reloj del sistema
    ni generadores de números pseudoaleatorios.
  - Toda la metadata no determinista (id de vuelo, timestamp, compra_id) es provista desde la frontera.
  - Inventario estricto y monotónicamente decreciente por tipo de asiento (:ventana, :pasillo, :medio).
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
  Transición de estado pura para la compra de un asiento.

  Determinismo estricto:
  - Recibe `metadata` (mapa con `:timestamp` y `:compra_id`) inyectado desde la frontera.
  - Si `idempotency_key` ya fue procesada, retorna la compra previa sin mutar inventario.
  - Si el stock del tipo se agota, rechaza con `{:error, :sin_cupo_del_tipo, core}`.
  - Si el total de asientos remanentes llega a 0, muta a `:agotado`.
  """
  def comprar_asiento(core, usuario_id, tipo, idempotency_key, metadata \\ %{})

  def comprar_asiento(%__MODULE__{estado: :expirado} = core, _usuario_id, _tipo, _idempotency_key, _metadata) do
    {:error, :vuelo_expirado, core}
  end

  def comprar_asiento(%__MODULE__{estado: :agotado} = core, _usuario_id, _tipo, idempotency_key, _metadata) do
    if idempotency_key && Map.has_key?(core.idempotencias, idempotency_key) do
      {:ok, Map.get(core.idempotencias, idempotency_key), core}
    else
      {:error, :vuelo_agotado, core}
    end
  end

  def comprar_asiento(%__MODULE__{estado: :activo} = core, usuario_id, tipo_asiento, idempotency_key, metadata) do
    if idempotency_key && Map.has_key?(core.idempotencias, idempotency_key) do
      {:ok, Map.get(core.idempotencias, idempotency_key), core}
    else
      tipo = normalizar_tipo(tipo_asiento)
      stock_actual = Map.get(core.disponibles, tipo, 0)

      if stock_actual > 0 do
        nuevo_stock = stock_actual - 1
        nuevos_disponibles = Map.put(core.disponibles, tipo, nuevo_stock)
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
          usuario_id: to_string(usuario_id),
          tipo_asiento: tipo,
          timestamp: timestamp
        }

        nuevas_compras = Map.put(core.compras, compra_id, compra)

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
            compras: nuevas_compras,
            idempotencias: nuevas_idempotencias
        }

        {:ok, compra, nuevo_core}
      else
        {:error, :sin_cupo_del_tipo, core}
      end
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
  defp normalizar_tipo(tipo) when is_atom(tipo), do: tipo

  defp normalizar_tipo(tipo) when is_binary(tipo) do
    case String.downcase(tipo) do
      "ventana" -> :ventana
      "pasillo" -> :pasillo
      "entre_asientos" -> :entre_asientos
      _ -> :desconocido
    end
  end

  defp normalizar_tipo(_), do: :desconocido
end
