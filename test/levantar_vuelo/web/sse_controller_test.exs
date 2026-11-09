defmodule LevantarVuelo.Web.SseControllerTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias LevantarVuelo.Store.Notificaciones
  alias LevantarVuelo.Web.SseController

  # Adaptador que simula un cliente desconectado: acepta abrir el stream pero falla al escribir.
  defmodule ClienteDesconectado do
    def send_chunked(state, _status, _headers), do: {:ok, nil, state}
    def chunk(_state, _body), do: {:error, :closed}
  end

  defp registrar(usuario, ids) do
    for id <- ids do
      Notificaciones.registrar_recibida(%{
        id: "#{id}_#{usuario}",
        usuario_id: usuario,
        tipo: "prueba"
      })
    end
  end

  test "el catch-up entrega las pendientes en orden y las marca como leídas" do
    usuario = "sse_ok_#{System.unique_integer([:positive])}"
    registrar(usuario, ["n1", "n2"])

    task =
      Task.async(fn ->
        conn(:get, "/") |> SseController.stream(usuario)
      end)

    Process.sleep(50)
    assert [{pid, _}] = Registry.lookup(LevantarVuelo.SseRegistry, usuario)
    send(pid, :cerrar_stream)
    conn = Task.await(task, 2000)

    ids =
      Regex.scan(~r/^data: (.+)$/m, conn.resp_body)
      |> Enum.map(fn [_, json] -> Jason.decode!(json)["id"] end)

    assert ids == ["n1_#{usuario}", "n2_#{usuario}"]
    assert Notificaciones.obtener_pendientes(usuario) == []
  end

  test "si el cliente está desconectado, las notificaciones siguen pendientes" do
    usuario = "sse_caido_#{System.unique_integer([:positive])}"
    registrar(usuario, ["n1", "n2", "n3"])

    conn = %{conn(:get, "/") | adapter: {ClienteDesconectado, nil}}

    # No queda en el bucle: retorna al primer fallo de escritura
    task = Task.async(fn -> SseController.stream(conn, usuario) end)
    assert %Plug.Conn{} = Task.await(task, 1000)

    assert length(Notificaciones.obtener_pendientes(usuario)) == 3
  end
end
