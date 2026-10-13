defmodule LevantarVuelo.Web.VueloViewTest do
  use ExUnit.Case, async: true

  alias LevantarVuelo.Web.VueloView
  alias LevantarVuelo.Vuelo.Core

  @vuelo_struct %Core{
    id: "VUE-1",
    origen: "EZE",
    destino: "MAD",
    tipo_avion: "Boeing 737",
    fecha_hora: "2026-11-15T14:30",
    tiempo_oferta_ms: 120_000,
    disponibles: %{ventana: 1, pasillo: 1, entre_asientos: 0},
    estado: :activo,
    compras: %{"C1" => %{usuario_id: "u1"}},
    idempotencias: %{"k1" => "C1"}
  }

  @vuelo_map %{
    id: "VUE-2",
    origen: "EZE",
    destino: "MAD",
    estado: :agotado,
    disponibles: %{ventana: 0, pasillo: 0, entre_asientos: 0},
    compras: %{"C2" => %{usuario_id: "u2"}},
    idempotencias: %{"k2" => "C2"}
  }

  describe "VueloView.publico/1" do
    test "elimina compras e idempotencias de un struct" do
      result = VueloView.publico(@vuelo_struct)
      refute Map.has_key?(result, "compras")
      refute Map.has_key?(result, "idempotencias")
    end

    test "elimina compras e idempotencias de un map" do
      result = VueloView.publico(@vuelo_map)
      refute Map.has_key?(result, "compras")
      refute Map.has_key?(result, "idempotencias")
    end

    test "conserva los campos públicos del vuelo" do
      result = VueloView.publico(@vuelo_struct)
      assert result["id"] == "VUE-1"
      assert result["origen"] == "EZE"
      assert result["destino"] == "MAD"
      assert result["estado"] == :activo
      assert result["disponibles"]["ventana"] == 1
    end

    test "serializa todas las claves a strings" do
      result = VueloView.publico(@vuelo_struct)
      assert Enum.all?(Map.keys(result), &is_binary/1)
    end
  end

  describe "VueloView.completo/1" do
    test "incluye compras y elimina solo idempotencias de un struct" do
      result = VueloView.completo(@vuelo_struct)
      assert Map.has_key?(result, "compras")
      refute Map.has_key?(result, "idempotencias")
    end

    test "incluye compras y elimina solo idempotencias de un map" do
      result = VueloView.completo(@vuelo_map)
      assert Map.has_key?(result, "compras")
      refute Map.has_key?(result, "idempotencias")
    end

    test "serializa todas las claves a strings" do
      result = VueloView.completo(@vuelo_struct)
      assert Enum.all?(Map.keys(result), &is_binary/1)
    end
  end
end
