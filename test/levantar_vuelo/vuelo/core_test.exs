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
      metadata = %{compra_id: "compra-fija-123", timestamp: 1700000000}

      assert {:ok, compra, nuevo_core} = Core.comprar_asiento(core, "user1", :ventana, "idem-1", metadata)
      assert compra.id == "compra-fija-123"
      assert compra.timestamp == 1700000000
      assert compra.tipo_asiento == :ventana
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

      assert compra.tipo_asiento == :entre_asientos
      assert nuevo_core.disponibles.entre_asientos == 1
    end

    test "rechaza compra cuando no hay cupo del tipo solicitado" do
      attrs = %{@default_attrs | id: "V1", asientos: %{ventana: 0, pasillo: 2, entre_asientos: 0}}
      core = Core.new(attrs)

      assert {:error, :sin_cupo_del_tipo, ^core} = Core.comprar_asiento(core, "user1", :ventana, "idem-1")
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

      {:ok, compra1, core_despues_1} = Core.comprar_asiento(core, "user1", :ventana, "idem-key-abc")
      assert core_despues_1.disponibles.ventana == 1

      # Reintento idéntico
      assert {:ok, compra2, core_despues_2} = Core.comprar_asiento(core_despues_1, "user1", :ventana, "idem-key-abc")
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

      assert {:error, :vuelo_agotado, _} = Core.comprar_asiento(core_agotado, "user1", :ventana, "k1")

      {:ok, core_expirado} =
        Core.expirar(Core.new(%{@default_attrs | id: "V2", asientos: %{ventana: 5}}))

      assert {:error, :vuelo_expirado, _} = Core.comprar_asiento(core_expirado, "user1", :ventana, "k2")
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
