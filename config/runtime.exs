import Config

if config_env() != :test do
  port = String.to_integer(System.get_env("PORT") || "4000")
  config :levantar_vuelo, port: port

  # Directorio para WAL de Raft (:ra)
  ra_data_dir = System.get_env("RA_DATA_DIR") || "./data/ra"
  config :ra, data_dir: String.to_charlist(ra_data_dir)

  # Configuración de clustering con libcluster
  cluster_nodes_env = System.get_env("CLUSTER_NODES")

  topologies =
    if cluster_nodes_env do
      hosts =
        cluster_nodes_env
        |> String.split(",", trim: true)
        |> Enum.map(&String.to_atom/1)

      [
        distributed_nodes: [
          strategy: Cluster.Strategy.Epmd,
          config: [
            hosts: hosts
          ]
        ]
      ]
    else
      []
    end

  config :libcluster, topologies: topologies
end
