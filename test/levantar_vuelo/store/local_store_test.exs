defmodule LevantarVuelo.Store.LocalStoreTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.Store.Suscripciones
  alias LevantarVuelo.Store.Notificaciones

  describe "VuelosHistoricos (Repositorio Cold Path)" do
    test "guarda y recupera un vuelo finalizado por su ID" do
      snapshot = %{
        id: "TEST-HIST-1",
        origen: "EZE",
        destino: "MAD",
        estado: :agotado,
        disponibles: %{ventana: 0, pasillo: 0, medio: 0}
      }

      assert :ok = VuelosHistoricos.guardar(snapshot)
      assert {:ok, recuperado} = VuelosHistoricos.obtener("TEST-HIST-1")
      assert recuperado.id == "TEST-HIST-1"
      assert recuperado.estado == :agotado
    end

    test "retorna :error si el vuelo no existe en históricos" do
      assert :error = VuelosHistoricos.obtener("INEXISTENTE-999")
    end

    test "lista todos los vuelos históricos" do
      VuelosHistoricos.guardar(%{id: "V-A", origen: "A", destino: "B", estado: :expirado})
      VuelosHistoricos.guardar(%{id: "V-B", origen: "C", destino: "D", estado: :agotado})

      vuelos = VuelosHistoricos.listar()
      ids = Enum.map(vuelos, & &1.id)
      assert "V-A" in ids
      assert "V-B" in ids
    end
  end

  describe "Suscripciones (Repositorio G-Set)" do
    test "registra alertas y busca suscriptores por ruta O(1)" do
      Suscripciones.guardar("user_juan", "EZE", "JFK")
      Suscripciones.guardar("user_maria", "EZE", "JFK")
      Suscripciones.guardar("user_pedro", "EZE", "MIA")

      suscriptores_jfk = Suscripciones.buscar_suscriptores("EZE", "JFK")
      assert "user_juan" in suscriptores_jfk
      assert "user_maria" in suscriptores_jfk
      refute "user_pedro" in suscriptores_jfk

      alertas_juan = Suscripciones.listar_por_usuario("user_juan")
      assert %{origen: "EZE", destino: "JFK"} in alertas_juan
    end
  end

  describe "Notificaciones (Repositorio 2P-Set CvRDT: Pendientes = Recibidas \\ Leídas)" do
    test "calcula correctamente las pendientes descontando las marcadas como leídas" do
      usuario = "user_crdt_1"

      notif1 = %{id: "notif-1", usuario_id: usuario, mensaje: "Vuelo publicado 1"}
      notif2 = %{id: "notif-2", usuario_id: usuario, mensaje: "Vuelo publicado 2"}
      notif3 = %{id: "notif-3", usuario_id: usuario, mensaje: "Vuelo publicado 3"}

      Notificaciones.registrar_recibida(notif1)
      Notificaciones.registrar_recibida(notif2)
      Notificaciones.registrar_recibida(notif3)

      # Inicialmente tiene 3 pendientes
      pendientes_inicial = Notificaciones.obtener_pendientes(usuario)
      assert length(pendientes_inicial) == 3

      # Usuario lee la notificación 2 (tombstone en :notificaciones_leidas)
      Notificaciones.marcar_leida("notif-2", usuario)

      pendientes_despues = Notificaciones.obtener_pendientes(usuario)
      ids_pendientes = Enum.map(pendientes_despues, & &1.id)

      assert "notif-1" in ids_pendientes
      refute "notif-2" in ids_pendientes
      assert "notif-3" in ids_pendientes
      assert length(pendientes_despues) == 2
    end
  end
end
