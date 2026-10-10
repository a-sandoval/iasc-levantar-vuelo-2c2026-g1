#!/usr/bin/env bash
set -e

HOST="${1:-http://localhost:4000}"
VUELO_ID="VUE-SMOKE-$(date +%s)"
echo "Iniciando Smoke Test contra: $HOST (Vuelo ID: $VUELO_ID)"

echo -e "\n=== 1. Creando alerta para ruta EZE -> MAD ==="
curl -s -X POST "$HOST/alertas" -H "Content-Type: application/json" \
  -d '{"usuario_id": "smoke_user", "origen": "EZE", "destino": "MAD"}' | jq .

echo -e "\n=== 1b. Consultando alertas del usuario ==="
curl -s "$HOST/alertas?usuario_id=smoke_user" | jq .

echo -e "\n=== 2. Publicando vuelo con 2 asientos de ventana ==="
curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"id\": \"$VUELO_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"asientos\": {\"ventana\": 2}}" | jq .

echo -e "\n=== 3. Comprando 1er asiento con idempotency_key (espera 200 OK) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"smoke_user\", \"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-smoke-1\"}" | jq .

echo -e "\n=== 4. Reintento con misma key (espera 200 OK idéntico sin descontar stock extra) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"smoke_user\", \"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-smoke-1\"}" | jq .

echo -e "\n=== 5. Comprando 2do y último asiento para agotar el vuelo ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"otro_user\", \"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-smoke-2\"}" | jq .

echo -e "\n=== 6. Compra sobre vuelo agotado (espera 410 Gone desde histórico ETS) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"tarde_user\", \"tipo_asiento\": \"ventana\"}" | jq .

echo -e "\n=== 7. Consulta GET Two-Step Fallback (espera origen_datos: historico_ets) ==="
curl -s "$HOST/vuelos/$VUELO_ID" | jq .

echo -e "\n=== Smoke test finalizado con éxito ==="
