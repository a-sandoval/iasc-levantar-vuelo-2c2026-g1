defmodule LevantarVuelo.Vuelo do
  @moduledoc """
  Actor de un vuelo publicado. Hay un proceso por vuelo.

  Guarda en memoria los asientos disponibles por tipo y las reservas. Todas
  las operaciones entran como `GenServer.call`, así que se procesan de a una.
  """

  use GenServer

  @tipos [:ventana, :pasillo, :medio]

  defstruct [:origen, :destino, disponibles: %{}, reservas: %{}, proxima_reserva: 1]

  @doc """
  Arranca el actor de un vuelo.

  Espera `:origen`, `:destino` y `:asientos`, un mapa con la cantidad por tipo
  (`:ventana`, `:pasillo`, `:medio`). Los tipos que falten arrancan en 0.
  """
  def start_link(attrs), do: GenServer.start_link(__MODULE__, attrs)

  @doc """
  Estado actual del vuelo: asientos disponibles por tipo y reservas.
  """
  def estado(vuelo), do: GenServer.call(vuelo, :estado)

  @doc """
  Crea una reserva pendiente para el usuario. No descuenta asientos: se puede
  reservar más que la capacidad.
  """
  def reservar(vuelo, usuario_id), do: GenServer.call(vuelo, {:reservar, usuario_id})

  @impl true
  def init(attrs) do
    asientos = Map.get(attrs, :asientos, %{})

    {:ok,
     %__MODULE__{
       origen: attrs[:origen],
       destino: attrs[:destino],
       disponibles: Map.new(@tipos, &{&1, Map.get(asientos, &1, 0)})
     }}
  end

  @impl true
  def handle_call(:estado, _from, vuelo) do
    {:reply, Map.from_struct(vuelo) |> Map.delete(:proxima_reserva), vuelo}
  end

  def handle_call({:reservar, usuario_id}, _from, vuelo) do
    reserva = %{id: "r#{vuelo.proxima_reserva}", usuario_id: usuario_id, estado: :pendiente}

    vuelo = %{
      vuelo
      | reservas: Map.put(vuelo.reservas, reserva.id, reserva),
        proxima_reserva: vuelo.proxima_reserva + 1
    }

    {:reply, {:ok, reserva}, vuelo}
  end
end
