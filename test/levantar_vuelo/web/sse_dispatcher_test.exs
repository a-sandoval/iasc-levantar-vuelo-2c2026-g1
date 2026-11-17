defmodule LevantarVuelo.Web.SseDispatcherTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.Store.Notificaciones
  alias LevantarVuelo.Vuelo

  # Reintenta `condicion` hasta que devuelva algo truthy o se agoten los intentos
  defp esperar(condicion, intentos \\ 100) do
    case condicion.() do
      resultado when resultado not in [nil, false] ->
        resultado

      _ when intentos > 0 ->
        Process.sleep(10)
        esperar(condicion, intentos - 1)

      _ ->
        flunk("la condición no se cumplió a tiempo")
    end
  end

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
    {:ok, _} = Vuelo.comprar(vuelo_id, "comprador", "ventana", "k-comprador")

    notificaciones =
      esperar(fn ->
        case Notificaciones.obtener_pendientes(usuario) do
          [_, _] = notifs -> notifs
          _ -> false
        end
      end)

    despues = System.system_time(:millisecond)

    assert [publicado, cerrado] = notificaciones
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
