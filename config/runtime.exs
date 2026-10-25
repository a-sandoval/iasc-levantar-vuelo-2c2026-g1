import Config

if config_env() != :test do
  port = String.to_integer(System.get_env("PORT") || "4000")
  config :levantar_vuelo, port: port

  # Configuración dual de clustering con libcluster
  cluster_nodes_env = System.get_env("CLUSTER_NODES") || System.get_env("CLUSTER_HOSTS")

  topologies =
    cond do
      # 1. Contenedores Docker / Kubernetes con nombres de nodo explícitos
      cluster_nodes_env ->
        hosts =
          cluster_nodes_env
          |> String.split(",", trim: true)
          |> Enum.map(&String.to_atom/1)

        [
          distributed_nodes: [
            strategy: Cluster.Strategy.Epmd,
            config: [hosts: hosts]
          ]
        ]

      # 2. Pruebas locales con múltiples terminales iex (--sname o --name)
      Node.alive?() or System.get_env("CLUSTER_LOCAL") in ["true", "1"] ->
        [
          local_epmd: [
            strategy: Cluster.Strategy.LocalEpmd
          ]
        ]

      # 3. Mononodo sin distribución activa
      true ->
        []
    end

  config :libcluster, topologies: topologies
end
