defmodule LevantarVuelo.Vuelo.CoreTest do
  use ExUnit.Case, async: true

  alias LevantarVuelo.Vuelo.Core

  @default_attrs %{
    id: "AR-100",
    origen: "EZE",
    destino: "MAD",
    tipo_avion: "Boeing 737",
    fecha_hora: "2026-11-15T14:30",
    tiempo_oferta_ms: 120_000,
    asientos: %{ventana: 2, pasillo: 3, entre_asientos: 1}
  }

  describe "new/1 (Determinismo estricto)" do
    test "construye el struct con los atributos provistos de forma determinista" do
      core = Core.new(@default_attrs)

      assert core.id == "AR-100"
      assert core.origen == "EZE"
      assert core.destino == "MAD"
      assert core.tipo_avion == "Boeing 737"
      assert core.fecha_hora == "2026-11-15T14:30"
      assert core.tiempo_oferta_ms == 120_000
      assert core.disponibles == %{ventana: 2, pasillo: 3, entre_asientos: 1}
      assert core.estado == :activo
      assert Core.total_asientos(core) == 6
    end

    test "falla si no se provee :id (elimina generación de IDs aleatorios impuros)" do
      assert_raise ArgumentError, ~r/Se requiere :id/, fn ->
        Core.new(%{
          origen: "EZE",
          destino: "MAD",
          tipo_avion: "Boeing 737",
          fecha_hora: "2026-11-15T14:30",
          tiempo_oferta_ms: 120_000,
          asientos: %{ventana: 2, pasillo: 3, entre_asientos: 1}
        })
      end
    end

    test "si los asientos suman 0, arranca en estado :agotado" do
      attrs = %{
        @default_attrs
        | id: "AR-000",
          asientos: %{ventana: 0, pasillo: 0, entre_asientos: 0}
      }

      core = Core.new(attrs)
      assert core.estado == :agotado
      assert Core.total_asientos(core) == 0
    end
  end

  describe "comprar_asiento/5 (Determinismo con metadata inyectada)" do
    test "descuenta atómicamente e incorpora el timestamp y compra_id provistos en metadata" do
      attrs = %{@default_attrs | id: "V1", asientos: %{ventana: 1, pasillo: 2, entre_asientos: 0}}
      core = Core.new(attrs)
      metadata = %{compra_id: "compra-fija-123", timestamp: 1_700_000_000}

      assert {:ok, compra, nuevo_core} =
               Core.comprar_asiento(core, "user1", :ventana, "idem-1", metadata)

      assert compra.id == "compra-fija-123"
      assert compra.timestamp == 1_700_000_000
      assert compra.asientos == %{ventana: 1}
      assert compra.usuario_id == "user1"
      assert nuevo_core.disponibles == %{ventana: 0, pasillo: 2, entre_asientos: 0}
      assert nuevo_core.estado == :activo
    end

    test "compra asiento de tipo entre_asientos correctamente" do
      attrs = %{
        @default_attrs
        | id: "V-MEDIO",
          asientos: %{ventana: 0, pasillo: 0, entre_asientos: 2}
      }

      core = Core.new(attrs)

      assert {:ok, compra, nuevo_core} =
               Core.comprar_asiento(core, "user1", :entre_asientos, "idem-e1")

      assert compra.asientos == %{entre_asientos: 1}
      assert nuevo_core.disponibles.entre_asientos == 1
    end

    test "rechaza compra cuando no hay cupo del tipo solicitado" do
      attrs = %{@default_attrs | id: "V1", asientos: %{ventana: 0, pasillo: 2, entre_asientos: 0}}
      core = Core.new(attrs)

      assert {:error, :sin_cupo_del_tipo, ^core} =
               Core.comprar_asiento(core, "user1", :ventana, "idem-1")

      assert core.disponibles.pasillo == 2
    end

    test "muta atómicamente a :agotado al comprar el último asiento del vuelo" do
      attrs = %{@default_attrs | id: "V1", asientos: %{ventana: 1, pasillo: 0, entre_asientos: 0}}
      core = Core.new(attrs)

      assert {:ok, _compra, nuevo_core} = Core.comprar_asiento(core, "user1", :ventana, "idem-1")
      assert nuevo_core.disponibles == %{ventana: 0, pasillo: 0, entre_asientos: 0}
      assert nuevo_core.estado == :agotado
    end

    test "idempotencia transaccional: reintentar con la misma key devuelve el resultado previo sin decrementar stock" do
      attrs = %{@default_attrs | id: "V1", asientos: %{ventana: 2, pasillo: 1, entre_asientos: 0}}
      core = Core.new(attrs)

      {:ok, compra1, core_despues_1} =
        Core.comprar_asiento(core, "user1", :ventana, "idem-key-abc")

      assert core_despues_1.disponibles.ventana == 1

      # Reintento idéntico
      assert {:ok, compra2, core_despues_2} =
               Core.comprar_asiento(core_despues_1, "user1", :ventana, "idem-key-abc")

      assert compra2.id == compra1.id
      assert core_despues_2.disponibles.ventana == 1
    end

    test "rechaza compras si el vuelo ya está agotado o expirado" do
      core_agotado =
        Core.new(%{
          @default_attrs
          | id: "V1",
            asientos: %{ventana: 0, pasillo: 0, entre_asientos: 0}
        })

      assert {:error, :vuelo_agotado, _} =
               Core.comprar_asiento(core_agotado, "user1", :ventana, "k1")

      {:ok, core_expirado} =
        Core.expirar(Core.new(%{@default_attrs | id: "V2", asientos: %{ventana: 5}}))

      assert {:error, :vuelo_expirado, _} =
               Core.comprar_asiento(core_expirado, "user1", :ventana, "k2")
    end
  end

  describe "comprar_asiento/5 (validaciones e idempotencia estricta)" do
    setup do
      %{core: Core.new(%{@default_attrs | id: "V-VAL"})}
    end

    test "rechaza un tipo de asiento inexistente sin tocar el inventario", %{core: core} do
      assert {:error, :tipo_asiento_invalido, ^core} =
               Core.comprar_asiento(core, "user1", "business", nil)

      assert {:error, :tipo_asiento_invalido, ^core} =
               Core.comprar_asiento(core, "user1", :desconocido, nil)

      assert {:error, :tipo_asiento_invalido, ^core} =
               Core.comprar_asiento(core, "user1", 42, nil)
    end

    test "rechaza un usuario_id que no es texto en lugar de fallar", %{core: core} do
      assert {:error, :parametros_invalidos, ^core} =
               Core.comprar_asiento(core, %{"a" => 1}, :ventana, nil)

      assert {:error, :parametros_invalidos, ^core} =
               Core.comprar_asiento(core, nil, :ventana, nil)

      assert {:error, :parametros_invalidos, ^core} =
               Core.comprar_asiento(core, "", :ventana, nil)
    end

    test "la misma key usada por otro usuario o para otro tipo es un conflicto", %{core: core} do
      {:ok, compra, core} = Core.comprar_asiento(core, "ana", :ventana, "k1")

      assert {:error, :idempotency_key_en_conflicto, ^core} =
               Core.comprar_asiento(core, "lucia", :ventana, "k1")

      assert {:error, :idempotency_key_en_conflicto, ^core} =
               Core.comprar_asiento(core, "ana", :pasillo, "k1")

      assert {:ok, ^compra, ^core} = Core.comprar_asiento(core, "ana", "ventana", "k1")
      assert core.disponibles.ventana == 1
    end

    test "un reintento idempotente devuelve la compra aunque el vuelo haya expirado o se haya agotado" do
      core = Core.new(%{@default_attrs | id: "V-EXP", asientos: %{ventana: 2}})
      {:ok, compra, core} = Core.comprar_asiento(core, "ana", :ventana, "k1")
      {:ok, expirado} = Core.expirar(core)

      assert {:ok, ^compra, ^expirado} = Core.comprar_asiento(expirado, "ana", :ventana, "k1")
      assert {:error, :vuelo_expirado, _} = Core.comprar_asiento(expirado, "ana", :ventana, "k2")

      core = Core.new(%{@default_attrs | id: "V-AGO", asientos: %{ventana: 1}})
      {:ok, compra, agotado} = Core.comprar_asiento(core, "ana", :ventana, "k1")

      assert {:ok, ^compra, ^agotado} = Core.comprar_asiento(agotado, "ana", :ventana, "k1")
      assert {:error, :vuelo_agotado, _} = Core.comprar_asiento(agotado, "ana", :ventana, "k2")
    end
  end

  describe "comprar_asientos/5 (varios asientos en una compra atómica)" do
    setup do
      # 2 ventana, 3 pasillo, 1 entre_asientos
      %{core: Core.new(%{@default_attrs | id: "V-MULTI"})}
    end

    test "descuenta todos los asientos pedidos, de tipos distintos, en una sola compra", %{
      core: core
    } do
      metadata = %{compra_id: "c-1", timestamp: 1000}

      assert {:ok, compra, nuevo_core} =
               Core.comprar_asientos(
                 core,
                 "ana",
                 %{"ventana" => 2, "pasillo" => 1},
                 "k1",
                 metadata
               )

      assert compra.asientos == %{ventana: 2, pasillo: 1}
      assert compra.usuario_id == "ana"
      assert nuevo_core.disponibles == %{ventana: 0, pasillo: 2, entre_asientos: 1}
      assert nuevo_core.estado == :activo
      assert map_size(nuevo_core.compras) == 1
    end

    test "si falta cupo de un solo tipo no se compra ninguno", %{core: core} do
      assert {:error, :sin_cupo_del_tipo, ^core} =
               Core.comprar_asientos(core, "ana", %{ventana: 2, entre_asientos: 2}, nil)

      assert core.disponibles == %{ventana: 2, pasillo: 3, entre_asientos: 1}
    end

    test "comprar todo el cupo en una compra agota el vuelo", %{core: core} do
      assert {:ok, _compra, nuevo_core} =
               Core.comprar_asientos(
                 core,
                 "ana",
                 %{ventana: 2, pasillo: 3, entre_asientos: 1},
                 nil
               )

      assert nuevo_core.estado == :agotado
      assert Core.total_asientos(nuevo_core) == 0
    end

    test "una compra de un asiento informa asientos igual que una de varios", %{core: core} do
      assert {:ok, compra, _} = Core.comprar_asientos(core, "ana", %{ventana: 1}, nil)
      assert compra.asientos == %{ventana: 1}
      refute Map.has_key?(compra, :tipo_asiento)

      assert {:ok, compra, _} = Core.comprar_asiento(core, "ana", :pasillo, nil)
      assert compra.asientos == %{pasillo: 1}
    end

    test "ignora tipos pedidos con cantidad 0", %{core: core} do
      assert {:ok, compra, _} = Core.comprar_asientos(core, "ana", %{ventana: 1, pasillo: 0}, nil)
      assert compra.asientos == %{ventana: 1}
    end

    test "rechaza selecciones mal formadas sin tocar el inventario", %{core: core} do
      assert {:error, :asientos_invalidos, ^core} = Core.comprar_asientos(core, "ana", %{}, nil)

      assert {:error, :asientos_invalidos, ^core} =
               Core.comprar_asientos(core, "ana", %{ventana: 0}, nil)

      assert {:error, :asientos_invalidos, ^core} =
               Core.comprar_asientos(core, "ana", %{ventana: -1}, nil)

      assert {:error, :asientos_invalidos, ^core} =
               Core.comprar_asientos(core, "ana", %{ventana: 1.5}, nil)

      assert {:error, :asientos_invalidos, ^core} =
               Core.comprar_asientos(core, "ana", %{ventana: "2"}, nil)

      assert {:error, :tipo_asiento_invalido, ^core} =
               Core.comprar_asientos(core, "ana", %{business: 1}, nil)

      assert {:error, :tipo_asiento_invalido, ^core} =
               Core.comprar_asientos(core, "ana", "cualquiera", nil)

      assert {:error, :asientos_invalidos, ^core} = Core.comprar_asientos(core, "ana", [], nil)

      assert {:error, :asientos_invalidos, ^core} =
               Core.comprar_asientos(core, "ana", ["ventana"], nil)

      assert {:error, :asientos_invalidos, ^core} =
               Core.comprar_asientos(core, "ana", [%{tipo_asiento: :ventana, cantidad: "2"}], nil)
    end

    test "la idempotencia compara la selección completa", %{core: core} do
      {:ok, compra, core} = Core.comprar_asientos(core, "ana", %{ventana: 1, pasillo: 1}, "k1")

      # Mismo pedido, con las claves como texto: es un reintento
      assert {:ok, ^compra, ^core} =
               Core.comprar_asientos(core, "ana", %{"pasillo" => 1, "ventana" => 1}, "k1")

      # Misma key con otra selección: conflicto
      assert {:error, :idempotency_key_en_conflicto, ^core} =
               Core.comprar_asientos(core, "ana", %{ventana: 1, pasillo: 2}, "k1")

      assert core.disponibles == %{ventana: 1, pasillo: 2, entre_asientos: 1}
    end
  end

  describe "comprar_asientos/5 con tipo nil (sin preferencia de asiento)" do
    setup do
      # 2 ventana, 3 pasillo, 1 entre_asientos
      %{core: Core.new(%{@default_attrs | id: "V-CUALQ"})}
    end

    test "asigna primero entre_asientos, después pasillo y por último ventana", %{core: core} do
      assert {:ok, compra, core} = Core.comprar_asientos(core, "u1", nil, nil)
      assert compra.asientos == %{entre_asientos: 1}
      assert compra.solicitado == [%{tipo_asiento: nil, cantidad: 1}]

      # Ya no quedan entre_asientos: 4 sin preferencia toman los 3 pasillos y 1 ventana
      assert {:ok, compra, core} =
               Core.comprar_asientos(core, "u2", [%{tipo_asiento: nil, cantidad: 4}], nil)

      assert compra.asientos == %{pasillo: 3, ventana: 1}
      assert core.disponibles == %{ventana: 1, pasillo: 0, entre_asientos: 0}
    end

    test "combina tipos elegidos con asientos sin preferencia", %{core: core} do
      assert {:ok, compra, nuevo_core} =
               Core.comprar_asientos(
                 core,
                 "u1",
                 [
                   %{"tipo_asiento" => "ventana", "cantidad" => 2},
                   %{"tipo_asiento" => nil, "cantidad" => 2}
                 ],
                 nil
               )

      # Las 2 ventanas pedidas, más 1 entre_asientos y 1 pasillo de lo que queda
      assert compra.asientos == %{ventana: 2, entre_asientos: 1, pasillo: 1}

      assert compra.solicitado == [
               %{tipo_asiento: :ventana, cantidad: 2},
               %{tipo_asiento: nil, cantidad: 2}
             ]

      assert nuevo_core.disponibles == %{ventana: 0, pasillo: 2, entre_asientos: 0}
    end

    test "los tipos elegidos tienen prioridad sobre los sin preferencia del mismo pedido" do
      core =
        Core.new(%{@default_attrs | id: "V-PRIO", asientos: %{entre_asientos: 1, pasillo: 1}})

      # El entre_asientos pedido explícitamente no se gasta en el asiento sin preferencia
      assert {:ok, compra, nuevo_core} =
               Core.comprar_asientos(core, "u1", %{:entre_asientos => 1, nil => 1}, nil)

      assert compra.asientos == %{entre_asientos: 1, pasillo: 1}
      assert nuevo_core.estado == :agotado
    end

    test "si no alcanza el cupo total no se compra ninguno", %{core: core} do
      assert {:error, :sin_cupo_del_tipo, ^core} =
               Core.comprar_asientos(core, "u1", [%{tipo_asiento: nil, cantidad: 7}], nil)

      assert {:error, :sin_cupo_del_tipo, ^core} =
               Core.comprar_asientos(core, "u1", %{:ventana => 2, :pasillo => 3, nil => 2}, nil)
    end

    test "permite comprar el último asiento sin importar de qué tipo sea" do
      core = Core.new(%{@default_attrs | id: "V-ULT", asientos: %{ventana: 1}})

      assert {:ok, compra, nuevo_core} = Core.comprar_asiento(core, "u1", nil, nil)
      assert compra.asientos == %{ventana: 1}
      assert nuevo_core.estado == :agotado
    end

    test "el reintento idempotente devuelve la misma asignación aunque el cupo haya cambiado", %{
      core: core
    } do
      {:ok, compra, core} = Core.comprar_asientos(core, "u1", nil, "k1")
      assert compra.asientos == %{entre_asientos: 1}

      # Otro pedido sin preferencia hoy recibiría pasillo; el reintento conserva lo ya comprado
      assert {:ok, ^compra, ^core} =
               Core.comprar_asientos(core, "u1", [%{"tipo_asiento" => nil}], "k1")

      # Misma key pidiendo el tipo que le tocó: es otro pedido
      assert {:error, :idempotency_key_en_conflicto, ^core} =
               Core.comprar_asientos(core, "u1", %{entre_asientos: 1}, "k1")
    end
  end

  describe "expirar/1" do
    test "muta el estado a :expirado de forma pura" do
      core = Core.new(%{@default_attrs | id: "V1", asientos: %{ventana: 2}})
      assert {:ok, expirado} = Core.expirar(core)
      assert expirado.estado == :expirado
    end
  end
end
