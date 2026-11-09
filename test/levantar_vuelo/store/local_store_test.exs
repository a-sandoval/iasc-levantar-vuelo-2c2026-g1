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
        tipo_avion: "Boeing 737",
        fecha_hora: "2026-11-15T14:30",
        tiempo_oferta_ms: 120_000,
        estado: :agotado,
        disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0}
      }

      assert :ok = VuelosHistoricos.guardar(snapshot)
      assert {:ok, recuperado} = VuelosHistoricos.obtener("TEST-HIST-1")
      assert recuperado.id == "TEST-HIST-1"
      assert recuperado.estado == :agotado
      assert recuperado.tipo_avion == "Boeing 737"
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

  describe "Suscripciones (Repositorio G-Set con rango de fechas)" do
    test "registra alertas por rango [fecha_inicio, fecha_fin] y busca suscriptores por fecha_hora" do
      # Alerta de día puntual (inicio == fin)
      Suscripciones.guardar("user_fecha_15", "EZE", "JFK", "2026-11-15", "2026-11-15")
      # Alerta de mes completo (primer y último día)
      Suscripciones.guardar("user_mes_nov", "EZE", "JFK", "2026-11-01", "2026-11-30")
      # Otra ruta
      Suscripciones.guardar("user_otro_destino", "EZE", "MIA", "2026-11-15", "2026-11-15")
      # Mes siguiente
      Suscripciones.guardar("user_mes_dic", "EZE", "JFK", "2026-12-01", "2026-12-31")

      # Vuelo el 15 de noviembre: coincide el puntual del 15 y el del mes de noviembre
      suscriptores_15_nov = Suscripciones.buscar_suscriptores("EZE", "JFK", "2026-11-15T10:00")
      assert "user_fecha_15" in suscriptores_15_nov
      assert "user_mes_nov" in suscriptores_15_nov
      refute "user_otro_destino" in suscriptores_15_nov
      refute "user_mes_dic" in suscriptores_15_nov

      # Vuelo el 20 de noviembre: solo coincide el del mes de noviembre
      suscriptores_20_nov = Suscripciones.buscar_suscriptores("EZE", "JFK", "2026-11-20T18:00")
      refute "user_fecha_15" in suscriptores_20_nov
      assert "user_mes_nov" in suscriptores_20_nov

      # Vuelo en diciembre: solo coincide el del mes de diciembre
      suscriptores_dic = Suscripciones.buscar_suscriptores("EZE", "JFK", "2026-12-05T08:00")
      refute "user_fecha_15" in suscriptores_dic
      refute "user_mes_nov" in suscriptores_dic
      assert "user_mes_dic" in suscriptores_dic
    end

    test "listar_por_usuario retorna alertas con fecha_inicio y fecha_fin" do
      usuario = "user_alertas_list_#{System.unique_integer([:positive])}"
      Suscripciones.guardar(usuario, "EZE", "JFK", "2026-11-15", "2026-11-15")
      Suscripciones.guardar(usuario, "EZE", "MAD", "2026-12-01", "2026-12-31")

      alertas = Suscripciones.listar_por_usuario(usuario)

      assert %{origen: "EZE", destino: "JFK", fecha_inicio: "2026-11-15", fecha_fin: "2026-11-15"} in alertas

      assert %{origen: "EZE", destino: "MAD", fecha_inicio: "2026-12-01", fecha_fin: "2026-12-31"} in alertas
    end

    test "limpiar_vencidas elimina solo las alertas cuyo rango de fechas ya terminó" do
      usuario = "user_gc_alertas_#{System.unique_integer([:positive])}"
      hoy = ~D[2030-06-15]

      # Terminó hace más de un día: vencida
      Suscripciones.guardar(usuario, "GCA", "GCB", "2030-06-01", "2030-06-13")
      # Terminó ayer: todavía dentro del margen de un día
      Suscripciones.guardar(usuario, "GCA", "GCB", "2030-06-01", "2030-06-14")
      # Termina hoy y en el futuro: vigentes
      Suscripciones.guardar(usuario, "GCA", "GCB", "2030-06-15", "2030-06-15")
      Suscripciones.guardar(usuario, "GCA", "GCB", "2030-07-01", "2030-07-31")

      # Con una fecha anterior a todas no se elimina nada de este usuario
      Suscripciones.limpiar_vencidas(~D[2030-01-01])
      assert length(Suscripciones.listar_por_usuario(usuario)) == 4

      assert Suscripciones.limpiar_vencidas(hoy) >= 1

      fines = Suscripciones.listar_por_usuario(usuario) |> Enum.map(& &1.fecha_fin) |> Enum.sort()
      assert fines == ["2030-06-14", "2030-06-15", "2030-07-31"]

      # La alerta vencida ya no recibe avisos; las vigentes sí
      assert usuario in Suscripciones.buscar_suscriptores("GCA", "GCB", "2030-06-15T10:00")
      assert Suscripciones.buscar_suscriptores("GCA", "GCB", "2030-06-10T10:00") == [usuario]

      Suscripciones.limpiar_vencidas(~D[2030-06-16])
      assert Suscripciones.buscar_suscriptores("GCA", "GCB", "2030-06-10T10:00") == []
    end

    test "la creación de alertas es idempotente (no duplica suscripciones idénticas en el G-Set)" do
      usuario = "user_idem_#{System.unique_integer([:positive])}"
      Suscripciones.guardar(usuario, "EZE", "JFK", "2026-11-15", "2026-11-15")
      Suscripciones.guardar(usuario, "EZE", "JFK", "2026-11-15", "2026-11-15")

      alertas = Suscripciones.listar_por_usuario(usuario)
      assert length(alertas) == 1

      suscriptores = Suscripciones.buscar_suscriptores("EZE", "JFK", "2026-11-15T12:00")
      assert Enum.count(suscriptores, &(&1 == usuario)) == 1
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

    test "las notificaciones vencidas no se entregan y la limpieza las elimina junto con sus marcas de leída" do
      usuario = "user_gc_#{System.unique_integer([:positive])}"
      ahora = System.system_time(:millisecond)

      vigente = %{id: "gc-vigente-#{usuario}", usuario_id: usuario, expira_en: ahora + 60_000}
      vencida = %{id: "gc-vencida-#{usuario}", usuario_id: usuario, expira_en: ahora - 1}

      vencida_leida = %{
        id: "gc-vencida-leida-#{usuario}",
        usuario_id: usuario,
        expira_en: ahora - 1
      }

      for notif <- [vigente, vencida, vencida_leida], do: Notificaciones.registrar_recibida(notif)
      Notificaciones.marcar_leida(vencida_leida.id, usuario)

      # Aún sin limpiar, las vencidas ya no figuran como pendientes
      assert Notificaciones.obtener_pendientes(usuario) == [vigente]

      filas = fn tabla, id -> length(:ets.lookup(tabla, id)) end
      assert filas.(:notificaciones_recibidas, vencida.id) == 1
      assert filas.(:notificaciones_leidas, vencida_leida.id) == 1

      eliminadas = Notificaciones.limpiar_vencidas()
      assert eliminadas.recibidas >= 2
      assert eliminadas.leidas >= 1

      assert filas.(:notificaciones_recibidas, vencida.id) == 0
      assert filas.(:notificaciones_recibidas, vencida_leida.id) == 0
      assert filas.(:notificaciones_leidas, vencida_leida.id) == 0
      assert filas.(:notificaciones_recibidas, vigente.id) == 1
      assert Notificaciones.obtener_pendientes(usuario) == [vigente]
    end

    test "una notificación leída no reaparece si se vuelve a registrar antes de vencer (2P-Set)" do
      usuario = "user_gc_2p_#{System.unique_integer([:positive])}"

      notif = %{
        id: "gc-2p-#{usuario}",
        usuario_id: usuario,
        expira_en: System.system_time(:millisecond) + 60_000
      }

      Notificaciones.registrar_recibida(notif)
      Notificaciones.marcar_leida(notif.id, usuario)

      # La limpieza no toca entradas vigentes: la marca de leída sigue protegiendo
      Notificaciones.limpiar_vencidas()
      Notificaciones.registrar_recibida(notif)
      assert Notificaciones.obtener_pendientes(usuario) == []
    end

    test "sin expira_en, una notificación vence pasado el tiempo de retención" do
      usuario = "user_gc_ret_#{System.unique_integer([:positive])}"
      Notificaciones.registrar_recibida(%{id: "gc-ret-#{usuario}", usuario_id: usuario})

      ahora = System.system_time(:millisecond)
      retencion = Notificaciones.retencion_ms()

      assert length(Notificaciones.obtener_pendientes(usuario, ahora + retencion - 1_000)) == 1
      assert Notificaciones.obtener_pendientes(usuario, ahora + retencion + 1_000) == []
    end

    test "devuelve las pendientes en el orden en que fueron registradas" do
      usuario = "user_orden_#{System.unique_integer([:positive])}"

      # IDs en orden alfabético inverso al de registro
      for id <- ["notif_pub_z", "notif_cierre_m", "notif_a"] do
        Notificaciones.registrar_recibida(%{id: "#{id}_#{usuario}", usuario_id: usuario})
      end

      ids = Notificaciones.obtener_pendientes(usuario) |> Enum.map(& &1.id)

      assert ids == ["notif_pub_z_#{usuario}", "notif_cierre_m_#{usuario}", "notif_a_#{usuario}"]
    end
  end
end
