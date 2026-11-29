defmodule LevantarVuelo.VueloTest do
  use ExUnit.Case, async: false

  alias LevantarVuelo.Vuelo
  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.VuelosSupervisor

  defp iniciar_vuelo(attrs) do
    start_supervised!({Vuelo, attrs})
  end

  @aerolinea "TST"
  @fecha_hora "2026-11-15T14:30"

  # Datos de publicación de un vuelo con número `numero`. El id lo asigna el sistema: los tests
  # lo toman de la respuesta de `publicar/1` o lo calculan con `id_de/2`.
  defp params_vuelo(numero, asientos) do
    %{
      "aerolinea" => @aerolinea,
      "numero_vuelo" => numero,
      "origen" => "EZE",
      "destino" => "MAD",
      "tipo_avion" => "Boeing 737",
      "fecha_hora" => @fecha_hora,
      "tiempo_oferta_ms" => 120_000,
      "asientos" => asientos
    }
  end

  defp id_de(numero, fecha_hora \\ @fecha_hora), do: Vuelo.id_para(@aerolinea, numero, fecha_hora)

  # Registra en :pg un proceso que se hace pasar por el actor del vuelo y falla
  # apenas recibe una llamada, como un actor que se cae en medio de una compra.
  defp registrar_actor_que_falla(vuelo_id) do
    test_pid = self()

    pid =
      spawn(fn ->
        :pg.join(:pg, {:vuelo, vuelo_id}, self())
        send(test_pid, :actor_registrado)

        receive do
          {:"$gen_call", _from, _mensaje} -> exit(:falla_simulada)
        end
      end)

    receive do
      :actor_registrado -> pid
    after
      1000 -> flunk("el actor simulado no se registró")
    end
  end

  # Espera a que el supervisor levante un nuevo actor para el vuelo
  defp esperar_reinicio(vuelo_id, pid_anterior, intentos \\ 50) do
    case Vuelo.donde_esta(vuelo_id) do
      {:ok, pid} when pid != pid_anterior ->
        pid

      _ when intentos > 0 ->
        Process.sleep(10)
        esperar_reinicio(vuelo_id, pid_anterior, intentos - 1)
    end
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
      assert compra.asientos == %{ventana: 1}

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

      # El rechazo trae el cupo vigente para elegir otra selección
      assert {:error, :sin_cupo_del_tipo, %{ventana: 0, pasillo: 1, entre_asientos: 0}} =
               Vuelo.reservar(pid, "ana", :ventana, "idem-2")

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

      exitosos =
        Enum.filter(resultados, fn
          {:ok, _} -> true
          _ -> false
        end)

      errores =
        Enum.filter(resultados, fn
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

      assert_receive {:evento_cluster,
                      {:vuelo_expirado, %{id: "VUELO-EXPIRA-1"} = core_expirado}},
                     1000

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
                 "aerolinea" => "AR",
                 "numero_vuelo" => "AR-VALIDA-#{System.unique_integer([:positive])}",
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

    test "el id es interno: sale de aerolínea, número y fecha, e ignora el que mande el cliente" do
      numero = "AR-ID-#{System.unique_integer([:positive])}"
      params = params_vuelo(numero, %{"ventana" => 2}) |> Map.put("id", "ID-DEL-CLIENTE")

      assert {:ok, vuelo} = Vuelo.publicar(params)
      assert vuelo.id == id_de(numero)
      assert vuelo.aerolinea == @aerolinea
      assert vuelo.numero_vuelo == numero
      assert Vuelo.donde_esta("ID-DEL-CLIENTE") == :error

      # Aerolínea y número no distinguen mayúsculas ni espacios en los extremos
      assert Vuelo.id_para(" tst ", String.downcase(numero), @fecha_hora) == vuelo.id

      # El mismo número otro día, o el mismo día a otra hora, es otro vuelo
      assert id_de(numero, "2026-11-16T14:30") != vuelo.id
      assert id_de(numero, "2026-11-15T20:00") != vuelo.id
    end

    test "rechaza publicar si falta la aerolínea o el número de vuelo" do
      params = params_vuelo("AR-FALTA", %{"ventana" => 1})

      for campo <- ["aerolinea", "numero_vuelo"], valor <- [nil, "", 123] do
        assert {:error, :parametros_invalidos} = Vuelo.publicar(Map.put(params, campo, valor))
      end
    end

    test "rechaza publicar el mismo vuelo con otros datos (activo o histórico)" do
      numero = "AR-DUP-#{System.unique_integer([:positive])}"
      params = params_vuelo(numero, %{"ventana" => 2})

      assert {:ok, _} = Vuelo.publicar(params)
      assert {:error, :vuelo_ya_existe} = Vuelo.publicar(Map.put(params, "destino", "MIA"))

      hist_numero = "AR-DUP-HIST-#{System.unique_integer([:positive])}"

      VuelosHistoricos.guardar(%{
        id: id_de(hist_numero),
        origen: "EZE",
        destino: "MDZ",
        estado: :expirado
      })

      assert {:error, :vuelo_ya_existe} =
               Vuelo.publicar(params_vuelo(hist_numero, %{"ventana" => 2}))
    end

    test "comprar/4 resuelve Two-Step Fallback e idempotencia" do
      vuelo_id = "VUE-CTX-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(%{
          "aerolinea" => "AR",
          "numero_vuelo" => vuelo_id,
          "origen" => "EZE",
          "destino" => "MAD",
          "tipo_avion" => "Airbus 320",
          "fecha_hora" => "2026-11-15T14:30",
          "tiempo_oferta_ms" => 120_000,
          "asientos" => %{"ventana" => 1, "pasillo" => 1, "entre_asientos" => 0}
        })

      assert {:ok, compra} = Vuelo.comprar(vuelo_id, "usr_1", "ventana", "k-1")
      assert compra.id == "k-1"
      assert compra.asientos == %{ventana: 1}
      assert compra.usuario_id == "usr_1"

      # Reintento idempotente
      assert {:ok, ^compra} = Vuelo.comprar(vuelo_id, "usr_1", "ventana", "k-1")

      # Sin cupo de ventana
      assert {:error, :sin_cupo_del_tipo, %{ventana: 0, pasillo: 1}} =
               Vuelo.comprar(vuelo_id, "usr_2", "ventana", "k-2")

      # Comprar último pasillo agota el vuelo
      assert {:ok, _} = Vuelo.comprar(vuelo_id, "usr_3", "pasillo", "k-3")

      # Compra posterior resuelve el Two-Step Fallback hacia ETS (vuelo_finalizado)
      assert {:error, :vuelo_finalizado, :agotado} =
               Vuelo.comprar(vuelo_id, "usr_4", "pasillo", "k-4")
    end

    test "comprar/4 con varios asientos es atómico e idempotente" do
      vuelo_id = "VUE-MULTI-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 2, "pasillo" => 2}))

      # Pide más ventanas de las que hay: no se lleva tampoco el pasillo
      assert {:error, :sin_cupo_del_tipo, %{ventana: 2, pasillo: 2, entre_asientos: 0}} =
               Vuelo.comprar(vuelo_id, "ana", %{"ventana" => 3, "pasillo" => 1}, "k-sin-cupo")

      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.disponibles == %{ventana: 2, pasillo: 2, entre_asientos: 0}

      assert {:ok, compra} =
               Vuelo.comprar(vuelo_id, "ana", %{"ventana" => 2, "pasillo" => 1}, "k-multi")

      assert compra.asientos == %{ventana: 2, pasillo: 1}

      assert {:ok, ^compra} =
               Vuelo.comprar(vuelo_id, "ana", %{"ventana" => 2, "pasillo" => 1}, "k-multi")

      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.disponibles == %{ventana: 0, pasillo: 1, entre_asientos: 0}

      assert {:error, :asientos_invalidos} =
               Vuelo.comprar(vuelo_id, "ana", %{"pasillo" => 0}, "k-cero")

      assert {:error, :tipo_asiento_invalido} =
               Vuelo.comprar(vuelo_id, "ana", %{"business" => 1}, "k-business")
    end

    test "concurrencia: compras de varios asientos nunca venden de más ni parcialmente" do
      vuelo_id = "VUE-MULTI-RACE-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 5, "pasillo" => 5}))

      # 10 usuarios piden 2 ventanas + 2 pasillos: solo entran 2 pedidos completos
      resultados =
        1..10
        |> Task.async_stream(
          fn n ->
            Vuelo.comprar(vuelo_id, "usuario_#{n}", %{"ventana" => 2, "pasillo" => 2}, "k-#{n}")
          end,
          max_concurrency: 10
        )
        |> Enum.map(fn {:ok, res} -> res end)

      assert Enum.count(resultados, &match?({:ok, _}, &1)) == 2
      assert Enum.count(resultados, &match?({:error, :sin_cupo_del_tipo, _}, &1)) == 8

      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.disponibles == %{ventana: 1, pasillo: 1, entre_asientos: 0}
    end

    test "escenario del enunciado: A y B quieren la única ventana, C no tiene preferencia" do
      :pg.join(:pg, :cluster_eventos, self())
      vuelo_id = "VUE-ABC-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 1, "pasillo" => 1}))

      # B compra la ventana
      assert {:ok, compra_b} = Vuelo.comprar(vuelo_id, "B", "ventana", "k-B")
      assert compra_b.asientos == %{ventana: 1}

      # A llega tarde por la ventana: se le rechaza y puede elegir otro asiento
      assert {:error, :sin_cupo_del_tipo, %{ventana: 0, pasillo: 1}} =
               Vuelo.comprar(vuelo_id, "A", "ventana", "k-A-1")

      # C no tiene preferencia: se lleva el asiento que queda y el vuelo cierra
      assert {:ok, compra_c} = Vuelo.comprar(vuelo_id, "C", nil, "k-C")
      assert compra_c.asientos == %{pasillo: 1}
      assert_receive {:evento_cluster, {:vuelo_agotado, %{id: ^vuelo_id}}}, 1000

      # A ya no puede comprar: el vuelo quedó cerrado
      assert {:error, :vuelo_finalizado, :agotado} =
               Vuelo.comprar(vuelo_id, "A", "pasillo", "k-A-2")
    end

    test "publicar/1 exige un tipo concreto para cada asiento del vuelo" do
      vuelo_id = "VUE-PUB-CUALQ-#{System.unique_integer([:positive])}"

      assert {:error, :parametros_invalidos} =
               Vuelo.publicar(params_vuelo(vuelo_id, %{"cualquiera" => 3}))
    end

    test "comprar/4 rechaza identificadores que no son texto sin afectar al vuelo" do
      vuelo_id = "VUE-VALID-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 2}))
      {:ok, pid} = Vuelo.donde_esta(vuelo_id)
      {:ok, _} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")

      assert {:error, :parametros_invalidos} =
               Vuelo.comprar(vuelo_id, %{"a" => 1}, "ventana", "k")

      assert {:error, :parametros_invalidos} = Vuelo.comprar(vuelo_id, "", "ventana", "k")
      assert {:error, :parametros_invalidos} = Vuelo.comprar(%{"x" => 1}, "ana", "ventana", "k")
      assert {:error, :idempotency_key_requerida} = Vuelo.comprar(vuelo_id, "ana", "ventana", 123)
      assert {:error, :idempotency_key_requerida} = Vuelo.comprar(vuelo_id, "ana", "ventana", nil)
      assert {:error, :idempotency_key_requerida} = Vuelo.comprar(vuelo_id, "ana", "ventana", "")

      assert {:error, :tipo_asiento_invalido} =
               Vuelo.comprar(vuelo_id, "ana", "business", "k-business")

      # El actor sigue siendo el mismo y conserva la venta
      assert {:ok, ^pid} = Vuelo.donde_esta(vuelo_id)
      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.disponibles.ventana == 1
      assert map_size(estado.compras) == 1
    end

    test "comprar/4 responde :no_disponible si el actor del vuelo se cae durante la compra" do
      vuelo_id = "VUE-CAIDO-#{System.unique_integer([:positive])}"
      pid = registrar_actor_que_falla(vuelo_id)
      assert {:ok, ^pid} = Vuelo.donde_esta(vuelo_id)

      # No se propaga la caída a quien compra, ni se confunde con un vuelo cerrado o inexistente
      assert {:error, :no_disponible} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")
    end

    test "obtener/1 responde :no_disponible, y no vuelo inexistente, si la réplica no responde" do
      vuelo_id = "VUE-OBT-CAIDO-#{System.unique_integer([:positive])}"
      registrar_actor_que_falla(vuelo_id)

      # El vuelo tiene réplicas en :pg: existe aunque ahora no se lo pueda leer
      assert {:error, :no_disponible} = Vuelo.obtener(vuelo_id)

      # Sin réplicas ni histórico sí es un vuelo inexistente
      assert {:error, :vuelo_no_encontrado} = Vuelo.obtener("#{vuelo_id}-otro")
    end

    test "comprar/4 responde :no_disponible, y no vuelo inexistente, si el vuelo no tiene líder" do
      vuelo_id = "VUE-SIN-LIDER-#{System.unique_integer([:positive])}"

      # Réplicas de un vuelo abierto que quedaron todas en recovering (nadie les mandó
      # :arranque_inicial): no votan, así que no hay líder
      peers = Enum.map(1..3, &{node(), &1})

      pids =
        for peer <- peers do
          attrs =
            params_vuelo(vuelo_id, %{"ventana" => 2})
            |> Map.merge(%{id: vuelo_id, replica: peer, peers: peers})

          {:ok, pid} = VuelosSupervisor.iniciar_replica(attrs)
          pid
        end

      on_exit(fn -> Enum.each(pids, &Process.exit(&1, :shutdown)) end)

      assert {:ok, _pid} = Vuelo.donde_esta(vuelo_id)
      assert {:error, :no_disponible} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")

      # Sin réplicas ni histórico sí es un vuelo inexistente
      assert {:error, :vuelo_no_encontrado} =
               Vuelo.comprar("#{vuelo_id}-otro", "ana", "ventana", "k1")
    end

    test "si el actor falla, se reinicia conservando ventas, cupo y vencimiento" do
      :pg.join(:pg, :cluster_eventos, self())
      vuelo_id = "VUE-CRASH-#{System.unique_integer([:positive])}"

      inicio = System.monotonic_time(:millisecond)

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(
          params_vuelo(vuelo_id, %{"ventana" => 3})
          |> Map.put("tiempo_oferta_ms", 600)
        )

      {:ok, compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")
      {:ok, pid} = Vuelo.donde_esta(vuelo_id)

      # Falla a mitad de la oferta
      Process.sleep(300)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1000

      nuevo_pid = esperar_reinicio(vuelo_id, pid)
      estado = Vuelo.estado(nuevo_pid)
      assert estado.disponibles.ventana == 2
      assert estado.compras == %{"k1" => compra}

      # El reintento sigue siendo idempotente
      assert {:ok, ^compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")

      # Vence a los 600 ms de publicado, no 600 ms después del reinicio (serían ~900 ms)
      assert_receive {:evento_cluster, {:vuelo_expirado, %{id: ^vuelo_id}}}, 2000
      transcurrido = System.monotonic_time(:millisecond) - inicio
      assert transcurrido >= 590 and transcurrido < 800
    end

    test "un reintento idempotente devuelve la compra original aunque el vuelo ya haya cerrado" do
      vuelo_id = "VUE-IDEM-CIERRE-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 1}))

      # La compra del último asiento cierra el vuelo
      assert {:ok, compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k-ultimo")
      Process.sleep(20)
      assert Vuelo.donde_esta(vuelo_id) == :error

      assert {:ok, ^compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k-ultimo")

      assert {:error, :idempotency_key_en_conflicto} =
               Vuelo.comprar(vuelo_id, "lucia", "ventana", "k-ultimo")

      assert {:error, :vuelo_finalizado, :agotado} =
               Vuelo.comprar(vuelo_id, "ana", "ventana", "k-otra")
    end

    test "la idempotency_key de un usuario no le entrega su compra a otro" do
      vuelo_id = "VUE-IDEM-USR-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 5, "pasillo" => 5}))

      assert {:ok, _} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")

      assert {:error, :idempotency_key_en_conflicto} =
               Vuelo.comprar(vuelo_id, "lucia", "pasillo", "k1")

      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.disponibles == %{ventana: 4, pasillo: 5, entre_asientos: 0}
    end

    test "publicaciones concurrentes del mismo vuelo crean un único grupo" do
      numero = "AR-RACE-#{System.unique_integer([:positive])}"
      vuelo_id = id_de(numero)
      params = params_vuelo(numero, %{"ventana" => 1})

      resultados =
        1..20
        |> Enum.map(fn _ -> Task.async(fn -> Vuelo.publicar(params) end) end)
        |> Task.await_many()

      # Una sola lo crea. Las demás chocan con el Registry mientras se crea, reconocen el
      # reintento si ya existe, o no lo pueden comparar si todavía no tiene líder.
      assert Enum.count(resultados, &match?({:ok, _}, &1)) == 1

      assert Enum.all?(resultados, fn
               {:ok, _} -> true
               {:ok, :ya_publicado, %{id: ^vuelo_id}} -> true
               {:error, motivo} -> motivo in [:vuelo_ya_existe, :no_disponible]
             end)

      # Un único grupo Raft: exactamente las N réplicas del vuelo publicado
      assert length(:pg.get_members(:pg, {:vuelo, vuelo_id})) == Vuelo.raft_config(:cluster_size)
    end

    test "publicar/1 rechaza asientos mal formados" do
      invalidos = [
        %{"ventana" => "5"},
        %{"ventana" => 1.5},
        %{"ventana" => -1, "pasillo" => 2},
        %{"ventanas" => 3},
        %{"ventana" => 0, "pasillo" => 0},
        %{},
        [1, 2]
      ]

      for asientos <- invalidos do
        vuelo_id = "VUE-ASIENTOS-#{System.unique_integer([:positive])}"
        assert {:error, :parametros_invalidos} = Vuelo.publicar(params_vuelo(vuelo_id, asientos))
        assert Vuelo.donde_esta(id_de(vuelo_id)) == :error
      end
    end

    test "publicar/1 exige una fecha y horario reales en formato AAAA-MM-DDTHH:MM" do
      invalidas = [
        "15/11/2026 14:30",
        "2026-11-15",
        "2026-13-01T10:00",
        "2026-02-30T10:00",
        "2026-11-15T25:00",
        "mañana"
      ]

      for fecha_hora <- invalidas do
        vuelo_id = "VUE-FECHA-#{System.unique_integer([:positive])}"
        params = params_vuelo(vuelo_id, %{"ventana" => 1}) |> Map.put("fecha_hora", fecha_hora)

        assert {:error, :fecha_invalida} = Vuelo.publicar(params)
        assert Vuelo.donde_esta(id_de(vuelo_id, fecha_hora)) == :error
      end

      for fecha_hora <- ["2026-11-15T14:30", "2026-11-15T14:30:00", "2028-02-29T00:00"] do
        vuelo_id = "VUE-FECHA-OK-#{System.unique_integer([:positive])}"
        params = params_vuelo(vuelo_id, %{"ventana" => 1}) |> Map.put("fecha_hora", fecha_hora)

        assert {:ok, estado} = Vuelo.publicar(params)
        assert estado.fecha_hora == fecha_hora
      end
    end

    test "crear_alerta/5 exige fechas reales en formato AAAA-MM-DD" do
      usuario = "user_fecha_#{System.unique_integer([:positive])}"

      invalidas = [
        {"01/11/2026", "30/11/2026"},
        {"2026-11", "2026-12"},
        {"2026-11-01", "2026-11-31"},
        {"2026-02-30", "2026-03-01"},
        {"2026-11-01T00:00", "2026-11-30"},
        {"noviembre", "diciembre"}
      ]

      for {inicio, fin} <- invalidas do
        assert {:error, :fecha_invalida} = Vuelo.crear_alerta(usuario, "EZE", "JFK", inicio, fin)
      end

      assert {:ok, []} = Vuelo.listar_alertas(usuario)

      # Fechas válidas pero en orden inverso siguen siendo parámetros inválidos
      assert {:error, :parametros_invalidos} =
               Vuelo.crear_alerta(usuario, "EZE", "JFK", "2026-11-30", "2026-11-01")

      assert {:error, :parametros_invalidos} =
               Vuelo.crear_alerta(usuario, "EZE", "JFK", nil, "2026-11-01")

      assert {:ok, _} = Vuelo.crear_alerta(usuario, "EZE", "JFK", "2026-11-15", "2026-11-15")
    end

    test "publicar/1 con una oferta que vence de inmediato responde igual" do
      vuelo_id = "VUE-FUGAZ-#{System.unique_integer([:positive])}"
      params = params_vuelo(vuelo_id, %{"ventana" => 1}) |> Map.put("tiempo_oferta_ms", 1)

      for _ <- 1..20 do
        numero = "#{vuelo_id}-#{System.unique_integer([:positive])}"
        assert {:ok, estado} = Vuelo.publicar(Map.put(params, "numero_vuelo", numero))
        assert estado.id == id_de(numero)
      end

      # Deja que venzan todos antes de terminar, para no emitir eventos sobre otros tests
      Process.sleep(30)
    end

    test "obtener/1 con Two-Step Fallback" do
      vuelo_id = "VUE-ACT-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(%{
          "aerolinea" => "AR",
          "numero_vuelo" => vuelo_id,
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

    test "listar/1 sin filtros devuelve todos los vuelos" do
      catalogo = Vuelo.listar(%{})
      assert is_list(catalogo.vuelos_activos)
      assert is_list(catalogo.vuelos_historicos)
    end

    test "listar/1 encuentra un vuelo por aerolínea y número, activo o cerrado" do
      numero = "AR-BUSCAR-#{System.unique_integer([:positive])}"
      {:ok, vuelo} = Vuelo.publicar(params_vuelo(numero, %{"ventana" => 1}))

      # Sin distinguir mayúsculas, igual que la clave del vuelo
      catalogo = Vuelo.listar(%{aerolinea: "tst", numero_vuelo: String.downcase(numero)})
      assert [%{id: id}] = catalogo.vuelos_activos
      assert id == vuelo.id
      assert Vuelo.listar(%{aerolinea: "OTRA", numero_vuelo: numero}).vuelos_activos == []

      # Cerrado, se encuentra en el histórico
      {:ok, _} = Vuelo.comprar(vuelo.id, "ana", "ventana", "k1")
      esperar(fn -> Vuelo.donde_esta(vuelo.id) == :error end)
      catalogo = Vuelo.listar(%{aerolinea: @aerolinea, numero_vuelo: numero})
      assert catalogo.vuelos_activos == []
      assert [%{id: ^id}] = catalogo.vuelos_historicos
    end

    test "listar/1 filtra activos por origen" do
      id = "LISTA-FILTRO-ORIG-#{System.unique_integer([:positive])}"

      {:ok, %{id: id}} =
        Vuelo.publicar(%{
          "aerolinea" => "AR",
          "numero_vuelo" => id,
          "origen" => "GRU",
          "destino" => "EZE",
          "tipo_avion" => "Boeing 737",
          "fecha_hora" => "2026-12-01T10:00",
          "tiempo_oferta_ms" => 120_000,
          "asientos" => %{"ventana" => 1}
        })

      catalogo = Vuelo.listar(%{origen: "GRU"})
      ids = Enum.map(catalogo.vuelos_activos, & &1.id)
      assert id in ids
      assert Enum.all?(catalogo.vuelos_activos, &(&1.origen == "GRU"))
    end

    test "listar/1 filtra históricos por estado" do
      id = "LISTA-FILTRO-EST-#{System.unique_integer([:positive])}"

      VuelosHistoricos.guardar(%{
        id: id,
        origen: "EZE",
        destino: "MAD",
        estado: :agotado,
        disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0}
      })

      catalogo = Vuelo.listar(%{estado: "agotado"})
      ids = Enum.map(catalogo.vuelos_historicos, & &1.id)
      assert id in ids
      assert Enum.all?(catalogo.vuelos_historicos, &(to_string(&1.estado) == "agotado"))
    end

    test "listar/1 filtra por disponibilidad mínima de asientos" do
      id_ok = "LISTA-FILTRO-CUPO-A-#{System.unique_integer([:positive])}"
      id_no = "LISTA-FILTRO-CUPO-B-#{System.unique_integer([:positive])}"

      {:ok, %{id: id_ok}} =
        Vuelo.publicar(%{
          "aerolinea" => "AR",
          "numero_vuelo" => id_ok,
          "origen" => "EZE",
          "destino" => "MAD",
          "tipo_avion" => "Boeing 737",
          "fecha_hora" => "2026-12-01T10:00",
          "tiempo_oferta_ms" => 120_000,
          "asientos" => %{"ventana" => 3}
        })

      {:ok, %{id: id_no}} =
        Vuelo.publicar(%{
          "aerolinea" => "AR",
          "numero_vuelo" => id_no,
          "origen" => "EZE",
          "destino" => "MAD",
          "tipo_avion" => "Boeing 737",
          "fecha_hora" => "2026-12-01T10:00",
          "tiempo_oferta_ms" => 120_000,
          "asientos" => %{"ventana" => 1}
        })

      catalogo = Vuelo.listar(%{min_ventana: 2})
      ids = Enum.map(catalogo.vuelos_activos, & &1.id)
      assert id_ok in ids
      refute id_no in ids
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

  # ============================================================================
  # Réplicas Raft (las N réplicas corren en este nodo por config de test)
  # ============================================================================

  defp replicas(vuelo_id), do: :pg.get_members(:pg, {:vuelo, vuelo_id})

  # nil si la réplica acaba de morir y :pg todavía no la sacó del grupo
  defp rol(pid) do
    :sys.get_state(pid).raft.role
  catch
    :exit, _ -> nil
  end

  defp lider(vuelo_id), do: Enum.find(replicas(vuelo_id), &(rol(&1) == :leader))

  # Un cliente que reintenta con la misma clave mientras el sistema no tenga una respuesta
  # definitiva, como pide la API ante un 503. El primer intento va directo a `destino`; los
  # siguientes, por la API pública, que busca la réplica en :pg.
  defp comprar_hasta_resolver(destino, vuelo_id, usuario, clave, intentos \\ 50) do
    resultado =
      if destino,
        do: Vuelo.reservar(destino, usuario, "ventana", clave),
        else: Vuelo.comprar(vuelo_id, usuario, "ventana", clave)

    case resultado do
      {:error, motivo} when motivo in [:no_disponible, :no_activo] and intentos > 0 ->
        Process.sleep(20)
        comprar_hasta_resolver(nil, vuelo_id, usuario, clave, intentos - 1)

      otro ->
        otro
    end
  end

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

  # ============================================================================
  # Publicación idempotente (aerolínea + número de vuelo + fecha y hora)
  # ============================================================================

  defp numero_unico, do: "AR-PUB-#{System.unique_integer([:positive])}"

  describe "Publicación idempotente" do
    test "un reintento con los mismos datos devuelve el mismo vuelo sin crear otro grupo" do
      params = params_vuelo(numero_unico(), %{"ventana" => 2})

      assert {:ok, vuelo} = Vuelo.publicar(params)
      assert {:ok, :ya_publicado, reintento} = Vuelo.publicar(params)
      assert reintento.id == vuelo.id
      assert length(replicas(vuelo.id)) == Vuelo.raft_config(:cluster_size)
    end

    test "números de vuelo distintos son vuelos distintos" do
      assert {:ok, vuelo_a} = Vuelo.publicar(params_vuelo(numero_unico(), %{"ventana" => 1}))
      assert {:ok, vuelo_b} = Vuelo.publicar(params_vuelo(numero_unico(), %{"ventana" => 1}))
      assert vuelo_a.id != vuelo_b.id
    end

    test "el reintento se reconoce aunque ya se hayan vendido asientos" do
      params = params_vuelo(numero_unico(), %{"ventana" => 2, "pasillo" => 1})
      {:ok, vuelo} = Vuelo.publicar(params)
      {:ok, _compra} = Vuelo.comprar(vuelo.id, "ana", "ventana", "k1")

      assert {:ok, :ya_publicado, reintento} = Vuelo.publicar(params)
      assert reintento.disponibles.ventana == 1
      assert reintento.asientos_iniciales == %{ventana: 2, pasillo: 1, entre_asientos: 0}
    end

    test "el mismo vuelo con otros asientos u otro tiempo de oferta es un conflicto" do
      params = params_vuelo(numero_unico(), %{"ventana" => 2})
      {:ok, _} = Vuelo.publicar(params)

      assert {:error, :vuelo_ya_existe} =
               Vuelo.publicar(Map.put(params, "asientos", %{"ventana" => 3}))

      assert {:error, :vuelo_ya_existe} =
               Vuelo.publicar(Map.put(params, "tiempo_oferta_ms", 60_000))
    end

    test "el reintento de un vuelo que ya cerró se resuelve con el histórico" do
      params = params_vuelo(numero_unico(), %{"ventana" => 1})
      {:ok, vuelo} = Vuelo.publicar(params)

      # La compra del último asiento cierra el vuelo
      {:ok, _} = Vuelo.comprar(vuelo.id, "ana", "ventana", "k1")
      esperar(fn -> Vuelo.donde_esta(vuelo.id) == :error end)

      assert {:ok, :ya_publicado, reintento} = Vuelo.publicar(params)
      assert reintento.id == vuelo.id
      assert reintento.estado == :agotado
    end
  end

  # Corre `fun` con otra configuración de Raft y después restaura la original
  defp con_config_raft(cambios, fun) do
    original = Application.get_env(:levantar_vuelo, :raft, [])
    Application.put_env(:levantar_vuelo, :raft, Keyword.merge(original, cambios))

    try do
      fun.()
    after
      Application.put_env(:levantar_vuelo, :raft, original)
    end
  end

  describe "Nodos para las réplicas (regla 10)" do
    test "sin tantos nodos conectados como réplicas, publicar responde :no_disponible y no crea nada" do
      # Los tests corren en un solo nodo: con réplicas en nodos distintos no alcanzan para 3
      numero = "AR-NODOS-#{System.unique_integer([:positive])}"

      con_config_raft([mismo_nodo: false, cluster_size: 3], fn ->
        assert Node.list() == []

        assert {:error, :no_disponible} =
                 Vuelo.publicar(params_vuelo(numero, %{"ventana" => 1}))
      end)

      assert Vuelo.donde_esta(id_de(numero)) == :error
      assert replicas(id_de(numero)) == []

      # Cuando haya nodos, el mismo vuelo se puede publicar: el intento fallido no dejó rastro
      assert {:ok, _} = Vuelo.publicar(params_vuelo(numero, %{"ventana" => 1}))
    end

    test "con tantos nodos como réplicas publica: un solo nodo alcanza para cluster_size 1" do
      numero = "AR-NODOS-UNO-#{System.unique_integer([:positive])}"

      con_config_raft([mismo_nodo: false, cluster_size: 1], fn ->
        assert {:ok, vuelo} = Vuelo.publicar(params_vuelo(numero, %{"ventana" => 2}))
        assert [pid] = replicas(vuelo.id)
        assert rol(pid) == :leader
        assert {:ok, _} = Vuelo.comprar(vuelo.id, "ana", "ventana", "k1")
      end)
    end
  end

  describe "Réplicas Raft" do
    test "publicar/1 responde con el grupo formado: una líder y el resto seguidoras" do
      vuelo_id = "VUE-RAFT-PUB-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 2}))

      roles = replicas(vuelo_id) |> Enum.map(&rol/1) |> Enum.frequencies()
      assert roles[:leader] == 1
      assert roles[:follower] == Vuelo.raft_config(:cluster_size) - 1

      # Ninguna quedó en recovering: todas son nuevas
      refute Enum.any?(replicas(vuelo_id), &:sys.get_state(&1).raft.recovering)
    end

    test "una compra que llega a una seguidora se redirige y se confirma en la líder" do
      vuelo_id = "VUE-RAFT-REDIR-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 2}))

      seguidora = Enum.find(replicas(vuelo_id), &(rol(&1) == :follower))
      assert {:ok, compra} = Vuelo.reservar(seguidora, "ana", "ventana", "k-redir")
      assert compra.asientos == %{ventana: 1}

      # Todas las réplicas terminan aplicando la compra
      esperar(fn ->
        Enum.all?(replicas(vuelo_id), &(Vuelo.estado(&1).disponibles.ventana == 1))
      end)
    end

    test "si se cae la líder, se elige otra y el vuelo sigue vendiendo sin perder compras" do
      vuelo_id = "VUE-RAFT-CAIDA-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 3}))
      {:ok, compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k-antes")

      lider_vieja = lider(vuelo_id)
      Process.exit(lider_vieja, :kill)

      lider_nueva = esperar(fn -> (l = lider(vuelo_id)) && l != lider_vieja && l end)

      # La compra confirmada está en el log de la líder nueva, pero puede no estar aplicada
      # todavía: la aplica cuando confirma su :no_op con la mayoría (regla §5.4.2)
      esperar(fn -> Vuelo.estado(lider_nueva).compras["k-antes"] == compra end)

      assert {:ok, _} = Vuelo.comprar(vuelo_id, "beto", "ventana", "k-despues")
      assert {:ok, :memoria_activa, estado} = Vuelo.obtener(vuelo_id)
      assert estado.disponibles.ventana == 1
      assert Map.keys(estado.compras) |> Enum.sort() == ["k-antes", "k-despues"]
    end

    test "compras concurrentes mientras se cae la líder: ni sobreventa ni compras perdidas" do
      asientos = 10
      compradores = 30
      vuelo_id = "VUE-RAFT-FAILOVER-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => asientos}))

      # Dos compras confirmadas antes de la caída
      {:ok, _} = Vuelo.comprar(vuelo_id, "previa_1", "ventana", "k-previa-1")
      {:ok, _} = Vuelo.comprar(vuelo_id, "previa_2", "ventana", "k-previa-2")

      lider_vieja = lider(vuelo_id)
      seguidoras = replicas(vuelo_id) -- [lider_vieja]

      # Con las seguidoras suspendidas la líder no junta mayoría: las compras quedan anotadas en
      # su log sin confirmar, con los compradores esperando respuesta. Los AppendEntries quedan
      # en el buzón de las seguidoras y se procesan al reanudarlas, así que la líder nueva puede
      # confirmar entradas que la vieja propuso y nunca respondió.
      Enum.each(seguidoras, &:sys.suspend/1)

      tareas =
        for n <- 1..compradores do
          usuario = "usuario_#{n}"
          clave = "k-failover-#{n}"

          Task.async(fn ->
            {clave, usuario, comprar_hasta_resolver(lider_vieja, vuelo_id, usuario, clave)}
          end)
        end

      # La caída ocurre con compras en vuelo, no antes ni después de todas
      esperar(fn -> map_size(:sys.get_state(lider_vieja).pendientes) >= 5 end)
      Process.exit(lider_vieja, :kill)
      Enum.each(seguidoras, &:sys.resume/1)

      resultados = Task.await_many(tareas, 30_000)

      confirmadas =
        for {clave, usuario, {:ok, compra}} <- resultados, do: {clave, usuario, compra}

      rechazos =
        for {_clave, _usuario, resultado} <- resultados,
            not match?({:ok, _}, resultado),
            do: resultado

      # Toda respuesta es definitiva: una compra o un rechazo porque no quedó cupo
      assert Enum.all?(rechazos, fn
               {:error, :sin_cupo_del_tipo, _disponibles} -> true
               {:error, :vuelo_agotado} -> true
               {:error, :vuelo_finalizado, :agotado} -> true
               _otro -> false
             end),
             "respuestas no definitivas o inesperadas: #{inspect(Enum.uniq(rechazos))}"

      # Hay más compradores que asientos: se venden exactamente los que quedaban
      assert length(confirmadas) == asientos - 2

      # Cada compra confirmada es del usuario que la pidió y tiene un asiento
      for {clave, usuario, compra} <- confirmadas do
        assert compra.id == clave
        assert compra.usuario_id == usuario
        assert compra.asientos == %{ventana: 1}
      end

      # El vuelo cerró agotado y su registro tiene exactamente las compras confirmadas a algún
      # cliente: ninguna confirmada se perdió y no hay ventas que nadie recibió
      historico =
        esperar(fn ->
          case VuelosHistoricos.obtener(vuelo_id) do
            {:ok, historico} -> historico
            :error -> nil
          end
        end)

      assert historico.estado == :agotado
      assert historico.disponibles.ventana == 0

      claves_esperadas =
        Enum.sort(["k-previa-1", "k-previa-2" | for({clave, _, _} <- confirmadas, do: clave)])

      assert historico.compras |> Map.keys() |> Enum.sort() == claves_esperadas
    end

    test "una réplica reiniciada nace en recovering y se pone al día con la líder" do
      vuelo_id = "VUE-RAFT-RECOV-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 3}))
      {:ok, _} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k1")

      seguidora = Enum.find(replicas(vuelo_id), &(rol(&1) == :follower))
      replica_id = :sys.get_state(seguidora).replica
      Process.exit(seguidora, :kill)

      # El supervisor la reinicia con los mismos attrs; vuelve vacía y se sincroniza
      nueva =
        esperar(fn ->
          case :pg.get_members(:pg, {:vuelo, vuelo_id, replica_id}) do
            [pid] when pid != seguidora -> pid
            _ -> nil
          end
        end)

      esperar(fn -> not :sys.get_state(nueva).raft.recovering end)
      assert Vuelo.estado(nueva).disponibles.ventana == 2
      assert Map.has_key?(Vuelo.estado(nueva).compras, "k1")
    end

    test "el vuelo vence aunque la líder se caiga antes de expirar" do
      :pg.join(:pg, :cluster_eventos, self())
      vuelo_id = "VUE-RAFT-VENCE-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(
          params_vuelo(vuelo_id, %{"ventana" => 3})
          |> Map.put("tiempo_oferta_ms", 300)
        )

      Process.exit(lider(vuelo_id), :kill)

      # La nueva líder reprograma el vencimiento con lo que falta (o expira enseguida)
      assert_receive {:evento_cluster, {:vuelo_expirado, %{id: ^vuelo_id}}}, 2_000
      esperar(fn -> match?({:ok, %{estado: :expirado}}, VuelosHistoricos.obtener(vuelo_id)) end)
      esperar(fn -> replicas(vuelo_id) == [] end)
    end

    test "listar/1 muestra un solo registro por vuelo aunque tenga varias réplicas" do
      vuelo_id = "VUE-RAFT-LISTA-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 2}))

      ids = Enum.map(Vuelo.listar().vuelos_activos, & &1.id)
      assert Enum.count(ids, &(&1 == vuelo_id)) == 1
    end

    test "una selección inválida se rechaza sin anotarse en el log" do
      vuelo_id = "VUE-RAFT-VALID-#{System.unique_integer([:positive])}"
      {:ok, %{id: vuelo_id}} = Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 2}))
      largo_antes = length(:sys.get_state(lider(vuelo_id)).raft.log)

      assert {:error, :asientos_invalidos} =
               Vuelo.comprar(vuelo_id, "ana", %{"ventana" => 0}, "k-cero")

      assert {:error, :tipo_asiento_invalido} =
               Vuelo.comprar(vuelo_id, "ana", "business", "k-business")

      assert length(:sys.get_state(lider(vuelo_id)).raft.log) == largo_antes
    end

    test "un pedido sin cupo del tipo se rechaza sin anotarse en el log" do
      vuelo_id = "VUE-RAFT-SINCUPO-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 1, "pasillo" => 2}))

      {:ok, compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k-ventana")
      largo_antes = length(:sys.get_state(lider(vuelo_id)).raft.log)

      assert {:error, :sin_cupo_del_tipo, %{ventana: 0, pasillo: 2}} =
               Vuelo.comprar(vuelo_id, "beto", "ventana", "k-otra-ventana")

      # Pide más de lo que queda de un tipo que todavía tiene cupo
      assert {:error, :sin_cupo_del_tipo, %{ventana: 0, pasillo: 2}} =
               Vuelo.comprar(vuelo_id, "beto", %{"pasillo" => 3}, "k-tres-pasillos")

      assert length(:sys.get_state(lider(vuelo_id)).raft.log) == largo_antes

      # El reintento de la compra confirmada sigue respondiendo la compra original
      assert {:ok, ^compra} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k-ventana")

      # Con cupo se propone como siempre
      assert {:ok, _} = Vuelo.comprar(vuelo_id, "beto", "pasillo", "k-pasillo")
      assert length(:sys.get_state(lider(vuelo_id)).raft.log) > largo_antes
    end

    test "sin cupo y con la clave en una compra sin confirmar, responde conflicto de clave" do
      vuelo_id = "VUE-RAFT-CLAVE-#{System.unique_integer([:positive])}"

      {:ok, %{id: vuelo_id}} =
        Vuelo.publicar(params_vuelo(vuelo_id, %{"ventana" => 1, "pasillo" => 2}))

      {:ok, _} = Vuelo.comprar(vuelo_id, "ana", "ventana", "k-ventana")
      pid_lider = lider(vuelo_id)
      seguidoras = List.delete(replicas(vuelo_id), pid_lider)

      con_clave = fn ->
        :sys.get_state(pid_lider).raft.log
        |> Enum.count(&match?(%{command: {:reservar, _, _, "k-repetida", _}}, &1))
      end

      # Con las seguidoras suspendidas la líder no confirma nada: las compras quedan en el log.
      # Se le pide directo a la líder y se reanuda enseguida, antes de que el check quorum la
      # haga renunciar (una ventana de elección sin respuestas de la mayoría).
      Enum.each(seguidoras, &:sys.suspend/1)

      try do
        primera = Task.async(fn -> Vuelo.reservar(pid_lider, "beto", "pasillo", "k-repetida") end)
        esperar(fn -> con_clave.() == 1 end)

        # Misma clave, otro usuario y sin cupo de ventana: se propone en lugar de rechazarse
        segunda = Task.async(fn -> Vuelo.reservar(pid_lider, "caro", "ventana", "k-repetida") end)
        esperar(fn -> con_clave.() == 2 end)

        Enum.each(seguidoras, &:sys.resume/1)

        assert {:ok, %{usuario_id: "beto"}} = Task.await(primera)
        assert {:error, :idempotency_key_en_conflicto} = Task.await(segunda)
      after
        Enum.each(seguidoras, fn pid ->
          try do
            :sys.resume(pid)
          catch
            _, _ -> :ok
          end
        end)
      end
    end
  end
end
