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
echo "Iniciando Pruebas de Resiliencia y Clúster Docker (Fase 2)"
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
curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"id\": \"$VUELO_CARRERA\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"B737\", \"fecha_hora\": \"2026-11-20T10:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 9}}" | jq .

echo "Lanzando compras concurrentes de 3 asientos desde Nodo 1, Nodo 2 y Nodo 3..."
curl -s -X POST "$N1/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u1\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID1=$!
curl -s -X POST "$N2/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u2\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID2=$!
curl -s -X POST "$N3/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u3\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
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
echo "Deteniendo contenedor nodo3..."
docker stop nodo3 > /dev/null

echo "Generando alerta y cerrando vuelo en Nodo 1 y Nodo 2 mientras nodo3 esta caido..."
curl -s -X POST "$N1/alertas" -H "Content-Type: application/json" \
  -d "{\"usuario_id\": \"$USR_PART\", \"origen\": \"COR\", \"destino\": \"BRC\", \"fecha_inicio\": \"2026-12-01\", \"fecha_fin\": \"2026-12-10\"}" | jq .

curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"id\": \"$VUELO_PARTICION\", \"origen\": \"COR\", \"destino\": \"BRC\", \"tipo_avion\": \"A320\", \"fecha_hora\": \"2026-12-05T12:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 1}}" > /dev/null

# Comprar el único asiento desde nodo2 para cerrarlo
curl -s -X POST "$N2/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_PARTICION\", \"usuario_id\": \"comprador_remoto\", \"tipo_asiento\": \"ventana\"}" > /dev/null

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
  -d "{\"vuelo_id\": \"$VUELO_PARTICION\", \"usuario_id\": \"intruso\", \"tipo_asiento\": \"ventana\"}")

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
curl -s -X POST "$N1/vuelos" -H "Content-Type: application/json" \
  -d "{\"id\": \"$VUELO_MIGRACION\", \"origen\": \"SCL\", \"destino\": \"MIA\", \"tipo_avion\": \"B787\", \"fecha_hora\": \"2026-11-10T08:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 5}}" > /dev/null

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

echo -e "\n===================================================================="
echo "TODAS LAS PRUEBAS DE RESILIENCIA EN CLÚSTER PASARON EXITOSAMENTE."
echo "===================================================================="
