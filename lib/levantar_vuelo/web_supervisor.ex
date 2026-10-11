defmodule LevantarVuelo.WebSupervisor do
  @moduledoc """
  Supervisor de la capa web y perimetral (Web Supervisor).

  Aísla el radio de falla de conexiones externas y ruteo de streaming:
  - LevantarVuelo.SseRegistry (Registry de sockets y conexiones SSE)
  - LevantarVuelo.Web.SseDispatcher (Consumidor de :pg y despachador local)
  - Bandit (Servidor HTTP/SSE)
  """

  use Supervisor

  def start_link(init_arg \\ []) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    port = Application.get_env(:levantar_vuelo, :port, 4000)
    start_server? = Application.get_env(:levantar_vuelo, :start_server, true)

    base_children = [
      {Registry, keys: :duplicate, name: LevantarVuelo.SseRegistry},
      LevantarVuelo.Web.SseDispatcher
    ]

    server_children =
      if start_server? do
        [{Bandit, plug: LevantarVuelo.Web.Router, port: port}]
      else
        []
      end

    Supervisor.init(base_children ++ server_children, strategy: :one_for_one)
  end
end
