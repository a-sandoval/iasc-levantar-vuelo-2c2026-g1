import Config

if config_env() != :test do
  port = String.to_integer(System.get_env("PORT") || "4000")
  config :levantar_vuelo, port: port

  # Configuración dual de clustering con libcluster
  k8s_service = System.get_env("K8S_HEADLESS_SERVICE")
  k8s_app_name = System.get_env("K8S_APP_NAME") || "levantar_vuelo"
  cluster_nodes_env = System.get_env("CLUSTER_NODES") || System.get_env("CLUSTER_HOSTS")

  topologies =
    cond do
      # 1. Kubernetes con DNS de Headless Service
      k8s_service ->
        [
          k8s_dns: [
            strategy: Cluster.Strategy.Kubernetes.DNS,
            config: [
              service: k8s_service,
              application_name: k8s_app_name,
              polling_interval: 1_000
            ]
          ]
        ]

      # 2. Contenedores Docker / Kubernetes con nombres de nodo explícitos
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

      # 3. Pruebas locales con múltiples terminales iex (--sname o --name)
      Node.alive?() or System.get_env("CLUSTER_LOCAL") in ["true", "1"] ->
        [
          local_epmd: [
            strategy: Cluster.Strategy.LocalEpmd
          ]
        ]

      # 4. Mononodo sin distribución activa
      true ->
        []
    end

  config :libcluster, topologies: topologies

  # Consenso Raft de los vuelos activos (valores por defecto en LevantarVuelo.Vuelo)
  entero_env = fn nombre, defecto ->
    case System.get_env(nombre) do
      nil -> defecto
      valor -> String.to_integer(valor)
    end
  end

  # RAFT_MISMO_NODO=true crea las N réplicas de cada vuelo en este nodo. Sirve para probar
  # caídas de réplicas con un solo nodo (scripts/caida.sh); en producción, cada réplica
  # va a un nodo distinto.
  #
  # Publicar exige RAFT_CLUSTER_SIZE nodos conectados (regla 10 del plan). Sin distribución
  # (`mix run` suelto) no puede haber otro nodo, así que el valor por defecto es 1: cada vuelo
  # tiene una sola réplica y no tolera caídas.
  replicas_por_defecto = if topologies == [], do: 1, else: 3

  config :levantar_vuelo, :raft,
    mismo_nodo: System.get_env("RAFT_MISMO_NODO") in ["true", "1"],
    cluster_size: entero_env.("RAFT_CLUSTER_SIZE", replicas_por_defecto),
    heartbeat_ms: entero_env.("RAFT_HEARTBEAT_MS", 50),
    election_min_ms: entero_env.("RAFT_ELECTION_MIN_MS", 150),
    election_max_ms: entero_env.("RAFT_ELECTION_MAX_MS", 300),
    max_entradas_append: entero_env.("RAFT_MAX_ENTRADAS_APPEND", 64)
end
