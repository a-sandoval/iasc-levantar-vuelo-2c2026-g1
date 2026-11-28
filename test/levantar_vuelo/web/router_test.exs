defmodule LevantarVuelo.Web.RouterTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias LevantarVuelo.Vuelo
  alias LevantarVuelo.Web.Router
  alias LevantarVuelo.Store.VuelosHistoricos
  alias LevantarVuelo.Store.Suscripciones

  @opts Router.init([])

  # El id que el sistema le asignó al vuelo publicado
  defp id_publicado(conn), do: Jason.decode!(conn.resp_body)["vuelo"]["id"]

  describe "POST /alertas" do
    test "registra una nueva alerta de búsqueda en el repositorio Suscripciones" do
      conn =
        conn(
          :post,
          "/alertas",
          Jason.encode!(%{
            "usuario_id" => "user_api_1",
            "origen" => "EZE",
            "destino" => "MAD",
            "fecha_inicio" => "2026-11-01",
            "fecha_fin" => "2026-11-30"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 201
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "alerta_creada"
      assert response["usuario_id"] == "user_api_1"
      assert response["fecha_inicio"] == "2026-11-01"
      assert response["fecha_fin"] == "2026-11-30"

      assert "user_api_1" in Suscripciones.buscar_suscriptores("EZE", "MAD", "2026-11-15T14:30")
    end

    test "rechaza con 400 Bad Request si fecha_inicio es posterior a fecha_fin" do
      conn =
        conn(
          :post,
          "/alertas",
          Jason.encode!(%{
            "usuario_id" => "user_api_err",
            "origen" => "EZE",
            "destino" => "MAD",
            "fecha_inicio" => "2026-11-30",
            "fecha_fin" => "2026-11-01"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 400
      response = Jason.decode!(conn.resp_body)
      assert response["error"] == "parametros_invalidos"
    end

    test "rechaza con 400 Bad Request si una fecha no es válida" do
      conn =
        conn(
          :post,
          "/alertas",
          Jason.encode!(%{
            "usuario_id" => "user_api_fecha",
            "origen" => "EZE",
            "destino" => "MAD",
            "fecha_inicio" => "2026-11-01",
            "fecha_fin" => "2026-11-31"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"] == "fecha_invalida"
      assert Suscripciones.listar_por_usuario("user_api_fecha") == []
    end

    test "rechaza con 400 Bad Request si faltan fechas" do
      conn =
        conn(
          :post,
          "/alertas",
          Jason.encode!(%{
            "usuario_id" => "user_api_err2",
            "origen" => "EZE",
            "destino" => "MAD"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 400
      response = Jason.decode!(conn.resp_body)
      assert response["error"] == "parametros_invalidos"
    end
  end

  describe "GET /alertas" do
    test "retorna las alertas asociadas a un usuario_id" do
      Suscripciones.guardar("user_list_alertas", "EZE", "MIA", "2026-11-15", "2026-11-15")
      Suscripciones.guardar("user_list_alertas", "EZE", "BCN", "2026-12-01", "2026-12-31")

      conn = conn(:get, "/alertas?usuario_id=user_list_alertas") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["usuario_id"] == "user_list_alertas"
      assert length(response["alertas"]) == 2
    end

    test "retorna 400 Bad Request si no se especifica usuario_id" do
      conn = conn(:get, "/alertas") |> Router.call(@opts)
      assert conn.status == 400
    end
  end

  describe "POST /vuelos" do
    test "publica un nuevo vuelo con id asignado por el sistema, ignorando el del cliente" do
      numero = "AR-API-#{System.unique_integer([:positive])}"

      conn =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "id" => "ID-DEL-CLIENTE",
            "aerolinea" => "AR",
            "numero_vuelo" => numero,
            "origen" => "EZE",
            "destino" => "MIA",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-11-15T14:30",
            "asientos" => %{"ventana" => 2, "pasillo" => 2, "entre_asientos" => 1},
            "tiempo_oferta_ms" => 120_000
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 201
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "vuelo_publicado"
      assert response["vuelo"]["id"] == Vuelo.id_para("AR", numero, "2026-11-15T14:30")
      assert response["vuelo"]["aerolinea"] == "AR"
      assert response["vuelo"]["numero_vuelo"] == numero
      assert response["vuelo"]["tipo_avion"] == "Boeing 737"
      assert response["vuelo"]["fecha_hora"] == "2026-11-15T14:30"
      assert response["vuelo"]["disponibles"]["entre_asientos"] == 1
      assert response["vuelo"]["estado"] == "activo"
    end

    test "el reintento con los mismos datos responde 200 con el mismo vuelo; con otros, 409" do
      payload = %{
        "aerolinea" => "AR",
        "numero_vuelo" => "AR-REINTENTO-#{System.unique_integer([:positive])}",
        "origen" => "EZE",
        "destino" => "MIA",
        "tipo_avion" => "Boeing 737",
        "fecha_hora" => "2026-11-15T14:30",
        "asientos" => %{"ventana" => 2},
        "tiempo_oferta_ms" => 120_000
      }

      publicar = fn body ->
        conn(:post, "/vuelos", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      conn1 = publicar.(payload)
      assert conn1.status == 201
      id = id_publicado(conn1)

      conn2 = publicar.(payload)
      assert conn2.status == 200
      response = Jason.decode!(conn2.resp_body)
      assert response["status"] == "vuelo_ya_publicado"
      assert response["vuelo"]["id"] == id

      conn3 = publicar.(Map.put(payload, "destino", "BCN"))
      assert conn3.status == 409
      assert Jason.decode!(conn3.resp_body)["error"] == "vuelo_ya_existe"
    end

    test "falla con 400 Bad Request si fecha_hora no es una fecha y horario válidos" do
      conn =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => "AR-#{System.unique_integer([:positive])}",
            "origen" => "EZE",
            "destino" => "COR",
            "tipo_avion" => "Airbus 320",
            "fecha_hora" => "15/11/2026 14:30",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"] == "fecha_invalida"
    end

    test "falla con 400 Bad Request si los asientos no son cantidades enteras válidas" do
      for asientos <- [
            %{"ventana" => "5"},
            %{"ventana" => 1.5},
            %{"ventana" => 0},
            %{"primera" => 2}
          ] do
        conn =
          conn(
            :post,
            "/vuelos",
            Jason.encode!(%{
              "aerolinea" => "AR",
              "numero_vuelo" => "AR-#{System.unique_integer([:positive])}",
              "origen" => "EZE",
              "destino" => "COR",
              "tipo_avion" => "Airbus 320",
              "fecha_hora" => "2026-11-15T14:30",
              "tiempo_oferta_ms" => 120_000,
              "asientos" => asientos
            })
          )
          |> put_req_header("content-type", "application/json")
          |> Router.call(@opts)

        assert conn.status == 400
        assert Jason.decode!(conn.resp_body)["error"] == "parametros_invalidos"
      end
    end

    test "falla con 400 Bad Request si falta algún campo obligatorio" do
      conn =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "origen" => "EZE",
            "destino" => "COR"
            # Falta tipo_avion, fecha_hora, asientos, tiempo_oferta_ms
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 400
      response = Jason.decode!(conn.resp_body)
      assert response["error"] == "parametros_invalidos"
    end
  end

  describe "POST /reservas" do
    setup do
      vuelo_id = "VUELO-RESERVA-#{System.unique_integer([:positive])}"

      vuelo_id =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => vuelo_id,
            "origen" => "EZE",
            "destino" => "SCL",
            "tipo_avion" => "Embraer 190",
            "fecha_hora" => "2026-11-15T14:30",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1, "pasillo" => 1, "entre_asientos" => 0}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
        |> id_publicado()

      %{vuelo_id: vuelo_id}
    end

    test "compra atómica confirmada descuenta asiento y responde 200 OK", %{vuelo_id: vuelo_id} do
      conn =
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "pasajero_1",
            "tipo_asiento" => "ventana",
            "idempotency_key" => "key-compra-1"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "confirmada"
      assert response["compra"]["asientos"] == %{"ventana" => 1}
      refute Map.has_key?(response["compra"], "tipo_asiento")
      assert response["compra"]["timestamp"] > 0
    end

    test "idempotencia transaccional: reintentar no cobra doble ni decrementa stock extra", %{
      vuelo_id: vuelo_id
    } do
      payload =
        Jason.encode!(%{
          "vuelo_id" => vuelo_id,
          "usuario_id" => "pasajero_idem",
          "tipo_asiento" => "pasillo",
          "idempotency_key" => "clave-idempotente-999"
        })

      conn1 =
        conn(:post, "/reservas", payload)
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn1.status == 200

      conn2 =
        conn(:post, "/reservas", payload)
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn2.status == 200

      resp1 = Jason.decode!(conn1.resp_body)
      resp2 = Jason.decode!(conn2.resp_body)
      assert resp1["compra"]["id"] == resp2["compra"]["id"]
    end

    test "responde 409 Conflict si no hay cupo del tipo solicitado", %{vuelo_id: vuelo_id} do
      conn(
        :post,
        "/reservas",
        Jason.encode!(%{
          "vuelo_id" => vuelo_id,
          "usuario_id" => "u1",
          "tipo_asiento" => "ventana",
          "idempotency_key" => "k-u1"
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

      conn_conflicto =
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "u2",
            "tipo_asiento" => "ventana",
            "idempotency_key" => "k-u2"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn_conflicto.status == 409
      resp = Jason.decode!(conn_conflicto.resp_body)
      assert resp["error"] == "sin_cupo_del_tipo"
    end

    test "compra varios asientos de tipos distintos en un solo pedido", %{vuelo_id: vuelo_id} do
      conn =
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "familia",
            "asientos" => %{"ventana" => 1, "pasillo" => 1},
            "idempotency_key" => "key-familia"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "confirmada"
      assert response["compra"]["asientos"] == %{"ventana" => 1, "pasillo" => 1}

      # Eran los dos últimos asientos: el vuelo cerró
      conn = conn(:get, "/vuelos/#{vuelo_id}") |> Router.call(@opts)
      response = Jason.decode!(conn.resp_body)
      assert response["origen_datos"] == "historico_ets"
      assert response["vuelo"]["estado"] == "agotado"
    end

    test "con tipo_asiento null asigna los asientos que queden e informa cuáles tocaron", %{
      vuelo_id: vuelo_id
    } do
      comprar = fn payload, key ->
        base = %{"vuelo_id" => vuelo_id, "usuario_id" => "indeciso", "idempotency_key" => key}

        conn(:post, "/reservas", Jason.encode!(Map.merge(base, payload)))
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      # Pide más asientos de los que quedan en total: no compra nada
      conn = comprar.(%{"asientos" => [%{"tipo_asiento" => nil, "cantidad" => 3}]}, "k-1")
      assert conn.status == 409

      assert Jason.decode!(conn.resp_body)["disponibles"] == %{
               "ventana" => 1,
               "pasillo" => 1,
               "entre_asientos" => 0
             }

      conn = comprar.(%{"tipo_asiento" => nil}, "k-2")
      assert conn.status == 200
      compra = Jason.decode!(conn.resp_body)["compra"]
      assert compra["solicitado"] == [%{"tipo_asiento" => nil, "cantidad" => 1}]
      assert compra["asientos"] == %{"pasillo" => 1}

      # Sin tipo_asiento ni asientos también es un asiento sin preferencia
      conn = comprar.(%{}, "k-3")
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["compra"]["asientos"] == %{"ventana" => 1}
    end

    test "responde 409 Conflict sin comprar nada si falta cupo de alguno de los tipos", %{
      vuelo_id: vuelo_id
    } do
      conn =
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "familia",
            "asientos" => %{"ventana" => 2, "pasillo" => 1},
            "idempotency_key" => "k-familia-sin-cupo"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 409
      response = Jason.decode!(conn.resp_body)
      assert response["error"] == "sin_cupo_del_tipo"

      assert response["solicitado"] == [
               %{"tipo_asiento" => "ventana", "cantidad" => 2},
               %{"tipo_asiento" => "pasillo", "cantidad" => 1}
             ]

      assert response["disponibles"] == %{"ventana" => 1, "pasillo" => 1, "entre_asientos" => 0}
    end

    test "responde 400 Bad Request ante una selección de asientos mal formada", %{
      vuelo_id: vuelo_id
    } do
      casos = [
        {%{"asientos" => %{}}, "asientos_invalidos"},
        {%{"asientos" => %{"ventana" => 0}}, "asientos_invalidos"},
        {%{"asientos" => %{"ventana" => "2"}}, "asientos_invalidos"},
        {%{"asientos" => %{"business" => 1}}, "tipo_asiento_invalido"},
        {%{"tipo_asiento" => "cualquiera"}, "tipo_asiento_invalido"},
        {%{"asientos" => [%{"tipo_asiento" => "ventana", "cantidad" => 0}]},
         "asientos_invalidos"},
        {%{"asientos" => ["ventana"]}, "asientos_invalidos"},
        {%{"asientos" => %{"ventana" => 1}, "tipo_asiento" => "pasillo"}, "asientos_invalidos"}
      ]

      for {seleccion, error} <- casos do
        payload =
          Map.merge(
            %{"vuelo_id" => vuelo_id, "usuario_id" => "u1", "idempotency_key" => "k"},
            seleccion
          )

        conn =
          conn(:post, "/reservas", Jason.encode!(payload))
          |> put_req_header("content-type", "application/json")
          |> Router.call(@opts)

        assert conn.status == 400
        assert Jason.decode!(conn.resp_body)["error"] == error
      end
    end

    test "responde 400 Bad Request ante tipos de dato o tipo de asiento inválidos", %{
      vuelo_id: vuelo_id
    } do
      casos = [
        {%{"vuelo_id" => vuelo_id, "usuario_id" => %{"a" => 1}, "tipo_asiento" => "ventana"},
         "parametros_invalidos"},
        {%{"vuelo_id" => vuelo_id, "usuario_id" => 7, "tipo_asiento" => "ventana"},
         "parametros_invalidos"},
        {%{"vuelo_id" => vuelo_id, "usuario_id" => "u1", "tipo_asiento" => "business"},
         "tipo_asiento_invalido"}
      ]

      for {payload, error} <- casos do
        payload = Map.put(payload, "idempotency_key", "k")

        conn =
          conn(:post, "/reservas", Jason.encode!(payload))
          |> put_req_header("content-type", "application/json")
          |> Router.call(@opts)

        assert conn.status == 400
        assert Jason.decode!(conn.resp_body)["error"] == error
      end

      # El vuelo sigue intacto
      conn = conn(:get, "/vuelos/#{vuelo_id}") |> Router.call(@opts)
      vuelo = Jason.decode!(conn.resp_body)["vuelo"]
      assert vuelo["disponibles"] == %{"ventana" => 1, "pasillo" => 1, "entre_asientos" => 0}
    end

    test "responde 400 Bad Request si falta la idempotency_key, sin comprar nada", %{
      vuelo_id: vuelo_id
    } do
      base = %{"vuelo_id" => vuelo_id, "usuario_id" => "u1", "tipo_asiento" => "ventana"}

      for payload <- [
            base,
            Map.put(base, "idempotency_key", ""),
            Map.put(base, "idempotency_key", 7)
          ] do
        conn =
          conn(:post, "/reservas", Jason.encode!(payload))
          |> put_req_header("content-type", "application/json")
          |> Router.call(@opts)

        assert conn.status == 400
        assert Jason.decode!(conn.resp_body)["error"] == "idempotency_key_requerida"
      end

      conn = conn(:get, "/vuelos/#{vuelo_id}") |> Router.call(@opts)
      vuelo = Jason.decode!(conn.resp_body)["vuelo"]
      assert vuelo["disponibles"] == %{"ventana" => 1, "pasillo" => 1, "entre_asientos" => 0}
    end

    test "responde 409 Conflict si otro usuario reutiliza una idempotency_key", %{
      vuelo_id: vuelo_id
    } do
      comprar = fn usuario ->
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => usuario,
            "tipo_asiento" => "pasillo",
            "idempotency_key" => "clave-compartida"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      assert comprar.("ana").status == 200

      conn = comprar.("lucia")
      assert conn.status == 409
      assert Jason.decode!(conn.resp_body)["error"] == "idempotency_key_en_conflicto"
    end

    test "un reintento idempotente tras el cierre del vuelo responde 200 con la compra original",
         %{vuelo_id: vuelo_id} do
      comprar = fn usuario, tipo, key ->
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => usuario,
            "tipo_asiento" => tipo,
            "idempotency_key" => key
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      assert comprar.("u1", "ventana", "k-u1").status == 200
      ultima = comprar.("u2", "pasillo", "k-u2")
      assert ultima.status == 200

      reintento = comprar.("u2", "pasillo", "k-u2")
      assert reintento.status == 200
      assert Jason.decode!(reintento.resp_body) == Jason.decode!(ultima.resp_body)
    end

    test "responde 503 Service Unavailable si el actor del vuelo se cae durante la compra" do
      vuelo_id = "VUELO-CAIDO-#{System.unique_integer([:positive])}"
      test_pid = self()

      # Proceso que se hace pasar por el actor del vuelo y falla al recibir la compra
      spawn(fn ->
        :pg.join(:pg, {:vuelo, vuelo_id}, self())
        send(test_pid, :actor_registrado)

        receive do
          {:"$gen_call", _from, _mensaje} -> exit(:falla_simulada)
        end
      end)

      assert_receive :actor_registrado, 1000

      conn =
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "u1",
            "tipo_asiento" => "ventana",
            "idempotency_key" => "k-503"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 503
      assert Jason.decode!(conn.resp_body)["error"] == "vuelo_no_disponible"
    end

    test "GET /vuelos/:id responde 503, y no 404, si el vuelo está activo pero no responde" do
      vuelo_id = "VUELO-GET-CAIDO-#{System.unique_integer([:positive])}"
      test_pid = self()

      # Réplica registrada en :pg que falla al recibir la consulta
      spawn(fn ->
        :pg.join(:pg, {:vuelo, vuelo_id}, self())
        send(test_pid, :actor_registrado)

        receive do
          {:"$gen_call", _from, _mensaje} -> exit(:falla_simulada)
        end
      end)

      assert_receive :actor_registrado, 1000

      conn = conn(:get, "/vuelos/#{vuelo_id}") |> Router.call(@opts)

      assert conn.status == 503
      assert get_resp_header(conn, "retry-after") == ["1"]
      assert Jason.decode!(conn.resp_body)["error"] == "vuelo_no_disponible"
    end

    test "Two-Step Fallback en POST /reservas responde 410 Gone si el vuelo ya cerró y está en histórico",
         %{vuelo_id: vuelo_id} do
      # Comprar ambos asientos para agotar el vuelo
      conn(
        :post,
        "/reservas",
        Jason.encode!(%{
          "vuelo_id" => vuelo_id,
          "usuario_id" => "u1",
          "tipo_asiento" => "ventana",
          "idempotency_key" => "k-u1"
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

      conn(
        :post,
        "/reservas",
        Jason.encode!(%{
          "vuelo_id" => vuelo_id,
          "usuario_id" => "u2",
          "tipo_asiento" => "pasillo",
          "idempotency_key" => "k-u2"
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

      # Ahora el proceso murió y está en VuelosHistoricos
      conn_fallback =
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "u3",
            "tipo_asiento" => "ventana",
            "idempotency_key" => "k-u3"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn_fallback.status == 410
      resp = Jason.decode!(conn_fallback.resp_body)
      assert resp["error"] == "vuelo_finalizado"
      assert resp["motivo"] == "agotado"
    end
  end

  describe "GET /vuelos y GET /vuelos/:id (Two-Step Fallback)" do
    test "GET /vuelos devuelve catálogo combinado" do
      conn = conn(:get, "/vuelos") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert is_list(response["vuelos_activos"])
      assert is_list(response["vuelos_historicos"])
    end

    test "GET /vuelos/:id responde desde memoria activa si el proceso vive" do
      vuelo_id = "VUELO-MEM-#{System.unique_integer([:positive])}"

      vuelo_id =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => vuelo_id,
            "origen" => "EZE",
            "destino" => "COR",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-11-15T14:30",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
        |> id_publicado()

      conn = conn(:get, "/vuelos/#{vuelo_id}") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["origen_datos"] == "memoria_activa"
      assert response["vuelo"]["id"] == vuelo_id
    end

    test "GET /vuelos/:id responde desde histórico si el vuelo finalizó (Two-Step Fallback)" do
      historico_id = "VUELO-HIST-ETS-#{System.unique_integer([:positive])}"

      VuelosHistoricos.guardar(%{
        id: historico_id,
        origen: "EZE",
        destino: "MDZ",
        tipo_avion: "Boeing 737",
        fecha_hora: "2026-11-15T14:30",
        tiempo_oferta_ms: 120_000,
        estado: :agotado
      })

      conn = conn(:get, "/vuelos/#{historico_id}") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["origen_datos"] == "historico_ets"
      assert response["vuelo"]["id"] == historico_id
    end

    test "GET /vuelos no expone compras en ningún vuelo" do
      vuelo_id = "VUELO-SIN-COMPRAS-#{System.unique_integer([:positive])}"

      vuelo_id =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => vuelo_id,
            "origen" => "EZE",
            "destino" => "MAD",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
        |> id_publicado()

      conn(
        :post,
        "/reservas",
        Jason.encode!(%{
          "vuelo_id" => vuelo_id,
          "usuario_id" => "u1",
          "tipo_asiento" => "ventana",
          "idempotency_key" => "k-u1"
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

      # El vuelo agotó y pasó a histórico
      conn = conn(:get, "/vuelos") |> Router.call(@opts)
      response = Jason.decode!(conn.resp_body)
      todos = response["vuelos_activos"] ++ response["vuelos_historicos"]
      assert Enum.all?(todos, fn v -> not Map.has_key?(v, "compras") end)
    end

    test "GET /vuelos/:id no expone compras" do
      vuelo_id = "VUELO-ID-SIN-COMPRAS-#{System.unique_integer([:positive])}"

      vuelo_id =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => vuelo_id,
            "origen" => "EZE",
            "destino" => "MAD",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
        |> id_publicado()

      conn = conn(:get, "/vuelos/#{vuelo_id}") |> Router.call(@opts)
      assert conn.status == 200
      vuelo = Jason.decode!(conn.resp_body)["vuelo"]
      refute Map.has_key?(vuelo, "compras")
    end

    test "GET /vuelos/:id responde 404 Not Found si no existe en memoria ni en histórico" do
      conn = conn(:get, "/vuelos/NUNCA-EXISTIO-404") |> Router.call(@opts)
      assert conn.status == 404
      response = Jason.decode!(conn.resp_body)
      assert response["error"] == "vuelo_no_encontrado"
    end

    test "GET /vuelos filtra por origen" do
      id_match = "FILTRO-GRU-#{System.unique_integer([:positive])}"
      id_otro = "FILTRO-MVD-#{System.unique_integer([:positive])}"

      publicar = fn id, origen, destino ->
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => id,
            "origen" => origen,
            "destino" => destino,
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      id_match = id_publicado(publicar.(id_match, "GRU", "MVD"))
      id_otro = id_publicado(publicar.(id_otro, "MVD", "GRU"))

      conn = conn(:get, "/vuelos?origen=GRU") |> Router.call(@opts)

      ids =
        conn
        |> Map.fetch!(:resp_body)
        |> Jason.decode!()
        |> Map.fetch!("vuelos_activos")
        |> Enum.map(& &1["id"])

      assert id_match in ids
      refute id_otro in ids
    end

    test "GET /vuelos filtra por destino" do
      id_match = "FILTRO-DEST-A-#{System.unique_integer([:positive])}"
      id_otro = "FILTRO-DEST-B-#{System.unique_integer([:positive])}"

      publicar = fn id, destino ->
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => id,
            "origen" => "EZE",
            "destino" => destino,
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      id_match = id_publicado(publicar.(id_match, "PMI"))
      id_otro = id_publicado(publicar.(id_otro, "NRT"))

      conn = conn(:get, "/vuelos?destino=PMI") |> Router.call(@opts)

      ids =
        conn
        |> Map.fetch!(:resp_body)
        |> Jason.decode!()
        |> Map.fetch!("vuelos_activos")
        |> Enum.map(& &1["id"])

      assert id_match in ids
      refute id_otro in ids
    end

    test "GET /vuelos filtra históricos por estado" do
      id_agotado = "FILTRO-AGOT-#{System.unique_integer([:positive])}"
      id_expirado = "FILTRO-EXPIR-#{System.unique_integer([:positive])}"

      VuelosHistoricos.guardar(%{
        id: id_agotado,
        origen: "EZE",
        destino: "BOG",
        estado: :agotado,
        disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0}
      })

      VuelosHistoricos.guardar(%{
        id: id_expirado,
        origen: "EZE",
        destino: "BOG",
        estado: :expirado,
        disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0}
      })

      conn = conn(:get, "/vuelos?estado=agotado") |> Router.call(@opts)
      response = Jason.decode!(conn.resp_body)
      ids_hist = Enum.map(response["vuelos_historicos"], & &1["id"])

      assert id_agotado in ids_hist
      refute id_expirado in ids_hist
      assert response["vuelos_activos"] == []
    end

    test "GET /vuelos filtra por disponibilidad mínima de asientos" do
      id_con_cupo = "FILTRO-CUPO-A-#{System.unique_integer([:positive])}"
      id_sin_cupo = "FILTRO-CUPO-B-#{System.unique_integer([:positive])}"

      publicar = fn id, ventana ->
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => id,
            "origen" => "EZE",
            "destino" => "SCQ",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => ventana}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      id_con_cupo = id_publicado(publicar.(id_con_cupo, 3))
      id_sin_cupo = id_publicado(publicar.(id_sin_cupo, 1))

      conn = conn(:get, "/vuelos?min_ventana=2") |> Router.call(@opts)

      ids =
        conn
        |> Map.fetch!(:resp_body)
        |> Jason.decode!()
        |> Map.fetch!("vuelos_activos")
        |> Enum.map(& &1["id"])

      assert id_con_cupo in ids
      refute id_sin_cupo in ids
    end

    test "GET /vuelos combina múltiples filtros" do
      id_match = "FILTRO-COMB-A-#{System.unique_integer([:positive])}"
      id_origen_mal = "FILTRO-COMB-B-#{System.unique_integer([:positive])}"
      id_cupo_mal = "FILTRO-COMB-C-#{System.unique_integer([:positive])}"

      publicar = fn id, origen, ventana ->
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => id,
            "origen" => origen,
            "destino" => "SYD",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => ventana}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      id_match = id_publicado(publicar.(id_match, "EZE", 3))
      id_origen_mal = id_publicado(publicar.(id_origen_mal, "GRU", 3))
      id_cupo_mal = id_publicado(publicar.(id_cupo_mal, "EZE", 1))

      conn = conn(:get, "/vuelos?origen=EZE&destino=SYD&min_ventana=2") |> Router.call(@opts)

      ids =
        conn
        |> Map.fetch!(:resp_body)
        |> Jason.decode!()
        |> Map.fetch!("vuelos_activos")
        |> Enum.map(& &1["id"])

      assert id_match in ids
      refute id_origen_mal in ids
      refute id_cupo_mal in ids
    end

    test "GET /vuelos ignora query params con valores inválidos" do
      conn = conn(:get, "/vuelos?min_ventana=abc&min_pasillo=-5") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert is_list(response["vuelos_activos"])
    end
  end

  describe "GET /vuelos/:id/reservas" do
    setup do
      vuelo_id = "VUELO-RESERVAS-#{System.unique_integer([:positive])}"

      vuelo_id =
        conn(
          :post,
          "/vuelos",
          Jason.encode!(%{
            "aerolinea" => "AR",
            "numero_vuelo" => vuelo_id,
            "origen" => "EZE",
            "destino" => "MAD",
            "tipo_avion" => "Boeing 737",
            "fecha_hora" => "2026-12-01T10:00",
            "tiempo_oferta_ms" => 120_000,
            "asientos" => %{"ventana" => 2, "pasillo" => 1}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
        |> id_publicado()

      %{vuelo_id: vuelo_id}
    end

    test "devuelve 200 con las compras del vuelo", %{vuelo_id: vuelo_id} do
      conn(
        :post,
        "/reservas",
        Jason.encode!(%{
          "vuelo_id" => vuelo_id,
          "usuario_id" => "pasajero_1",
          "tipo_asiento" => "ventana",
          "idempotency_key" => "key-reservas-1"
        })
      )
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

      conn = conn(:get, "/vuelos/#{vuelo_id}/reservas") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["origen_datos"] == "memoria_activa"
      assert map_size(response["vuelo"]["compras"]) == 1
    end

    test "no expone idempotencias en la respuesta", %{vuelo_id: vuelo_id} do
      conn = conn(:get, "/vuelos/#{vuelo_id}/reservas") |> Router.call(@opts)
      response = Jason.decode!(conn.resp_body)
      refute Map.has_key?(response["vuelo"], "idempotencias")
    end

    test "devuelve 404 si el vuelo no existe" do
      conn = conn(:get, "/vuelos/NUNCA-EXISTIO/reservas") |> Router.call(@opts)
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "vuelo_no_encontrado"
    end

    test "funciona con vuelo histórico (Two-Step Fallback)", %{vuelo_id: vuelo_id} do
      # Agotar el vuelo
      for tipo <- ["ventana", "ventana", "pasillo"] do
        conn(
          :post,
          "/reservas",
          Jason.encode!(%{
            "vuelo_id" => vuelo_id,
            "usuario_id" => "u_#{tipo}_#{System.unique_integer([:positive])}",
            "tipo_asiento" => tipo,
            "idempotency_key" => "k-#{tipo}-#{System.unique_integer([:positive])}"
          })
        )
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)
      end

      conn = conn(:get, "/vuelos/#{vuelo_id}/reservas") |> Router.call(@opts)
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["origen_datos"] == "historico_ets"
      assert map_size(response["vuelo"]["compras"]) == 3
    end
  end

  describe "GET /notificaciones/stream" do
    test "requiere parámetro ?usuario_id" do
      conn = conn(:get, "/notificaciones/stream") |> Router.call(@opts)
      assert conn.status == 400
    end

    test "conecta y entrega headers SSE" do
      task =
        Task.async(fn ->
          conn(:get, "/notificaciones/stream?usuario_id=usr_test_sse")
          |> Router.call(@opts)
        end)

      Process.sleep(50)
      assert [{pid, _}] = Registry.lookup(LevantarVuelo.SseRegistry, "usr_test_sse")

      send(pid, :cerrar_stream)
      conn = Task.await(task, 2000)

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["text/event-stream"]
      assert get_resp_header(conn, "x-accel-buffering") == ["no"]
    end
  end

  describe "Health checks" do
    test "GET /health responde 200 con telemetría de BEAM" do
      conn = conn(:get, "/health") |> Router.call(@opts)
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "ok"
      assert is_binary(body["nodo"])
      assert is_list(body["nodos_conectados"])
      assert is_integer(body["schedulers"])
      assert is_float(body["memoria_mb"])
      assert is_integer(body["procesos"])
    end

    test "GET /health/ready responde 200 en modo local/mononodo" do
      conn = conn(:get, "/health/ready") |> Router.call(@opts)
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "ready"
    end

    test "GET /health/ready responde 503 si MIN_PEERS exige más nodos de los conectados" do
      System.put_env("MIN_PEERS", "99")

      on_exit(fn ->
        System.delete_env("MIN_PEERS")
      end)

      conn = conn(:get, "/health/ready") |> Router.call(@opts)
      assert conn.status == 503
      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "not_ready"
      assert body["min_requeridos"] == 99
    end
  end
end
