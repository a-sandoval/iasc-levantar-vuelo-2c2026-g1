defmodule LevantarVuelo.Web.SseController do
  @moduledoc """
  Controlador para conexiones Server-Sent Events (SSE).

  Implementa el flujo híbrido reactivo Push / Pull libre de condiciones de carrera:
  1. Fase PUSH (Suscripción primero): Registra el proceso en `LevantarVuelo.SseRegistry`
     antes de drenar datos para no perder ningún evento que ocurra concurrentemente.
  2. Fase PULL (Catch-up Inicial): Recupera notificaciones pendientes desde
     el 2P-Set en `Notificaciones`, las envía en el stream y marca como leída cada una
     recién después de escribirla. Si el cliente se desconecta, el resto queda pendiente.
  3. Bucle en vivo: Atiende eventos en tiempo real deduplicando con los ya entregados
     durante la fase de catch-up.
  """

  import Plug.Conn
  alias LevantarVuelo.Store.Notificaciones

  def stream(conn, usuario_id) do
    usr = to_string(usuario_id)

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    # 1. Fase PUSH: Suscripción previa al Registry para evitar ventana de carrera
    Registry.register(LevantarVuelo.SseRegistry, usr, [])

    # 2. Fase PULL: Catch-up inicial de eventos generados mientras estuvo desconectado
    pendientes = Notificaciones.obtener_pendientes(usr)

    catch_up =
      Enum.reduce_while(pendientes, {:ok, conn, MapSet.new()}, fn notif, {:ok, c, acc} ->
        case enviar(c, notif, usr) do
          {:ok, new_c} -> {:cont, {:ok, new_c, MapSet.put(acc, notif.id)}}
          {:error, _reason} -> {:halt, {:error, c}}
        end
      end)

    case catch_up do
      {:ok, conn, enviados} ->
        # 3. Sostiene el stream abierto despachando eventos conforme llegan
        loop_stream(conn, usr, enviados)

      {:error, conn} ->
        # El cliente se desconectó: lo no enviado sigue pendiente para la próxima conexión
        conn
    end
  end

  # Una notificación se marca como leída recién cuando se pudo escribir en el stream.
  defp enviar(conn, notif, usuario_id) do
    payload = "data: " <> Jason.encode!(notif) <> "\n\n"

    with {:ok, new_conn} <- chunk(conn, payload) do
      Notificaciones.marcar_leida(notif.id, usuario_id)
      {:ok, new_conn}
    end
  end

  defp loop_stream(conn, usuario_id, enviados) do
    receive do
      {:sse_event, notif} ->
        if MapSet.member?(enviados, notif.id) do
          # Deduplicación: ya fue entregado en la fase de catch-up inicial
          loop_stream(conn, usuario_id, enviados)
        else
          case enviar(conn, notif, usuario_id) do
            {:ok, new_conn} ->
              loop_stream(new_conn, usuario_id, MapSet.put(enviados, notif.id))

            {:error, _reason} ->
              conn
          end
        end

      :cerrar_stream ->
        conn
    after
      25_000 ->
        # Heartbeat SSE para mantener activa la conexión frente a proxies
        case chunk(conn, ": ping\n\n") do
          {:ok, new_conn} -> loop_stream(new_conn, usuario_id, enviados)
          {:error, _} -> conn
        end
    end
  end
end
