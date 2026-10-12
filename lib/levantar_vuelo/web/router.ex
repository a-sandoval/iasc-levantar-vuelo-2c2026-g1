defmodule LevantarVuelo.Web.Router do
  @moduledoc """
  Router HTTP REST y SSE de Levantar Vuelo (Thin Controller).

  Responsabilidad exclusiva:
  - Parseo y validación básica del protocolo HTTP.
  - Delegación de casos de uso al módulo de dominio `LevantarVuelo.Vuelo`.
  - Mapeo de resultados a respuestas y códigos de estado HTTP.
  - Serialización de respuestas JSON.
  """

  use Plug.Router

  alias LevantarVuelo.Vuelo
  alias LevantarVuelo.Web.SseController

  plug Plug.Logger
  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason

  plug :match
  plug :dispatch

  # ============================================================================
  # Endpoints REST
  # ============================================================================

  # POST /vuelos - Publicar un nuevo vuelo
  post "/vuelos" do
    case Vuelo.publicar(conn.body_params) do
      {:ok, estado} ->
        json_response(conn, 201, %{
          status: "vuelo_publicado",
          vuelo: serializar(estado)
        })

      {:error, :parametros_invalidos} ->
        json_response(conn, 400, %{
          error: "parametros_invalidos",
          mensaje:
            "Se requiere origen, destino, tipo_avion, fecha_hora, tiempo_oferta_ms y asientos " <>
              "(cantidades enteras por tipo ventana, pasillo y/o entre_asientos, con al menos un asiento)"
        })

      {:error, :fecha_invalida} ->
        json_response(conn, 400, %{
          error: "fecha_invalida",
          mensaje: "fecha_hora debe ser una fecha y horario válidos en formato AAAA-MM-DDTHH:MM"
        })

      {:error, :vuelo_ya_existe} ->
        json_response(conn, 409, %{
          error: "vuelo_ya_existe",
          mensaje: "Ya existe un vuelo activo o historico con el ID especificado"
        })

      {:error, reason} ->
        json_response(conn, 500, %{
          error: "error_al_iniciar_vuelo",
          detalle: inspect(reason)
        })
    end
  end

  # POST /alertas - Crear criterio de búsqueda para un usuario
  post "/alertas" do
    params = conn.body_params
    usuario_id = params["usuario_id"]
    origen = params["origen"]
    destino = params["destino"]
    fecha_inicio = params["fecha_inicio"]
    fecha_fin = params["fecha_fin"]

    case Vuelo.crear_alerta(usuario_id, origen, destino, fecha_inicio, fecha_fin) do
      {:ok, info} ->
        json_response(conn, 201, %{
          status: "alerta_creada",
          usuario_id: info.usuario_id,
          ruta: info.ruta,
          fecha_inicio: info.fecha_inicio,
          fecha_fin: info.fecha_fin
        })

      {:error, :parametros_invalidos} ->
        json_response(conn, 400, %{
          error: "parametros_invalidos",
          mensaje:
            "Se requiere usuario_id, origen, destino, fecha_inicio y fecha_fin (con fecha_inicio <= fecha_fin)"
        })

      {:error, :fecha_invalida} ->
        json_response(conn, 400, %{
          error: "fecha_invalida",
          mensaje: "fecha_inicio y fecha_fin deben ser fechas válidas en formato AAAA-MM-DD"
        })
    end
  end

  # GET /alertas?usuario_id=... - Listar alertas de un usuario
  get "/alertas" do
    conn = fetch_query_params(conn)
    usuario_id = conn.query_params["usuario_id"]

    case Vuelo.listar_alertas(usuario_id) do
      {:ok, alertas} ->
        json_response(conn, 200, %{
          usuario_id: usuario_id,
          alertas: alertas,
          total: length(alertas)
        })

      {:error, :parametro_faltante} ->
        json_response(conn, 400, %{
          error: "parametro_faltante",
          mensaje: "Se requiere ?usuario_id=... para listar las alertas"
        })
    end
  end

  # POST /reservas - Compra atómica (uno o varios asientos) con Two-Step Fallback estricto
  post "/reservas" do
    params = conn.body_params
    vuelo_id = params["vuelo_id"]
    usuario_id = params["usuario_id"]
    idempotency_key = params["idempotency_key"]

    # Un asiento con "tipo_asiento", o varios con "asientos":
    #   {"ventana": 2, "pasillo": 1}  o  [{"tipo_asiento": "ventana", "cantidad": 2}, {"tipo_asiento": null}]
    # Un tipo_asiento null (o ausente) pide un asiento sin preferencia: el vuelo asigna el que quede.
    seleccion =
      case {params["asientos"], params["tipo_asiento"]} do
        {nil, tipo_asiento} -> {:ok, tipo_asiento}
        {asientos, nil} when is_map(asientos) or is_list(asientos) -> {:ok, asientos}
        _ -> :error
      end

    resultado =
      case seleccion do
        {:ok, pedido} -> Vuelo.comprar(vuelo_id, usuario_id, pedido, idempotency_key)
        :error -> {:error, :asientos_invalidos}
      end

    case resultado do
      {:ok, compra} ->
        json_response(conn, 200, %{status: "confirmada", compra: compra})

      {:error, :sin_cupo_del_tipo} ->
        {:ok, pedido} = seleccion

        json_response(conn, 409, %{
          error: "sin_cupo_del_tipo",
          solicitado: Vuelo.detalle_solicitado(pedido),
          disponibles: disponibles_actuales(vuelo_id),
          mensaje: "No hay cupo para todos los asientos solicitados; no se compró ninguno. Elegir otra selección"
        })

      {:error, :asientos_invalidos} ->
        json_response(conn, 400, %{
          error: "asientos_invalidos",
          mensaje:
            "Enviar tipo_asiento (un asiento; null = sin preferencia) o asientos " <>
              "(cantidades enteras positivas por tipo, o lista de {tipo_asiento, cantidad}), no ambos"
        })

      {:error, :tipo_asiento_invalido} ->
        json_response(conn, 400, %{
          error: "tipo_asiento_invalido",
          mensaje: "El tipo de asiento debe ser ventana, pasillo, entre_asientos o null (sin preferencia)"
        })

      {:error, :idempotency_key_en_conflicto} ->
        json_response(conn, 409, %{
          error: "idempotency_key_en_conflicto",
          mensaje: "La idempotency_key ya fue usada en este vuelo por otro usuario o para otro tipo de asiento"
        })

      {:error, :no_disponible} ->
        json_response(conn, 503, %{
          error: "vuelo_no_disponible",
          mensaje: "El vuelo no pudo responder; reintentar con la misma idempotency_key"
        })

      {:error, :vuelo_agotado} ->
        json_response(conn, 409, %{
          error: "vuelo_agotado",
          mensaje: "Todos los asientos del vuelo han sido vendidos"
        })

      {:error, :vuelo_expirado} ->
        json_response(conn, 410, %{
          error: "vuelo_expirado",
          mensaje: "El tiempo de oferta de este vuelo ha expirado"
        })

      {:error, :vuelo_finalizado, motivo} ->
        json_response(conn, 410, %{
          error: "vuelo_finalizado",
          motivo: motivo,
          mensaje: "El vuelo ya no acepta compras porque ha finalizado"
        })

      {:error, :vuelo_no_encontrado} ->
        json_response(conn, 404, %{
          error: "vuelo_no_encontrado",
          mensaje: "El vuelo especificado no existe en el sistema"
        })

      {:error, :parametros_invalidos} ->
        json_response(conn, 400, %{
          error: "parametros_invalidos",
          mensaje: "Se requiere vuelo_id y usuario_id como texto (idempotency_key es opcional, también texto)"
        })
    end
  end

  # GET /vuelos - Listado combinado del catálogo (RAM + VuelosHistoricos)
  # Query params opcionales: origen, destino, estado, min_ventana, min_pasillo, min_entre_asientos
  get "/vuelos" do
    conn = fetch_query_params(conn)
    filtros = extraer_filtros(conn.query_params)
    catalogo = Vuelo.listar()

    activos = Enum.filter(catalogo.vuelos_activos, &aplicar_filtros(&1, filtros))
    historicos = Enum.filter(catalogo.vuelos_historicos, &aplicar_filtros(&1, filtros))

    json_response(conn, 200, %{
      vuelos_activos: Enum.map(activos, &serializar/1),
      vuelos_historicos: Enum.map(historicos, &serializar/1),
      total_activos: length(activos),
      total_historicos: length(historicos)
    })
  end

  # GET /vuelos/:id/reservas - Detalle completo con compras
  get "/vuelos/:id/reservas" do
    case Vuelo.obtener(id) do
      {:ok, origen_datos, vuelo} ->
        json_response(conn, 200, %{
          origen_datos: to_string(origen_datos),
          vuelo: serializar(vuelo)
        })

      {:error, :vuelo_no_encontrado} ->
        json_response(conn, 404, %{
          error: "vuelo_no_encontrado",
          mensaje: "El identificador no corresponde a ningún vuelo activo ni histórico"
        })
    end
  end

  # GET /vuelos/:id - Two-Step Fallback
  get "/vuelos/:id" do
    case Vuelo.obtener(id) do
      {:ok, origen_datos, vuelo} ->
        json_response(conn, 200, %{
          origen_datos: to_string(origen_datos),
          vuelo: serializar(vuelo)
        })

      {:error, :vuelo_no_encontrado} ->
        json_response(conn, 404, %{
          error: "vuelo_no_encontrado",
          mensaje: "El identificador no corresponde a ningún vuelo activo ni histórico"
        })
    end
  end

  # GET /notificaciones/stream?usuario_id=... - Conexión SSE
  get "/notificaciones/stream" do
    conn = fetch_query_params(conn)
    usuario_id = conn.query_params["usuario_id"]

    if usuario_id && usuario_id != "" do
      SseController.stream(conn, usuario_id)
    else
      json_response(conn, 400, %{
        error: "parametro_faltante",
        mensaje: "Se requiere ?usuario_id=... para el stream SSE"
      })
    end
  end

  match _ do
    json_response(conn, 404, %{error: "ruta_no_encontrada"})
  end

  # ============================================================================
  # Helpers privados
  # ============================================================================

  defp json_response(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(data))
  end

  # Cupo vigente para que el cliente pueda elegir otra selección (nil si el vuelo ya cerró)
  defp disponibles_actuales(vuelo_id) do
    case Vuelo.obtener(vuelo_id) do
      {:ok, :memoria_activa, vuelo} -> vuelo.disponibles
      _ -> nil
    end
  end

  defp extraer_filtros(params) do
    %{
      origen: params["origen"],
      destino: params["destino"],
      estado: params["estado"],
      min_ventana: parse_entero(params["min_ventana"]),
      min_pasillo: parse_entero(params["min_pasillo"]),
      min_entre_asientos: parse_entero(params["min_entre_asientos"])
    }
  end

  defp parse_entero(nil), do: nil

  defp parse_entero(valor) do
    case Integer.parse(valor) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp aplicar_filtros(vuelo, filtros) do
    disponibles = Map.get(vuelo, :disponibles) || %{}

    cumple_campo?(filtros.origen, Map.get(vuelo, :origen)) and
      cumple_campo?(filtros.destino, Map.get(vuelo, :destino)) and
      cumple_campo?(filtros.estado, to_string(Map.get(vuelo, :estado))) and
      cumple_minimo?(filtros.min_ventana, Map.get(disponibles, :ventana, 0)) and
      cumple_minimo?(filtros.min_pasillo, Map.get(disponibles, :pasillo, 0)) and
      cumple_minimo?(filtros.min_entre_asientos, Map.get(disponibles, :entre_asientos, 0))
  end

  defp cumple_campo?(nil, _), do: true
  defp cumple_campo?(esperado, valor), do: valor == esperado

  defp cumple_minimo?(nil, _), do: true
  defp cumple_minimo?(minimo, disponible), do: disponible >= minimo

  defp serializar(data) when is_struct(data) do
    data
    |> Map.from_struct()
    |> Map.delete(:idempotencias)
    |> serializar()
  end

  defp serializar(data) when is_map(data) do
    data
    |> Map.delete("idempotencias")
    |> Map.delete(:idempotencias)
    |> Map.new(fn {k, v} -> {to_string(k), serializar(v)} end)
  end

  defp serializar(data), do: data
end
