import Config

config :levantar_vuelo,
  port: String.to_integer(System.get_env("PORT") || "4000")

config :libcluster,
  topologies: []

import_config "#{config_env()}.exs"
