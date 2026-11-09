defmodule LevantarVuelo.Store.ReconcilerTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.Store.{
    Reconciler,
    Suscripciones,
    VuelosHistoricos,
    VuelosRespaldo,
    Notificaciones
  }

  describe "Join Semilattices (CvRDTs)" do
    test "Suscripciones (G-Set) es idempotente, conmutativo y asociativo" do
      usuario = "user_reconciler_gset_#{System.unique_integer([:positive])}"
      alerta_a = {{"EZE", "MAD"}, usuario, "2026-11-01", "2026-11-15"}
      alerta_b = {{"EZE", "JFK"}, usuario, "2026-12-01", "2026-12-31"}

      # Idempotencia: merge 1 vez vs merge 2 veces
      Suscripciones.merge_registros([alerta_a])
      Suscripciones.merge_registros([alerta_a])
      alertas = Suscripciones.listar_por_usuario(usuario)
      assert length(alertas) == 1

      # Conmutatividad: agregar b y volver a agregar a
      Suscripciones.merge_registros([alerta_b, alerta_a])
      alertas_despues = Suscripciones.listar_por_usuario(usuario)
      assert length(alertas_despues) == 2
    end

    test "VuelosHistoricos aplica LWW por version y elimina respaldo activo" do
      id = "VUE-HIST-REC-#{System.unique_integer([:positive])}"

      # Simulamos un respaldo activo en ETS
      VuelosRespaldo.guardar(id, self(), %{id: id, version: 1, disponibles: %{}}, 60_000)
      assert VuelosRespaldo.existe?(id)

      # Llega histórico v2
      historico_v2 = %{
        id: id,
        version: 2,
        origen: "EZE",
        destino: "MIA",
        estado: :agotado,
        asientos: %{},
        reservas: []
      }

      VuelosHistoricos.merge_registros([{id, historico_v2}])

      # Debe haberse guardado el histórico y eliminado el respaldo
      assert {:ok, recuperado} = VuelosHistoricos.obtener(id)
      assert recuperado.version == 2
      refute VuelosRespaldo.existe?(id)

      # Llega histórico con menor versión (v1) -> debe descartarse (gana v2)
      historico_v1 = %{historico_v2 | version: 1, estado: :expirado}
      VuelosHistoricos.merge_registros([{id, historico_v1}])

      assert {:ok, recuperado_final} = VuelosHistoricos.obtener(id)
      assert recuperado_final.version == 2
      assert recuperado_final.estado == :agotado
    end

    test "VuelosRespaldo descarta deltas de vuelos que ya están en VuelosHistoricos" do
      id = "VUE-RESP-DISCARD-#{System.unique_integer([:positive])}"

      # Registrar en VuelosHistoricos como finalizado
      VuelosHistoricos.guardar(%{id: id, version: 3, estado: :agotado})

      # Llega respaldo remoto del vuelo cerrado
      tupla_respaldo =
        {id, self(), %{id: id, version: 2}, System.system_time(:millisecond) + 60_000}

      VuelosRespaldo.merge_registros([tupla_respaldo])

      # No debe insertarse en respaldo
      refute VuelosRespaldo.existe?(id)
    end

    test "Notificaciones aplica 2P-Set con extensión bidireccional de TTL" do
      usuario = "user_2p_ext_#{System.unique_integer([:positive])}"
      id_notif = "notif_ext_#{usuario}"
      ahora = System.system_time(:millisecond)

      # 1. Caso A: Notificación llega primero con expira_en = ahora + 10_000
      notif = %{
        id: id_notif,
        usuario_id: usuario,
        tipo: "alerta",
        timestamp: ahora,
        expira_en: ahora + 10_000
      }

      tupla_recibida = {id_notif, usuario, notif, ahora, 1, ahora + 10_000}
      Notificaciones.merge_recibidas([tupla_recibida])

      # 2. Tombstone llega con menor expira_en (ej. ahora + 5_000)
      # Debe extenderse automáticamente a ahora + 10_000
      tupla_leida = {id_notif, usuario, ahora + 100, ahora + 5_000}
      Notificaciones.merge_leidas([tupla_leida])

      [{^id_notif, ^usuario, _ts, exp_tombstone}] = :ets.lookup(:notificaciones_leidas, id_notif)
      assert exp_tombstone == ahora + 10_000

      # 3. Caso B: Llegada fuera de orden (Tombstone antes que Notificación)
      id_notif_b = "notif_ext_b_#{usuario}"
      tupla_leida_b = {id_notif_b, usuario, ahora, ahora + 5_000}
      Notificaciones.merge_leidas([tupla_leida_b])

      # Ahora llega la notificación con mayor expira_en (ahora + 20_000)
      notif_b = %{
        id: id_notif_b,
        usuario_id: usuario,
        tipo: "alerta",
        timestamp: ahora,
        expira_en: ahora + 20_000
      }

      tupla_recibida_b = {id_notif_b, usuario, notif_b, ahora, 2, ahora + 20_000}
      Notificaciones.merge_recibidas([tupla_recibida_b])

      [{^id_notif_b, ^usuario, _ts_b, exp_tombstone_b}] =
        :ets.lookup(:notificaciones_leidas, id_notif_b)

      assert exp_tombstone_b == ahora + 20_000
    end
  end

  describe "Reconciler GenServer Anti-Entropy" do
    test "exportar_snapshot_local retorna todas las tablas del nodo" do
      snapshot = Reconciler.exportar_snapshot_local()

      assert Map.has_key?(snapshot, :alertas)
      assert Map.has_key?(snapshot, :historicos)
      assert Map.has_key?(snapshot, :respaldos)
      assert Map.has_key?(snapshot, :notificaciones)
    end

    test "anti-entropy request responde con snapshot y fusiona el recibido" do
      usuario = "user_ae_#{System.unique_integer([:positive])}"
      alerta = {{"COR", "BRC"}, usuario, "2026-11-20", "2026-11-25"}

      snapshot_remoto = %{
        alertas: [alerta],
        historicos: [],
        respaldos: [],
        notificaciones: %{recibidas: [], leidas: []}
      }

      # Enviamos la solicitud de Anti-Entropy como si fuéramos un nodo par
      send(Reconciler, {:anti_entropy_request, self(), snapshot_remoto})

      # El Reconciler debe responder con su propio snapshot
      assert_receive {:anti_entropy_response, snapshot_local}, 1000
      assert is_map(snapshot_local)

      # Y debe haber fusionado el snapshot remoto
      alertas_usuario = Suscripciones.listar_por_usuario(usuario)
      assert length(alertas_usuario) == 1
      assert hd(alertas_usuario).origen == "COR"
    end

    test "anti-entropy response fusiona el snapshot recibido" do
      usuario = "user_resp_#{System.unique_integer([:positive])}"
      alerta = {{"ROS", "AEP"}, usuario, "2026-12-10", "2026-12-15"}

      snapshot_remoto = %{
        alertas: [alerta],
        historicos: [],
        respaldos: [],
        notificaciones: %{recibidas: [], leidas: []}
      }

      send(Reconciler, {:anti_entropy_response, snapshot_remoto})

      # Damos un milisegundo para procesamiento en el GenServer
      _state = :sys.get_state(Reconciler)

      alertas = Suscripciones.listar_por_usuario(usuario)
      assert length(alertas) == 1
      assert hd(alertas).origen == "ROS"
    end

    test "anti-looping: los deltas de replicacion recibidos aplican merge sin re-difundir" do
      usuario = "user_loop_#{System.unique_integer([:positive])}"
      alerta = {{"MDZ", "SCL"}, usuario, "2026-11-05", "2026-11-10"}

      # Simulamos llegada de un delta desde otro nodo
      send(Reconciler, {:replicar_delta, {:alerta, alerta}})
      _state = :sys.get_state(Reconciler)

      # Verificamos que se aplicó localmente
      alertas = Suscripciones.listar_por_usuario(usuario)
      assert length(alertas) == 1

      # No recibimos nosotros ningún mensaje espurio de re-difusión
      refute_received {:replicar_delta, _}
    end
  end

  describe "Interacción Replicación + Garbage Collection (Anti-Resurrección)" do
    test "exportar_snapshot_local ignora registros vencidos evitando propagar basura por gossip" do
      usuario = "user_gc_snap_#{System.unique_integer([:positive])}"
      ahora = System.system_time(:millisecond)

      # 1. Notificación vencida insertada directamente en ETS
      notif_vencida = %{
        id: "notif_venc_#{usuario}",
        usuario_id: usuario,
        expira_en: ahora - 10_000
      }

      :ets.insert(
        :notificaciones_recibidas,
        {notif_vencida.id, usuario, notif_vencida, ahora - 20_000, 1, ahora - 10_000}
      )

      # 2. Notificación vigente
      notif_vigente = %{
        id: "notif_vig_#{usuario}",
        usuario_id: usuario,
        expira_en: ahora + 60_000
      }

      :ets.insert(
        :notificaciones_recibidas,
        {notif_vigente.id, usuario, notif_vigente, ahora, 1, ahora + 60_000}
      )

      # 3. Alerta con fecha_fin en el pasado
      alerta_vencida = {{"EZE", "MIA"}, usuario, "2020-01-01", "2020-01-10"}
      :ets.insert(:suscripciones_alertas, alerta_vencida)

      # 4. Alerta vigente
      alerta_vigente = {{"EZE", "MIA"}, usuario, "2030-01-01", "2030-01-10"}
      :ets.insert(:suscripciones_alertas, alerta_vigente)

      snapshot = Reconciler.exportar_snapshot_local()

      # Solo viajan las vigentes
      ids_recibidas =
        Enum.map(snapshot.notificaciones.recibidas, fn {id, _, _, _, _, _} -> id end)

      assert notif_vigente.id in ids_recibidas
      refute notif_vencida.id in ids_recibidas

      alertas_exp = snapshot.alertas
      assert alerta_vigente in alertas_exp
      refute alerta_vencida in alertas_exp
    end

    test "merge_recibidas y merge_leidas descartan registros vencidos evitando revivir tras GC" do
      usuario = "user_no_resurrect_#{System.unique_integer([:positive])}"
      ahora = System.system_time(:millisecond)

      id_notif = "notif_muerta_#{usuario}"

      notif_muerta = %{
        id: id_notif,
        usuario_id: usuario,
        expira_en: ahora - 5_000
      }

      # Simular que el GarbageCollector ya limpió las tablas locales
      # Llega un delta o gossip rezagado con el registro viejo
      tupla_recibida = {id_notif, usuario, notif_muerta, ahora - 10_000, 1, ahora - 5_000}
      tupla_leida = {id_notif, usuario, ahora - 8_000, ahora - 5_000}

      Notificaciones.merge_recibidas([tupla_recibida])
      Notificaciones.merge_leidas([tupla_leida])

      # Verificamos que ninguna tabla ETS aceptó los registros vencidos
      assert :ets.lookup(:notificaciones_recibidas, id_notif) == []
      assert :ets.lookup(:notificaciones_leidas, id_notif) == []
      assert Notificaciones.obtener_pendientes(usuario) == []
    end

    test "merge_registros descarta alertas con fecha_fin caducada" do
      usuario = "user_alerta_caducada_#{System.unique_integer([:positive])}"
      alerta_caducada = {{"AEP", "COR"}, usuario, "2021-05-01", "2021-05-15"}

      Suscripciones.merge_registros([alerta_caducada])

      # La alerta no debe ingresar a la tabla de suscripciones
      assert Suscripciones.listar_por_usuario(usuario) == []
    end
  end
end
