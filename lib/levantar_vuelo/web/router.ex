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
            "Se requiere origen, destino, tipo_avion, fecha_hora, asientos y tiempo_oferta_ms"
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

  # POST /reservas - Compra atómica con Two-Step Fallback estricto
  post "/reservas" do
    params = conn.body_params
    vuelo_id = params["vuelo_id"]
    usuario_id = params["usuario_id"]
    tipo_asiento = params["tipo_asiento"] || "ventana"
    idempotency_key = params["idempotency_key"]

    case Vuelo.comprar(vuelo_id, usuario_id, tipo_asiento, idempotency_key) do
      {:ok, compra} ->
        json_response(conn, 200, %{status: "confirmada", compra: compra})

      {:error, :sin_cupo_del_tipo} ->
        json_response(conn, 409, %{
          error: "sin_cupo_del_tipo",
          tipo_asiento: tipo_asiento,
          mensaje: "No quedan asientos disponibles del tipo solicitado"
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
          mensaje: "Se requiere vuelo_id y usuario_id"
        })
    end
  end

  # GET /vuelos - Listado combinado del catálogo (RAM + VuelosHistoricos)
  get "/vuelos" do
    catalogo = Vuelo.listar()

    json_response(conn, 200, %{
      vuelos_activos: Enum.map(catalogo.vuelos_activos, &serializar/1),
      vuelos_historicos: Enum.map(catalogo.vuelos_historicos, &serializar/1),
      total_activos: catalogo.total_activos,
      total_historicos: catalogo.total_historicos
    })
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
