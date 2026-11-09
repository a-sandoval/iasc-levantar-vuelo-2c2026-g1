#!/usr/bin/env bash
# Prueba de caída de un vuelo: mata una réplica de un vuelo en un servidor en ejecución y
# verifica que el vuelo sigue atendiendo sin perder ventas ni vender de más. Si la réplica
# era la líder, las otras eligen una nueva; la réplica muerta la reinicia el supervisor y se
# pone al día con la líder.
#
# Uso: ./scripts/caida.sh [NODO] [HOST]
#
#   NODO: nombre del nodo del servidor (por defecto levantar_vuelo).
#   HOST: URL del servidor (por defecto http://localhost:4000).
#
# La réplica se mata conectándose al nodo del servidor, así que hay que levantarlo con nombre.
# Con un solo nodo, RAFT_MISMO_NODO=true crea las 3 réplicas de cada vuelo en ese nodo; sin
# eso, el vuelo tiene una sola réplica y, si se la mata, no queda líder que la ponga al día:
#
#   RAFT_MISMO_NODO=true elixir --sname levantar_vuelo -S mix run --no-halt
#
# Contra el clúster Docker (3 nodos) no hace falta: ./scripts/caida.sh nodo1 http://localhost:4001
#
# En Windows, si no hay ningún servidor en el puerto 4000, el script lo levanta así en otra
# ventana. Prueba la caída de una réplica; la caída de un nodo entero la prueba
# scripts/cluster_resiliencia.sh.
#
# Qué recorre:
#   A. Sin carga: compra, mata el vuelo y verifica que vuelve con el mismo cupo y las mismas
#      compras, y que un reintento con la misma idempotency_key devuelve la compra original.
#   B. Bajo carga: un comprador compra sin parar mientras el vuelo se mata varias veces.
#      Los pedidos que encuentran el vuelo caído se reintentan con la misma key. Al final,
#      lo vendido según el servidor tiene que coincidir con lo confirmado al comprador.

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
NODO="levantar_vuelo"
HOST="http://localhost:4000"

for arg in "$@"; do
  case "$arg" in
    http://* | https://*) HOST="$arg" ;;
    -h | --help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) NODO="$arg" ;;
  esac
done

ASIENTOS=500
CAIDAS=3

TOTAL=0
FALLAS=0

verificar() {
  TOTAL=$((TOTAL + 1))
  if [ "$2" = "$3" ]; then
    echo "  OK     $1"
  else
    echo "  FALLA  $1 (esperaba: $2, obtuvo: $3)"
    FALLAS=$((FALLAS + 1))
  fi
}

pedir() {
  local respuesta
  if [ -n "$3" ]; then
    respuesta=$(curl -s -w "\n%{http_code}" -X "$1" "$HOST$2" -H "Content-Type: application/json" -d "$3")
  else
    respuesta=$(curl -s -w "\n%{http_code}" -X "$1" "$HOST$2")
  fi
  CODIGO="${respuesta##*$'\n'}"
  CUERPO="${respuesta%$'\n'*}"
}

texto() { echo "$CUERPO" | grep -o "\"$1\":\"[^\"]*\"" | head -1 | cut -d'"' -f4; }

servidor_responde() {
  [ "$(curl -s -m 2 -o /dev/null -w "%{http_code}" "$HOST/vuelos")" = "200" ]
}

# Espera a que el vuelo vuelva a tener un actor atendiendo y deja su estado en CUERPO
esperar_activo() {
  for _ in $(seq 1 50); do
    pedir GET "/vuelos/$VUELO"
    if echo "$CUERPO" | grep -q '"origen_datos":"memoria_activa"'; then return 0; fi
    sleep 0.1
  done
  return 1
}

# Ventanas disponibles y cantidad de compras registradas según la última consulta del vuelo
cupo() { echo "$CUERPO" | grep -o '"disponibles":{[^}]*}' | grep -o '"ventana":[0-9]*' | cut -d: -f2; }
compras() {
  local res
  res=$(curl -s "$HOST/vuelos/$VUELO/reservas")
  echo "$res" | grep -o '"usuario_id":"[^"]*"' | wc -l | tr -d ' '
}

matar_vuelo() {
  local veces="${1:-1}"
  local intervalo="${2:-0}"
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^$NODO$"; then
    # MSYS_NO_PATHCONV evita que Git Bash convierta /app/bin/... en una ruta de Windows
    MSYS_NO_PATHCONV=1 docker exec "$NODO" /app/bin/levantar_vuelo rpc "for _ <- 1..$veces do case LevantarVuelo.Vuelo.donde_esta(\"$VUELO\") do {:ok, pid} -> Process.exit(pid, :kill); IO.puts(\"MATADO #{inspect(pid)}\"); :error -> IO.puts(\"SIN_PROCESO\"); otro -> IO.puts(\"ERROR: #{inspect(otro)}\") end; if $veces > 1 and $intervalo > 0, do: Process.sleep($intervalo) end" 2>&1
  else
    elixir --sname "caida_cli_$RANDOM" "$RAIZ/scripts/matar_vuelo.exs" "$NODO" "$VUELO" "$@" 2>&1
  fi
}

comprar() {
  pedir POST /reservas "{\"vuelo_id\": \"$VUELO\", \"usuario_id\": \"$1\", \"asientos\": {\"ventana\": $2}, \"idempotency_key\": \"$3\"}"
}

# --- Servidor ---
if ! servidor_responde; then
  case "$(uname -s)" in
    MINGW* | MSYS*)
      if [ "$HOST" = "http://localhost:4000" ]; then
        echo "El servidor no responde en $HOST: levantándolo con nombre '$NODO' en otra ventana ..."
        TMP_SERVIDOR="$(mktemp -d)"
        {
          echo "cd '$RAIZ'"
          echo "RAFT_MISMO_NODO=true elixir --sname '$NODO' -S mix run --no-halt"
        } > "$TMP_SERVIDOR/servidor.sh"
        cmd.exe //c start "Servidor Levantar Vuelo ($NODO)" "$(cygpath -w "$BASH")" "$(cygpath -w "$TMP_SERVIDOR/servidor.sh")"

        for _ in $(seq 1 90); do
          servidor_responde && break
          sleep 1
        done
      fi
      ;;
  esac

  if ! servidor_responde; then
    echo "El servidor no responde en $HOST. Levantarlo con: RAFT_MISMO_NODO=true elixir --sname $NODO -S mix run --no-halt"
    exit 1
  fi
fi

S="$(date +%s)"
NUMERO="CAIDA-$S"
TMP_DIR="$(mktemp -d)"

echo "Prueba de caída contra $HOST (nodo $NODO, vuelo número $NUMERO)"

# ------------------------------------------------------------------------------
echo
echo "=== A. Caída sin carga ==="
pedir POST /vuelos "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$NUMERO\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2030-01-15T14:30\", \"tiempo_oferta_ms\": 300000, \"asientos\": {\"ventana\": $ASIENTOS}}"
verificar "se publica un vuelo con $ASIENTOS ventanas" 201 "$CODIGO"
# El id lo asigna el sistema
VUELO="$(texto id)"

comprar ana 2 "k-ana-$S"
verificar "ana compra 2 ventanas" 200 "$CODIGO"
COMPRA_ANA="$(texto id)"

comprar beto 1 "k-beto-$S"
verificar "beto compra 1 ventana" 200 "$CODIGO"

resultado="$(matar_vuelo)"
if ! echo "$resultado" | grep -q "MATADO"; then
  echo "  FALLA  no se pudo matar el proceso del vuelo: $resultado"
  echo
  echo "El servidor tiene que estar levantado con nombre: RAFT_MISMO_NODO=true elixir --sname $NODO -S mix run --no-halt"
  exit 1
fi
verificar "se mata el proceso del vuelo" "MATADO" "$(echo "$resultado" | grep -o "MATADO" | head -1)"

esperar_activo
verificar "el supervisor levanta un proceso nuevo y el vuelo vuelve a atender" 0 "$?"
verificar "el vuelo conserva el cupo: quedan $((ASIENTOS - 3)) ventanas" "$((ASIENTOS - 3))" "$(cupo)"
verificar "el vuelo conserva las 2 compras registradas" 2 "$(compras)"

comprar ana 2 "k-ana-$S"
verificar "el reintento de ana devuelve su compra original" "200 $COMPRA_ANA" "$CODIGO $(texto id)"

comprar carla 1 "k-carla-$S"
verificar "el vuelo sigue vendiendo: carla compra 1 ventana" 200 "$CODIGO"

pedir GET "/vuelos/$VUELO"
verificar "el cupo refleja solo la compra nueva: quedan $((ASIENTOS - 4)) ventanas" "$((ASIENTOS - 4))" "$(cupo)"

# ------------------------------------------------------------------------------
echo
echo "=== B. Caídas bajo carga ($CAIDAS caídas mientras un comprador compra sin parar) ==="

# Compra de a un asiento hasta que aparece el archivo "fin". Si el vuelo no responde
# (503), reintenta el mismo pedido con la misma idempotency_key.
comprador_continuo() {
  local i=1 confirmadas=0 caidas=0 inexistentes=0 otros=0 codigo
  while [ ! -f "$TMP_DIR/fin" ]; do
    codigo=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$HOST/reservas" \
      -H "Content-Type: application/json" \
      -d "{\"vuelo_id\": \"$VUELO\", \"usuario_id\": \"caro\", \"asientos\": {\"ventana\": 1}, \"idempotency_key\": \"k-caro-$S-$i\"}")

    case "$codigo" in
      200) confirmadas=$((confirmadas + 1)); i=$((i + 1)) ;;
      503) caidas=$((caidas + 1)); sleep 0.05 ;;
      404) inexistentes=$((inexistentes + 1)); sleep 0.05 ;;
      *) otros=$((otros + 1)); i=$((i + 1)) ;;
    esac
  done
  echo "$confirmadas $caidas $inexistentes $otros" > "$TMP_DIR/comprador"
}

comprador_continuo &
sleep 1

echo "  ...    matando el proceso del vuelo $CAIDAS veces"
resultado="$(matar_vuelo "$CAIDAS" 1000)"
verificar "se mata el proceso $CAIDAS veces" "$CAIDAS" "$(echo "$resultado" | grep -c "MATADO")"

sleep 1
touch "$TMP_DIR/fin"
wait

read -r confirmadas caidas inexistentes otros < "$TMP_DIR/comprador"
echo "  ...    caro confirmó $confirmadas compras; $caidas pedidos encontraron el vuelo caído y se reintentaron"

esperar_activo
verificar "el vuelo sigue activo después de las caídas" 0 "$?"
verificar "lo vendido según el servidor coincide con lo confirmado a los compradores" "$((4 + confirmadas))" "$((ASIENTOS - $(cupo)))"
verificar "ningún pedido recibió 'vuelo inexistente' durante un reinicio" 0 "$inexistentes"
verificar "ningún pedido recibió una respuesta inesperada" 0 "$otros"

rm -rf "$TMP_DIR"

# ------------------------------------------------------------------------------
echo
echo "=== Resultado ==="
if [ "$FALLAS" -eq 0 ]; then
  echo "OK: pasaron las $TOTAL verificaciones"
else
  echo "ERROR: fallaron $FALLAS de $TOTAL verificaciones"
  exit 1
fi
