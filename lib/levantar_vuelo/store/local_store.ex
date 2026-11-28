defmodule LevantarVuelo.Store.LocalStore do
  @moduledoc """
  Proceso GenServer propietario y guardián del ciclo de vida de las tablas :ets en RAM.

  Garantiza el desacoplamiento entre el ciclo de vida de los procesos y el acceso a datos.
  Las tablas se configuran con `read_concurrency: true` y `write_concurrency: true`
  para permitir accesos paralelos en nanosegundos a través de los Repositorios de Dominio.
  """

  use GenServer

  @tab_historicos :vuelos_historicos
  @tab_alertas :suscripciones_alertas
  @tab_recibidas :notificaciones_recibidas
  @tab_leidas :notificaciones_leidas
  @tab_compras_en_curso :compras_en_curso

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # 1. :vuelos_historicos (set) - Catálogo de vuelos cerrados
    :ets.new(@tab_historicos, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    # 2. :suscripciones_alertas (bag) - G-Set de suscripciones a rutas
    :ets.new(@tab_alertas, [
      :named_table,
      :public,
      :bag,
      read_concurrency: true,
      write_concurrency: true
    ])

    # 3. :notificaciones_recibidas (set) - 2P-Set Conjunto de adición
    :ets.new(@tab_recibidas, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    # 4. :notificaciones_leidas (set) - 2P-Set Conjunto de confirmación (tombstones)
    :ets.new(@tab_leidas, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    # 5. :compras_en_curso (set) - Compras de cada vuelo que este nodo tiene esperando a la
    # líder (control de admisión de LevantarVuelo.Vuelo). Solo local: cada nodo cuenta las suyas.
    :ets.new(@tab_compras_en_curso, [
      :named_table,
      :public,
      :set,
      write_concurrency: true
    ])

    {:ok, %{}}
  end
end
