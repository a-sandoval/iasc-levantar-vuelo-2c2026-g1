import Config

config :libcluster,
  topologies: []

config :levantar_vuelo,
  start_server: false

# Los tests corren en un solo nodo: las N réplicas de cada vuelo se crean en este nodo para
# poder probar caídas de réplicas (regla 10 del plan).
config :levantar_vuelo, :raft, mismo_nodo: true
