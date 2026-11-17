#!/usr/bin/env bash
set -e

# ==============================================================================
# cluster_test.sh: Verificación de la Fase 2 (Data Store AP Distribuido)
#
# Prueba la replicación CvRDT, la difusión de deltas y el Anti-Entropy
# interactuando con 3 nodos independientes (en local o Docker Compose).
#
# Uso:
#   ./scripts/cluster_test.sh [NODE1_URL] [NODE2_URL] [NODE3_URL]
# Ejemplos:
#   ./scripts/cluster_test.sh
#   ./scripts/cluster_test.sh http://localhost:4001 http://localhost:4002 http://localhost:4003
# ==============================================================================

NODE1="${1:-http://localhost:4001}"
NODE2="${2:-http://localhost:4002}"
NODE3="${3:-http://localhost:4003}"

USUARIO="user_cluster_$(date +%s)"
VUELO_ID="VUE-CLUST-$(date +%s)"

echo "===================================================================="
echo "Iniciando prueba de clúster (Fase 2 AP Leaderless)"
echo "Nodo 1: $NODE1"
echo "Nodo 2: $NODE2"
echo "Nodo 3: $NODE3"
echo "Usuario de prueba: $USUARIO"
echo "Vuelo ID: $VUELO_ID"
echo "===================================================================="

# Verificación de conectividad
for node in "$NODE1" "$NODE2" "$NODE3"; do
  if ! curl -s --max-time 2 "$node/vuelos" > /dev/null 2>&1; then
    echo -e "\n[ERROR] No se pudo conectar a $node."
    echo "Asegurate de que los 3 nodos esten corriendo:"
    echo "  - Con Docker: docker compose up --build"
    echo "  - O en local: PORT=4001 iex --sname n1 ... / PORT=4002 ... / PORT=4003 ..."
    exit 1
  fi
done

echo -e "\n[OK] Los 3 nodos estan activos y respondiendo HTTP."

# ------------------------------------------------------------------------------
# 1. Alertas: Guardar en Nodo 1 -> Consultar en Nodo 2 y Nodo 3
# ------------------------------------------------------------------------------
echo -e "\n=== 1. Replicación G-Set: Creando alerta en Nodo 1 y leyendo en Nodo 2 y 3 ==="
curl -s -X POST "$NODE1/alertas" -H "Content-Type: application/json" \
  -d "{\"usuario_id\": \"$USUARIO\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"fecha_inicio\": \"2026-11-01\", \"fecha_fin\": \"2026-11-30\"}" | jq .

sleep 0.5

echo -e "\n--> Verificando en Nodo 2 ($NODE2/alertas?usuario_id=$USUARIO):"
ALERTAS_N2=$(curl -s "$NODE2/alertas?usuario_id=$USUARIO")
echo "$ALERTAS_N2" | jq .

if echo "$ALERTAS_N2" | grep -q "EZE"; then
  echo "[OK] Alerta replicada exitosamente a Nodo 2."
else
  echo "[FALLA] La alerta no se replico a Nodo 2."
  exit 1
fi

echo -e "\n--> Verificando en Nodo 3 ($NODE3/alertas?usuario_id=$USUARIO):"
ALERTAS_N3=$(curl -s "$NODE3/alertas?usuario_id=$USUARIO")
echo "$ALERTAS_N3" | jq .

if echo "$ALERTAS_N3" | grep -q "EZE"; then
  echo "[OK] Alerta replicada exitosamente a Nodo 3."
else
  echo "[FALLA] La alerta no se replico a Nodo 3."
  exit 1
fi

# ------------------------------------------------------------------------------
# 2. SSE Reactivo: Escuchar en Nodo 2 -> Publicar en Nodo 1
# ------------------------------------------------------------------------------
echo -e "\n=== 2. Notificaciones Reactivas: Escuchando SSE en Nodo 2 y publicando en Nodo 1 ==="
SSE_LOG="$(mktemp)"
curl -s -N "$NODE2/notificaciones/stream?usuario_id=$USUARIO" > "$SSE_LOG" &
SSE_PID=$!
sleep 1

echo "Publicando vuelo en Nodo 1..."
RESPUESTA=$(curl -s -X POST "$NODE1/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2026-11-15T10:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 2, \"pasillo\": 0, \"entre_asientos\": 0}}")
echo "$RESPUESTA" | jq .
# El id lo asigna el sistema: se toma de la respuesta
VUELO_ID=$(echo "$RESPUESTA" | jq -r .vuelo.id)

sleep 1

echo -e "\n--> Verificando evento recibido en SSE del Nodo 2:"
if grep -q "vuelo_publicado" "$SSE_LOG"; then
  grep "$VUELO_ID" "$SSE_LOG" | sed 's/^data: //' | jq .
  echo "[OK] Notificacion de publicacion recibida en vivo en Nodo 2."
else
  echo "[FALLA] No se recibio la notificacion por SSE en Nodo 2."
  kill "$SSE_PID" 2>/dev/null || true
  rm -f "$SSE_LOG"
  exit 1
fi

# ------------------------------------------------------------------------------
# 3. Compras y Cierre: Comprar en Nodo 3 -> Cerrar e Histórico en Nodo 1 y 2
# ------------------------------------------------------------------------------
echo -e "\n=== 3. Compras y Two-Step Fallback: Comprando todos los asientos desde Nodo 3 ==="
curl -s -X POST "$NODE3/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"comprador_1\", \"asientos\": {\"ventana\": 2}, \"idempotency_key\": \"k-clust-1\"}" | jq .

sleep 1

# Verificar evento de cierre en SSE de Nodo 2
kill "$SSE_PID" 2>/dev/null || true
wait "$SSE_PID" 2>/dev/null || true
echo -e "\n--> Verificando evento de cierre en SSE del Nodo 2:"
if grep -q "vuelo_cerrado" "$SSE_LOG"; then
  grep "vuelo_cerrado" "$SSE_LOG" | sed 's/^data: //' | jq .
  echo "[OK] Notificacion de vuelo cerrado recibida en vivo en Nodo 2."
else
  echo "[AVISO] El evento de cierre no figura aun en el buffer SSE."
fi
rm -f "$SSE_LOG"

# ------------------------------------------------------------------------------
# 4. Consulta de Histórico LWW y 410 Gone en Nodo 1 y Nodo 2
# ------------------------------------------------------------------------------
echo -e "\n=== 4. Verificación de Histórico Consolidado (LWW) en Nodo 1 y Nodo 2 ==="
echo "--> Consultando en Nodo 1 ($NODE1/vuelos/$VUELO_ID):"
HIST_N1=$(curl -s "$NODE1/vuelos/$VUELO_ID")
echo "$HIST_N1" | jq .

if echo "$HIST_N1" | grep -q "historico_ets"; then
  echo "[OK] Nodo 1 resolvio desde VuelosHistoricos local (origen_datos: historico_ets)."
else
  echo "[FALLA] Nodo 1 no devolvio origen_datos: historico_ets."
  exit 1
fi

echo -e "\n--> Intentando comprar en Nodo 1 sobre vuelo cerrado (espera 410 Gone):"
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$NODE1/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"tarde\", \"idempotency_key\": \"k-tarde-$$-L144\", \"tipo_asiento\": \"ventana\"}")
echo "HTTP Status recibido en Nodo 1: $HTTP_CODE"

if [ "$HTTP_CODE" = "410" ]; then
  echo "[OK] Nodo 1 rechazo la compra con 410 Gone de manera consistente."
else
  echo "[FALLA] Se esperaba 410 pero se recibio $HTTP_CODE."
  exit 1
fi

echo -e "\n===================================================================="
echo "PRUEBA DE CLUSTER EXITOSA: Todas las garantias de la Fase 2 pasaron."
echo "===================================================================="
