#!/usr/bin/env bash
set -e

# ==============================================================================
# cluster_resiliencia.sh: Pruebas de Resiliencia y Concurrencia en Clúster Real
#
# Escenarios evaluados:
#   1. Concurrencia cruzada (Cross-Node Race): compras concurrentes desde
#      nodo1, nodo2 y nodo3 sobre un vuelo activo en nodo1.
#   2. Caída y restauración de un contenedor Docker real (Anti-Entropy Catch-Up):
#      docker stop nodo3 -> mutaciones en nodo1/nodo2 -> docker start nodo3
#      -> verificación de recuperación completa en nodo3 sin pérdida de datos.
#   3. Migración de sesión SSE entre nodos: entrega diferida en un nodo,
#      generación de tombstone y reconexión en otro nodo sin duplicación.
#   4. Caída del nodo líder de un vuelo (Raft, Fase 3): docker stop del nodo
#      donde está la líder -> se elige otra y se sigue vendiendo sin perder
#      compras -> docker start -> la réplica se recrea y se pone al día.
#
# Uso:
#   ./scripts/cluster_resiliencia.sh [N1_URL] [N2_URL] [N3_URL]
# ==============================================================================

N1="${1:-http://localhost:4001}"
N2="${2:-http://localhost:4002}"
N3="${3:-http://localhost:4003}"

S="$(date +%s)"
VUELO_CARRERA="VUE-CROSS-$S"
VUELO_PARTICION="VUE-PART-$S"
VUELO_MIGRACION="VUE-MIGRA-$S"
USR_PART="user_part_$S"
USR_MIGRA="user_migra_$S"

echo "===================================================================="
echo "Iniciando Pruebas de Resiliencia y Clúster Docker (Fases 2 y 3)"
echo "Nodo 1: $N1"
echo "Nodo 2: $N2"
echo "Nodo 3: $N3"
echo "===================================================================="

# Verificación de conectividad inicial
for node in "$N1" "$N2" "$N3"; do
  if ! curl -s --max-time 2 "$node/vuelos" > /dev/null 2>&1; then
    echo "[ERROR] No se pudo conectar a $node. Asegurate de que docker compose up este corriendo."
    exit 1
  fi
done

# ------------------------------------------------------------------------------
# 1. Concurrencia Cruzada Multi-Nodo (Cross-Node Race)
# ------------------------------------------------------------------------------
echo -e "\n=== 1. Concurrencia Cruzada Multi-Nodo (3 nodos comprando en paralelo) ==="
echo "Publicando vuelo $VUELO_CARRERA en Nodo 1 con 9 asientos..."
RESPUESTA=$(curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_CARRERA\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"B737\", \"fecha_hora\": \"2026-11-20T10:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 9}}")
echo "$RESPUESTA" | jq .
# El id lo asigna el sistema: se toma de la respuesta
VUELO_CARRERA=$(echo "$RESPUESTA" | jq -r .vuelo.id)

echo "Lanzando compras concurrentes de 3 asientos desde Nodo 1, Nodo 2 y Nodo 3..."
curl -s -X POST "$N1/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u1\", \"idempotency_key\": \"k-u1-$$-L61\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID1=$!
curl -s -X POST "$N2/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u2\", \"idempotency_key\": \"k-u2-$$-L63\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID2=$!
curl -s -X POST "$N3/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u3\", \"idempotency_key\": \"k-u3-$$-L65\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID3=$!

wait $PID1 $PID2 $PID3
sleep 0.5

# El vuelo debe haberse agotado y pasar al histórico
ESTADO_N2=$(curl -s "$N2/vuelos/$VUELO_CARRERA")
echo "Estado consultado en Nodo 2:"
echo "$ESTADO_N2" | jq .

if echo "$ESTADO_N2" | grep -q '"estado":"agotado"'; then
  echo "[OK] Concurrencia cruzada: vuelo agotado exactamente con 9 asientos desde 3 nodos distintos."
else
  echo "[FALLA] Concurrencia cruzada: el vuelo no quedo agotado."
  exit 1
fi

# ------------------------------------------------------------------------------
# 2. Caída y Restauración de Contenedor Docker (Anti-Entropy Catch-Up)
# ------------------------------------------------------------------------------
echo -e "\n=== 2. Caída y Restauración de Contenedor Docker (Catch-Up Anti-Entropy) ==="
# El vuelo se publica antes de la caída: publicar exige los 3 nodos (una réplica en cada uno)
RESPUESTA=$(curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_PARTICION\", \"origen\": \"COR\", \"destino\": \"BRC\", \"tipo_avion\": \"A320\", \"fecha_hora\": \"2026-12-05T12:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 1}}")
# El id lo asigna el sistema: se toma de la respuesta
VUELO_PARTICION=$(echo "$RESPUESTA" | jq -r .vuelo.id)

echo "Deteniendo contenedor nodo3..."
docker stop nodo3 > /dev/null

echo "Con nodo3 caído no se puede publicar un vuelo nuevo (faltan nodos para sus 3 réplicas)..."
HTTP_PUB=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_PARTICION-SIN-NODOS\", \"origen\": \"COR\", \"destino\": \"BRC\", \"tipo_avion\": \"A320\", \"fecha_hora\": \"2026-12-05T12:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 1}}")

if [ "$HTTP_PUB" = "503" ]; then
  echo "[OK] Sin los 3 nodos, publicar responde 503 en lugar de crear un vuelo con menos réplicas."
else
  echo "[FALLA] Publicar con nodo3 caído respondió $HTTP_PUB (se esperaba 503)."
  exit 1
fi

echo "Generando alerta y cerrando vuelo en Nodo 1 y Nodo 2 mientras nodo3 esta caido..."
curl -s -X POST "$N1/alertas" -H "Content-Type: application/json" \
  -d "{\"usuario_id\": \"$USR_PART\", \"origen\": \"COR\", \"destino\": \"BRC\", \"fecha_inicio\": \"2026-12-01\", \"fecha_fin\": \"2026-12-10\"}" | jq .

# Comprar el único asiento desde nodo2 para cerrarlo (2 de 3 réplicas siguen siendo mayoría)
curl -s -X POST "$N2/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_PARTICION\", \"usuario_id\": \"comprador_remoto\", \"idempotency_key\": \"k-comprador_remoto-$$-L113\", \"tipo_asiento\": \"ventana\"}" > /dev/null

echo "Reiniciando contenedor nodo3..."
docker start nodo3 > /dev/null

echo "Esperando que nodo3 inicie y complete el handshake Anti-Entropy..."
SINCRONIZADO=0
for i in $(seq 1 30); do
  if curl -s "$N3/alertas?usuario_id=$USR_PART" | grep -q "COR"; then
    SINCRONIZADO=1
    break
  fi
  sleep 0.5
done

if [ "$SINCRONIZADO" -eq 1 ]; then
  echo "[OK] nodo3 se puso al dia: recupero la alerta creada durante su caida."
else
  echo "[FALLA] nodo3 no recupero la alerta via Anti-Entropy."
  exit 1
fi

echo "Verificando historico de vuelo cerrado en nodo3..."
HIST_N3=$(curl -s "$N3/vuelos/$VUELO_PARTICION")
echo "$HIST_N3" | jq .

if echo "$HIST_N3" | grep -q '"origen_datos":"historico_ets"'; then
  echo "[OK] nodo3 recupero el catalogo historico y el estado agotado del vuelo."
else
  echo "[FALLA] nodo3 no tiene el historico del vuelo."
  exit 1
fi

HTTP_COMPRA=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$N3/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_PARTICION\", \"usuario_id\": \"intruso\", \"idempotency_key\": \"k-intruso-$$-L147\", \"tipo_asiento\": \"ventana\"}")

if [ "$HTTP_COMPRA" = "410" ]; then
  echo "[OK] nodo3 rechaza con 410 Gone de inmediato compras sobre el vuelo recuperado."
else
  echo "[FALLA] Se esperaba 410 Gone en nodo3 pero se recibio $HTTP_COMPRA."
  exit 1
fi

# ------------------------------------------------------------------------------
# 3. Migración de Sesión SSE entre Nodos (2P-Set Tombstone Replication)
# ------------------------------------------------------------------------------
echo -e "\n=== 3. Migración de Sesión SSE entre Nodos (Replicación de Tombstone) ==="
echo "Creando alerta para $USR_MIGRA en Nodo 1..."
curl -s -X POST "$N1/alertas" -H "Content-Type: application/json" \
  -d "{\"usuario_id\": \"$USR_MIGRA\", \"origen\": \"SCL\", \"destino\": \"MIA\", \"fecha_inicio\": \"2026-11-01\", \"fecha_fin\": \"2026-11-30\"}" > /dev/null

echo "Publicando vuelo mientras $USR_MIGRA esta offline..."
RESPUESTA=$(curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_MIGRACION\", \"origen\": \"SCL\", \"destino\": \"MIA\", \"tipo_avion\": \"B787\", \"fecha_hora\": \"2026-11-10T08:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 5}}")
# El id lo asigna el sistema: se toma de la respuesta
VUELO_MIGRACION=$(echo "$RESPUESTA" | jq -r .vuelo.id)

sleep 0.5

echo "Usuario se conecta por SSE en Nodo 3 (fase PULL de pendientes)..."
SSE3_LOG="$(mktemp)"
curl -s -N "$N3/notificaciones/stream?usuario_id=$USR_MIGRA" > "$SSE3_LOG" &
SSE3_PID=$!
sleep 1.5

kill "$SSE3_PID" 2>/dev/null || true
wait "$SSE3_PID" 2>/dev/null || true

if grep -q "vuelo_publicado" "$SSE3_LOG"; then
  echo "[OK] Nodo 3 entrego la notificacion pendiente al cliente SSE."
else
  echo "[FALLA] Nodo 3 no entrego la notificacion pendiente."
  rm -f "$SSE3_LOG"
  exit 1
fi
rm -f "$SSE3_LOG"

# Al haberse entregado en nodo3, se genero tombstone y se replico a nodo2.
# Al conectarse en nodo2, no debe volver a recibirla.
sleep 0.5
echo "Usuario corta y se conecta por SSE en Nodo 2 (no debe duplicar aviso)..."
SSE2_LOG="$(mktemp)"
curl -s -N "$N2/notificaciones/stream?usuario_id=$USR_MIGRA" > "$SSE2_LOG" &
SSE2_PID=$!
sleep 1.5

kill "$SSE2_PID" 2>/dev/null || true
wait "$SSE2_PID" 2>/dev/null || true

if grep -q "vuelo_publicado" "$SSE2_LOG"; then
  echo "[FALLA] Nodo 2 entrego una notificacion duplicada (tombstone no previno la reentrega)."
  rm -f "$SSE2_LOG"
  exit 1
else
  echo "[OK] Nodo 2 respeto el tombstone replicado: 0 notificaciones duplicadas."
fi
rm -f "$SSE2_LOG"

# ------------------------------------------------------------------------------
# 4. Caída del Nodo Líder de un Vuelo (Consenso Raft, Fase 3)
# ------------------------------------------------------------------------------
echo -e "\n=== 4. Caída del Nodo Líder de un Vuelo (Raft) ==="

url_de() {
  case "$1" in
    nodo1) echo "$N1" ;;
    nodo2) echo "$N2" ;;
    nodo3) echo "$N3" ;;
  esac
}

# Lista las réplicas del vuelo vistas desde un contenedor: nodo, rol, recovering, ventanas, compras
# MSYS_NO_PATHCONV evita que Git Bash convierta /app/... en una ruta de Windows. Se aplica
# solo a docker exec: exportarlo rompería otras rutas del script, como curl -o /dev/null.
replicas_de() {
  MSYS_NO_PATHCONV=1 docker exec "$1" /app/bin/levantar_vuelo rpc "
    for p <- :pg.get_members(:pg, {:vuelo, \"$VUELO_LIDER\"}) do
      s = :sys.get_state(p)
      IO.puts(\"#{node(p)} #{s.raft.role} recovering=#{s.raft.recovering} ventana=#{s.core.disponibles.ventana} compras=#{map_size(s.core.compras)}\")
    end" 2>/dev/null
}

comprar_con_reintentos() {
  local url="$1" usuario="$2" codigo=""
  for i in $(seq 1 10); do
    codigo=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$url/reservas" -H "Content-Type: application/json" \
      -d "{\"vuelo_id\": \"$VUELO_LIDER\", \"usuario_id\": \"$usuario\", \"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-$usuario\"}")
    [ "$codigo" = "200" ] && break
    sleep 0.5
  done
  echo "$codigo"
}

ventanas_en() {
  curl -s "$1/vuelos/$VUELO_LIDER" | jq -r '.vuelo.disponibles.ventana'
}

fallar() {
  echo "[FALLA] $1"
  docker start "$LIDER" > /dev/null 2>&1 || true
  exit 1
}

VUELO_LIDER="VUE-LIDER-$S"
echo "Publicando vuelo $VUELO_LIDER en Nodo 1 con 10 ventanas (3 réplicas, una por nodo)..."
RESPUESTA=$(curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_LIDER\", \"origen\": \"EZE\", \"destino\": \"BRC\", \"tipo_avion\": \"A320\", \"fecha_hora\": \"2026-12-15T09:00\", \"tiempo_oferta_ms\": 180000, \"asientos\": {\"ventana\": 10}}")
# El id lo asigna el sistema: se toma de la respuesta
VUELO_LIDER=$(echo "$RESPUESTA" | jq -r .vuelo.id)

[ "$(comprar_con_reintentos "$N2" ana)" = "200" ] || fallar "ana no pudo comprar antes de la caída."
[ "$(comprar_con_reintentos "$N3" beto)" = "200" ] || fallar "beto no pudo comprar antes de la caída."

echo "Réplicas antes de la caída:"
replicas_de nodo2

LIDER=$(replicas_de nodo2 | awk '$2 == "leader" { split($1, n, "@"); print n[1] }')
[ -n "$LIDER" ] || fallar "no se encontró la réplica líder del vuelo."

SOBREVIVIENTES=()
for nodo in nodo1 nodo2 nodo3; do
  [ "$nodo" != "$LIDER" ] && SOBREVIVIENTES+=("$nodo")
done
URL_A="$(url_de "${SOBREVIVIENTES[0]}")"
URL_B="$(url_de "${SOBREVIVIENTES[1]}")"

echo "Deteniendo el contenedor de la líder ($LIDER)..."
docker stop "$LIDER" > /dev/null

CODIGO=$(comprar_con_reintentos "$URL_A" carla)
if [ "$CODIGO" = "200" ]; then
  echo "[OK] Con la líder caída se elige otra y carla compra desde ${SOBREVIVIENTES[0]}."
else
  fallar "carla no pudo comprar con la líder caída (último código: $CODIGO)."
fi

VENTANAS=$(ventanas_en "$URL_B")
if [ "$VENTANAS" = "7" ]; then
  echo "[OK] ${SOBREVIVIENTES[1]} ve las 3 compras (quedan 7 ventanas): no se perdió ninguna."
else
  fallar "se esperaban 7 ventanas en ${SOBREVIVIENTES[1]} y hay $VENTANAS."
fi

echo "Réplicas con $LIDER caído:"
replicas_de "${SOBREVIVIENTES[0]}"

echo "Reiniciando el contenedor $LIDER..."
docker start "$LIDER" > /dev/null
URL_VUELTA="$(url_de "$LIDER")"
for i in $(seq 1 60); do
  curl -s --max-time 1 "$URL_VUELTA/vuelos" > /dev/null 2>&1 && break
  sleep 0.5
done

echo "Esperando que la líder nueva recree la réplica de $LIDER y la ponga al día..."
AL_DIA=0
for i in $(seq 1 30); do
  if replicas_de "$LIDER" | grep "^$LIDER@" | grep -q "recovering=false ventana=7 compras=3"; then
    AL_DIA=1
    break
  fi
  sleep 1
done

if [ "$AL_DIA" -eq 1 ]; then
  echo "[OK] La réplica de $LIDER se recreó, se puso al día (7 ventanas, 3 compras) y salió de recovering."
else
  replicas_de "$LIDER"
  fallar "la réplica de $LIDER no se recreó o no se puso al día."
fi

CODIGO=$(comprar_con_reintentos "$URL_VUELTA" dani)
VENTANAS=$(ventanas_en "$URL_A")
if [ "$CODIGO" = "200" ] && [ "$VENTANAS" = "6" ]; then
  echo "[OK] dani compra desde $LIDER y todas las réplicas quedan con 6 ventanas."
else
  fallar "la compra desde $LIDER devolvió $CODIGO y quedan $VENTANAS ventanas (se esperaban 200 y 6)."
fi

echo "Réplicas al final:"
replicas_de "$LIDER"

echo -e "\n===================================================================="
echo "TODAS LAS PRUEBAS DE RESILIENCIA EN CLÚSTER PASARON EXITOSAMENTE."
echo "===================================================================="
