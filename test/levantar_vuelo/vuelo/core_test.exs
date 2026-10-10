defmodule LevantarVuelo.Vuelo.CoreTest do
  use ExUnit.Case, async: true

  alias LevantarVuelo.Vuelo.Core

  describe "new/1 (Determinismo estricto)" do
    test "construye el struct con los atributos provistos de forma determinista" do
      core = Core.new(%{id: "AR-100", origen: "EZE", destino: "MAD", asientos: %{ventana: 2, pasillo: 3, medio: 1}})

      assert core.id == "AR-100"
      assert core.origen == "EZE"
      assert core.destino == "MAD"
      assert core.disponibles == %{ventana: 2, pasillo: 3, medio: 1}
      assert core.estado == :activo
      assert Core.total_asientos(core) == 6
    end

    test "falla si no se provee :id (elimina generación de IDs aleatorios impuros)" do
      assert_raise ArgumentError, ~r/Se requiere :id/, fn ->
        Core.new(%{origen: "EZE", destino: "MAD"})
      end
    end

    test "si los asientos suman 0, arranca en estado :agotado" do
      core = Core.new(%{id: "AR-000", origen: "EZE", destino: "COR", asientos: %{ventana: 0, pasillo: 0, medio: 0}})
      assert core.estado == :agotado
      assert Core.total_asientos(core) == 0
    end
  end

  describe "comprar_asiento/5 (Determinismo con metadata inyectada)" do
    test "descuenta atómicamente e incorpora el timestamp y compra_id provistos en metadata" do
      core = Core.new(%{id: "V1", origen: "EZE", destino: "MIA", asientos: %{ventana: 1, pasillo: 2, medio: 0}})
      metadata = %{compra_id: "compra-fija-123", timestamp: 1700000000}

      assert {:ok, compra, nuevo_core} = Core.comprar_asiento(core, "user1", :ventana, "idem-1", metadata)
      assert compra.id == "compra-fija-123"
      assert compra.timestamp == 1700000000
      assert compra.tipo_asiento == :ventana
      assert compra.usuario_id == "user1"
      assert nuevo_core.disponibles == %{ventana: 0, pasillo: 2, medio: 0}
      assert nuevo_core.estado == :activo
    end

    test "rechaza compra cuando no hay cupo del tipo solicitado" do
      core = Core.new(%{id: "V1", origen: "EZE", destino: "MIA", asientos: %{ventana: 0, pasillo: 2, medio: 0}})

      assert {:error, :sin_cupo_del_tipo, ^core} = Core.comprar_asiento(core, "user1", :ventana, "idem-1")
      assert core.disponibles.pasillo == 2
    end

    test "muta atómicamente a :agotado al comprar el último asiento del vuelo" do
      core = Core.new(%{id: "V1", origen: "EZE", destino: "MIA", asientos: %{ventana: 1, pasillo: 0, medio: 0}})

      assert {:ok, _compra, nuevo_core} = Core.comprar_asiento(core, "user1", :ventana, "idem-1")
      assert nuevo_core.disponibles == %{ventana: 0, pasillo: 0, medio: 0}
      assert nuevo_core.estado == :agotado
    end

    test "idempotencia transaccional: reintentar con la misma key devuelve el resultado previo sin decrementar stock" do
      core = Core.new(%{id: "V1", origen: "EZE", destino: "MIA", asientos: %{ventana: 2, pasillo: 1, medio: 0}})

      {:ok, compra1, core_despues_1} = Core.comprar_asiento(core, "user1", :ventana, "idem-key-abc")
      assert core_despues_1.disponibles.ventana == 1

      # Reintento idéntico
      assert {:ok, compra2, core_despues_2} = Core.comprar_asiento(core_despues_1, "user1", :ventana, "idem-key-abc")
      assert compra2.id == compra1.id
      assert core_despues_2.disponibles.ventana == 1
    end

    test "rechaza compras si el vuelo ya está agotado o expirado" do
      core_agotado = Core.new(%{id: "V1", origen: "EZE", destino: "MIA", asientos: %{ventana: 0, pasillo: 0, medio: 0}})
      assert {:error, :vuelo_agotado, _} = Core.comprar_asiento(core_agotado, "user1", :ventana, "k1")

      {:ok, core_expirado} = Core.expirar(Core.new(%{id: "V2", origen: "EZE", destino: "MIA", asientos: %{ventana: 5}}))
      assert {:error, :vuelo_expirado, _} = Core.comprar_asiento(core_expirado, "user1", :ventana, "k2")
    end
  end

  describe "expirar/1" do
    test "muta el estado a :expirado de forma pura" do
      core = Core.new(%{id: "V1", origen: "EZE", destino: "MIA", asientos: %{ventana: 2}})
      assert {:ok, expirado} = Core.expirar(core)
      assert expirado.estado == :expirado
    end
  end
end
