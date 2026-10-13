# Mata el proceso (actor) de un vuelo en un servidor en ejecución, conectándose a su nodo.
# Lo usa scripts/caida.sh; también se puede ejecutar a mano.
#
# Uso: elixir --sname cliente scripts/matar_vuelo.exs NODO VUELO_ID [VECES] [INTERVALO_MS]
#
#   NODO: nombre del nodo del servidor. Si no incluye "@host", se asume esta misma máquina.
#   VECES: cuántas veces matarlo (por defecto 1), esperando INTERVALO_MS entre una y otra.
#
# El servidor tiene que haberse levantado con nombre, por ejemplo:
#   elixir --sname levantar_vuelo -S mix run --no-halt

{nodo, vuelo_id, veces, intervalo_ms} =
  case System.argv() do
    [nodo, vuelo_id] -> {nodo, vuelo_id, 1, 0}
    [nodo, vuelo_id, veces] -> {nodo, vuelo_id, String.to_integer(veces), 1000}
    [nodo, vuelo_id, veces, intervalo] -> {nodo, vuelo_id, String.to_integer(veces), String.to_integer(intervalo)}
    _ -> raise "Uso: elixir --sname cliente scripts/matar_vuelo.exs NODO VUELO_ID [VECES] [INTERVALO_MS]"
  end

nodo =
  if String.contains?(nodo, "@") do
    String.to_atom(nodo)
  else
    [_nombre, host] = node() |> Atom.to_string() |> String.split("@")
    String.to_atom("#{nodo}@#{host}")
  end

unless Node.connect(nodo) do
  IO.puts("ERROR: no se pudo conectar al nodo #{nodo}")
  System.halt(2)
end

for intento <- 1..veces do
  case :rpc.call(nodo, LevantarVuelo.Vuelo, :donde_esta, [vuelo_id]) do
    {:ok, pid} ->
      :rpc.call(nodo, Process, :exit, [pid, :kill])
      IO.puts("MATADO #{inspect(pid)}")

    :error ->
      IO.puts("SIN_PROCESO")

    otro ->
      IO.puts("ERROR: #{inspect(otro)}")
      System.halt(3)
  end

  if intento < veces, do: Process.sleep(intervalo_ms)
end
