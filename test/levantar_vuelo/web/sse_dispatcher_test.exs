defmodule LevantarVuelo.Web.SseDispatcherTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.Store.Notificaciones
  alias LevantarVuelo.Vuelo

  # Espera a que el dispatcher haya procesado los eventos que tenía encolados
  defp esperar_dispatcher, do: :sys.get_state(LevantarVuelo.Web.SseDispatcher)

  test "las notificaciones de un vuelo vencen: la de publicación al terminar la oferta y la de cierre tras la retención" do
    usuario = "user_disp_#{System.unique_integer([:positive])}"
    vuelo_id = "VUE-DISP-#{System.unique_integer([:positive])}"
    {:ok, _} = Vuelo.crear_alerta(usuario, "EZE", "GRU", "2026-11-01", "2026-11-30")

    antes = System.system_time(:millisecond)

    {:ok, %{id: vuelo_id}} =
      Vuelo.publicar(%{
        "aerolinea" => "AR",
        "numero_vuelo" => vuelo_id,
        "origen" => "EZE",
        "destino" => "GRU",
        "tipo_avion" => "Boeing 737",
        "fecha_hora" => "2026-11-15T14:30",
        "tiempo_oferta_ms" => 120_000,
        "asientos" => %{"ventana" => 1}
      })

    # Comprar el único asiento cierra el vuelo
    {:ok, _} = Vuelo.comprar(vuelo_id, "comprador", "ventana")
    esperar_dispatcher()
    despues = System.system_time(:millisecond)

    assert [publicado, cerrado] = Notificaciones.obtener_pendientes(usuario)
    assert publicado.tipo == "vuelo_publicado"
    assert cerrado.tipo == "vuelo_cerrado"

    retencion = Notificaciones.retencion_ms()
    assert publicado.expira_en in (antes + 120_000 + retencion)..(despues + 120_000 + retencion)
    assert cerrado.expira_en in (antes + retencion)..(despues + retencion)

    # Pasada la retención desde el cierre solo queda el aviso de publicación; después, ninguno
    assert [^publicado] = Notificaciones.obtener_pendientes(usuario, cerrado.expira_en + 1)
    assert [] = Notificaciones.obtener_pendientes(usuario, publicado.expira_en + 1)
  end
end
