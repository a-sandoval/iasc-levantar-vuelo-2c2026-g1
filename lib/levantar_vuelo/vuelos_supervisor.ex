defmodule LevantarVuelo.VuelosSupervisor do
  @moduledoc """
  DynamicSupervisor dedicado exclusivamente a los procesos del actor `LevantarVuelo.Vuelo`.
  """

  use DynamicSupervisor

  def start_link(init_arg \\ []) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @doc """
  Inicia dinámicamente un nuevo proceso Vuelo bajo supervisión.

  Marca los `attrs` con una `:instancia` única: si el actor falla y el supervisor lo reinicia,
  esa marca le permite recuperar su último estado respaldado en lugar de volver al inicial.
  """
  def iniciar_vuelo(attrs) do
    attrs = Map.put(attrs, :instancia, make_ref())
    DynamicSupervisor.start_child(__MODULE__, {LevantarVuelo.Vuelo, attrs})
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(
      strategy: :one_for_one,
      max_restarts: 100,
      max_seconds: 10
    )
  end
end
