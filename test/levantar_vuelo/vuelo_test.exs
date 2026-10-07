defmodule LevantarVuelo.VueloTest do
  use ExUnit.Case, async: true

  alias LevantarVuelo.Vuelo

  defp vuelo(asientos) do
    start_supervised!({Vuelo, %{origen: "EZE", destino: "MAD", asientos: asientos}})
  end

  test "arranca con los asientos publicados y sin reservas" do
    estado = Vuelo.estado(vuelo(%{ventana: 1, pasillo: 1}))

    assert estado.origen == "EZE"
    assert estado.destino == "MAD"
    assert estado.disponibles == %{ventana: 1, pasillo: 1, medio: 0}
    assert estado.reservas == %{}
  end

  test "reservar crea una reserva pendiente" do
    vuelo = vuelo(%{ventana: 1})

    assert {:ok, reserva} = Vuelo.reservar(vuelo, "ana")
    assert reserva == %{id: "r1", usuario_id: "ana", estado: :pendiente}
    assert Vuelo.estado(vuelo).reservas == %{"r1" => reserva}
  end

  test "permite reservar más que la capacidad sin descontar asientos" do
    vuelo = vuelo(%{ventana: 1})

    for usuario <- ~w(ana beto caro), do: {:ok, _} = Vuelo.reservar(vuelo, usuario)

    estado = Vuelo.estado(vuelo)
    assert map_size(estado.reservas) == 3
    assert estado.disponibles.ventana == 1
  end

  test "cada vuelo tiene su propio estado" do
    uno = vuelo(%{ventana: 1})
    {:ok, otro} = Vuelo.start_link(%{origen: "EZE", destino: "BCN", asientos: %{medio: 5}})

    {:ok, _} = Vuelo.reservar(uno, "ana")

    assert Vuelo.estado(otro).reservas == %{}
    assert Vuelo.estado(otro).destino == "BCN"
  end

  test "bajo VuelosSupervisor, si el actor se cae se reinicia con los datos iniciales" do
    attrs = %{origen: "EZE", destino: "MAD", asientos: %{ventana: 1}}
    {:ok, pid} = DynamicSupervisor.start_child(LevantarVuelo.VuelosSupervisor, {Vuelo, attrs})
    {:ok, _} = Vuelo.reservar(pid, "ana")

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert [{_, reiniciado, :worker, [Vuelo]}] =
             DynamicSupervisor.which_children(LevantarVuelo.VuelosSupervisor)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(LevantarVuelo.VuelosSupervisor, reiniciado)
    end)

    assert reiniciado != pid
    assert Vuelo.estado(reiniciado).disponibles == %{ventana: 1, pasillo: 0, medio: 0}
    assert Vuelo.estado(reiniciado).reservas == %{}
  end
end
