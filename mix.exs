defmodule LevantarVuelo.MixProject do
  use Mix.Project

  def project do
    [
      app: :levantar_vuelo,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: extra_applications(Mix.env()),
      mod: {LevantarVuelo.Application, []}
    ]
  end

  defp extra_applications(:dev), do: [:logger, :runtime_tools, :wx, :observer]
  defp extra_applications(_), do: [:logger, :runtime_tools]

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Red y Clustering
      {:libcluster, "~> 3.5"},

      # Consenso Raft para Hot Path (Vuelos)
      {:ra, "~> 2.15"},

      # Serialización JSON
      {:jason, "~> 1.4"},

      # Capa Web / HTTP / SSE (Bandit + Plug)
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.5"}
    ]
  end
end
