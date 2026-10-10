defmodule LevantarVuelo.VueloTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.Vuelo
  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.VuelosSupervisor

  defp iniciar_vuelo(attrs) do
    start_supervised!({Vuelo, attrs})
  end

  describe "Actor GenServer individual" do
    test "arranca con los asientos publicados y disponible en :pg" do
      id = "TEST-ARRANCA-1"

      pid =
        iniciar_vuelo(%{
          id: id,
          origen: "EZE",
          destino: "MAD",
          tipo_avion: "Boeing 737",
          fecha_hora: "2026-11-15T14:30",
          tiempo_oferta_ms: 120_000,
          asientos: %{ventana: 1, pasillo: 2, entre_asientos: 0}
        })

      estado = Vuelo.estado(pid)
      assert estado.origen == "EZE"
      assert estado.destino == "MAD"
      assert estado.tipo_avion == "Boeing 737"
      assert estado.fecha_hora == "2026-11-15T14:30"
      assert estado.disponibles == %{ventana: 1, pasillo: 2, entre_asientos: 0}
      assert estado.estado == :activo

      assert {:ok, ^pid} = Vuelo.donde_esta(id)
    end

    test "compra atómica decrementa cupo del tipo de asiento solicitado" do
      pid =
        iniciar_vuelo(%{
          id: "V-COMPRA-1",
          origen: "EZE",
          destino: "MIA",
          tipo_avion: "Boeing 737",
          fecha_hora: "2026-11-15T14:30",
          tiempo_oferta_ms: 120_000,
          asientos: %{ventana: 2, pasillo: 1, entre_asientos: 0}
        })

      assert {:ok, compra} = Vuelo.reservar(pid, "ana", :ventana, "idem-1")
      assert compra.usuario_id == "ana"
      assert compra.tipo_asiento == :ventana

      estado = Vuelo.estado(pid)
      assert estado.disponibles.ventana == 1
      assert estado.disponibles.pasillo == 1
    end

    test "rechaza compra cuando no hay cupo del tipo elegido" do
      pid =
        iniciar_vuelo(%{
          id: "V-COMPRA-2",
          origen: "EZE",
          destino: "MIA",
          tipo_avion: "Boeing 737",
          fecha_hora: "2026-11-15T14:30",
          tiempo_oferta_ms: 120_000,
          asientos: %{ventana: 0, pasillo: 1, entre_asientos: 0}
        })

      assert {:error, :sin_cupo_del_tipo} = Vuelo.reservar(pid, "ana", :ventana, "idem-2")
      assert Vuelo.estado(pid).disponibles.pasillo == 1
    end

    test "concurrencia masiva: carrera por el último asiento de ventana (cero sobreventas)" do
      attrs = %{
        id: "CARRERA-VUELO-1",
        origen: "EZE",
        destino: "MAD",
        tipo_avion: "Boeing 737",
        fecha_hora: "2026-11-15T14:30",
        tiempo_oferta_ms: 120_000,
        asientos: %{ventana: 1, pasillo: 0, entre_asientos: 0}
      }

      pid = iniciar_vuelo(attrs)

      usuarios = Enum.map(1..10, &"usuario_#{&1}")

      resultados =
        usuarios
        |> Task.async_stream(
          fn usr ->
            metadata = %{compra_id: "idem_key_#{usr}", timestamp: 1000}
            Vuelo.reservar(pid, usr, :ventana, "idem_key_#{usr}", metadata)
          end,
          max_concurrency: 10,
          timeout: 5000
        )
        |> Enum.map(fn {:ok, res} -> res end)

      exitosos = Enum.filter(resultados, fn
          {:ok, _} -> true
          _ -> false
        end)

      errores = Enum.filter(resultados, fn
          {:error, _} -> true
          _ -> false
        end)

      assert length(exitosos) == 1
      assert length(errores) == 9

      assert {:ok, historico} = VuelosHistoricos.obtener("CARRERA-VUELO-1")
      assert historico.estado == :agotado
      assert historico.disponibles.ventana == 0
    end

    test "expiración por temporizador monotónico y vuelco a :vuelos_historicos" do
      :pg.join(:pg, :cluster_eventos, self())

      attrs = %{
        id: "VUELO-EXPIRA-1",
        origen: "EZE",
        destino: "BCN",
        tipo_avion: "Airbus 320",
        fecha_hora: "2026-11-20T10:00",
        asientos: %{ventana: 5, pasillo: 0, entre_asientos: 0},
        tiempo_oferta_ms: 60
      }

      {:ok, pid} = VuelosSupervisor.iniciar_vuelo(attrs)
      monitor_ref = Process.monitor(pid)

      assert_receive {:evento_cluster, {:vuelo_expirado, core_expirado}}, 1000
      assert core_expirado.id == "VUELO-EXPIRA-1"
      assert core_expirado.estado == :expirado

      assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :normal}, 1000

      Process.sleep(20)
      assert Vuelo.donde_esta("VUELO-EXPIRA-1") == :error
      assert {:ok, historico} = VuelosHistoricos.obtener("VUELO-EXPIRA-1")
      assert historico.estado == :expirado
    end

    test "retorna {:error, :no_activo} si el proceso finalizó ordenadamente" do
      attrs = %{
        id: "VUELO-STOP-TEST",
        origen: "EZE",
        destino: "MDZ",
        tipo_avion: "Boeing 737",
        fecha_hora: "2026-11-15T14:30",
        tiempo_oferta_ms: 120_000,
        asientos: %{ventana: 1, pasillo: 0, entre_asientos: 0}
      }

      pid = iniciar_vuelo(attrs)

      assert {:ok, _} = Vuelo.reservar(pid, "usr1", :ventana, "k1")

      Process.sleep(20)
      assert {:error, :no_activo} = Vuelo.reservar(pid, "usr2", :ventana, "k2")
    end
  end

  describe "API de Alto Nivel (Casos de Uso del Dominio)" do
    test "publicar/1 valida campos obligatorios y emite broadcast" do
      assert {:error, :parametros_invalidos} =
               Vuelo.publicar(%{
                 "origen" => "EZE",
                 "destino" => "MIA"
               })

      assert {:ok, estado} =
               Vuelo.publicar(%{
                 "origen" => "EZE",
                 "destino" => "MIA",
                 "tipo_avion" => "Boeing 737",
                 "fecha_hora" => "2026-11-15T14:30",
                 "tiempo_oferta_ms" => 120_000,
                 "asientos" => %{"ventana" => 2, "entre_asientos" => 1}
               })

      assert String.starts_with?(estado.id, "VUE-")
      assert estado.origen == "EZE"
      assert estado.destino == "MIA"
      assert estado.tipo_avion == "Boeing 737"
      assert estado.fecha_hora == "2026-11-15T14:30"
      assert estado.disponibles.ventana == 2
      assert estado.disponibles.entre_asientos == 1
    end

    test "rechaza publicar si el vuelo con el mismo ID ya existe (activo o historico)" do
      vuelo_id = "VUE-DUP-#{System.unique_integer([:positive])}"
      params = %{
        "id" => vuelo_id,
        "origen" => "EZE",
        "destino" => "MIA",
        "tipo_avion" => "Boeing 737",
        "fecha_hora" => "2026-11-15T14:30",
        "tiempo_oferta_ms" => 120_000,
        "asientos" => %{"ventana" => 2}
      }

      assert {:ok, _} = Vuelo.publicar(params)
      assert {:error, :vuelo_ya_existe} = Vuelo.publicar(params)

      hist_id = "VUE-DUP-HIST-#{System.unique_integer([:positive])}"
      VuelosHistoricos.guardar(%{id: hist_id, origen: "EZE", destino: "MDZ", estado: :expirado})
      assert {:error, :vuelo_ya_existe} = Vuelo.publicar(Map.put(params, "id", hist_id))
    end

    test "comprar/4 resuelve Two-Step Fallback e idempotencia" do
      vuelo_id = "VUE-CTX-#{System.unique_integer([:positive])}"
      {:ok, _} = Vuelo.publicar(%{
          "id" => vuelo_id,
          "origen" => "EZE",
          "destino" => "MAD",
          "tipo_avion" => "Airbus 320",
          "fecha_hora" => "2026-11-15T14:30",
          "tiempo_oferta_ms" => 120_000,
          "asientos" => %{"ventana" => 1, "pasillo" => 1, "entre_asientos" => 0}
        })

      assert {:ok, compra} = Vuelo.comprar(vuelo_id, "usr_1", "ventana", "k-1")
      assert compra.id == "k-1"
      assert compra.tipo_asiento == :ventana
      assert compra.usuario_id == "usr_1"

      # Reintento idempotente
      assert {:ok, ^compra} = Vuelo.comprar(vuelo_id, "usr_1", "ventana", "k-1")

      # Sin cupo de ventana
      assert {:error, :sin_cupo_del_tipo} = Vuelo.comprar(vuelo_id, "usr_2", "ventana", "k-2")

      # Comprar último pasillo agota el vuelo
      assert {:ok, _} = Vuelo.comprar(vuelo_id, "usr_3", "pasillo", "k-3")

      # Compra posterior resuelve el Two-Step Fallback hacia ETS (vuelo_finalizado)
      assert {:error, :vuelo_finalizado, :agotado} = Vuelo.comprar(vuelo_id, "usr_4", "pasillo", "k-4")
    end

    test "obtener/1 con Two-Step Fallback" do
      vuelo_id = "VUE-ACT-#{System.unique_integer([:positive])}"
      {:ok, _} = Vuelo.publicar(%{
          "id" => vuelo_id,
          "origen" => "EZE",
          "destino" => "SCL",
          "tipo_avion" => "Embraer 190",
          "fecha_hora" => "2026-11-15T14:30",
          "tiempo_oferta_ms" => 120_000,
          "asientos" => %{"ventana" => 5}
        })

      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.id == vuelo_id

      hist_id = "VUE-HIST-#{System.unique_integer([:positive])}"

      VuelosHistoricos.guardar(%{
        id: hist_id,
        origen: "EZE",
        destino: "MDZ",
        tipo_avion: "Embraer 190",
        fecha_hora: "2026-11-15T14:30",
        tiempo_oferta_ms: 120_000,
        estado: :expirado
      })

      assert {:ok, :historico_ets, historico} = Vuelo.obtener(hist_id)
      assert historico.id == hist_id
      assert historico.estado == :expirado
    end

    test "listar/0 devuelve mapa unificado" do
      catalogo = Vuelo.listar()
      assert is_list(catalogo.vuelos_activos)
      assert is_list(catalogo.vuelos_historicos)
      assert is_integer(catalogo.total_activos)
      assert is_integer(catalogo.total_historicos)
    end

    test "crear_alerta/5 y listar_alertas/1" do
      usuario = "user_alert_vuelo_#{System.unique_integer([:positive])}"
      assert {:ok, res} = Vuelo.crear_alerta(usuario, "EZE", "JFK", "2026-11-01", "2026-11-30")
      assert res.usuario_id == usuario
      assert res.ruta == %{origen: "EZE", destino: "JFK"}
      assert res.fecha_inicio == "2026-11-01"
      assert res.fecha_fin == "2026-11-30"

      assert {:ok, alertas} = Vuelo.listar_alertas(usuario)

      assert %{origen: "EZE", destino: "JFK", fecha_inicio: "2026-11-01", fecha_fin: "2026-11-30"} in alertas
    end
  end
end
