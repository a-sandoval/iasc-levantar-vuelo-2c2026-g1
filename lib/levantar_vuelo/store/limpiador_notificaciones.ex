defmodule LevantarVuelo.Store.LimpiadorNotificaciones do
  @moduledoc """
  Proceso que ejecuta periódicamente el Garbage Collection de notificaciones.

  Cada `:limpieza_notificaciones_intervalo_ms` elimina las notificaciones vencidas y sus marcas
  de leída llamando a `Notificaciones.limpiar_vencidas/1`. Es un proceso aparte de `LocalStore`
  para que una falla en la limpieza no afecte al dueño de las tablas.
  """

  use GenServer

  alias LevantarVuelo.Store.Notificaciones

  @intervalo_por_defecto_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    intervalo =
      Application.get_env(:levantar_vuelo, :limpieza_notificaciones_intervalo_ms, @intervalo_por_defecto_ms)

    programar(intervalo)
    {:ok, %{intervalo: intervalo}}
  end

  @impl true
  def handle_info(:limpiar, state) do
    Notificaciones.limpiar_vencidas()
    programar(state.intervalo)
    {:noreply, state}
  end

  defp programar(intervalo), do: Process.send_after(self(), :limpiar, intervalo)
end
