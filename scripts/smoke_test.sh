#!/usr/bin/env bash
set -e

HOST="${1:-http://localhost:4000}"
VUELO_ID="VUE-SMOKE-$(date +%s)"
echo "Iniciando Smoke Test contra: $HOST (Vuelo ID: $VUELO_ID)"

echo -e "\n=== 1. Creando alerta para ruta EZE -> MAD para rango de fechas ==="
curl -s -X POST "$HOST/alertas" -H "Content-Type: application/json" \
  -d '{"usuario_id": "smoke_user", "origen": "EZE", "destino": "MAD", "fecha_inicio": "2026-11-01", "fecha_fin": "2026-11-30"}' | jq .

echo -e "\n=== 1b. Consultando alertas del usuario ==="
curl -s "$HOST/alertas?usuario_id=smoke_user" | jq .

echo -e "\n=== 2. Publicando vuelo con 2 asientos de ventana ==="
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2026-11-15T14:30\", \"tiempo_oferta_ms\": 120000, \"asientos\": {\"ventana\": 2, \"pasillo\": 0, \"entre_asientos\": 0}}")
echo "$RESPUESTA" | jq .
# El id lo asigna el sistema: se toma de la respuesta
VUELO_ID=$(echo "$RESPUESTA" | jq -r .vuelo.id)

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
  -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"tarde_user\", \"idempotency_key\": \"k-tarde_user-$$-L36\", \"tipo_asiento\": \"ventana\"}" | jq .

echo -e "\n=== 7. Consulta GET Two-Step Fallback (espera origen_datos: historico_ets) ==="
curl -s "$HOST/vuelos/$VUELO_ID" | jq .

VUELO_EXP_ID="VUE-SMOKE-EXP-$(date +%s)"
SSE_LOG="$(mktemp)"

echo -e "\n=== 8. Abriendo stream SSE de smoke_user y publicando vuelo con oferta de 2 segundos ==="
curl -s -N "$HOST/notificaciones/stream?usuario_id=smoke_user" > "$SSE_LOG" &
SSE_PID=$!
sleep 1
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_EXP_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2026-11-15T14:30\", \"tiempo_oferta_ms\": 2000, \"asientos\": {\"ventana\": 2, \"pasillo\": 0, \"entre_asientos\": 0}}")
echo "$RESPUESTA" | jq .
# El id lo asigna el sistema: se toma de la respuesta
VUELO_EXP_ID=$(echo "$RESPUESTA" | jq -r .vuelo.id)

echo -e "\n=== 9. Esperando 3 segundos a que venza la oferta ==="
sleep 3
kill "$SSE_PID" 2>/dev/null || true

echo -e "\n=== 9b. Notificaciones recibidas por SSE (espera vuelo_publicado y vuelo_cerrado con motivo expirado) ==="
if grep -q "$VUELO_EXP_ID" "$SSE_LOG"; then
  grep "$VUELO_EXP_ID" "$SSE_LOG" | sed 's/^data: //' | jq .
else
  echo "No llego ninguna notificacion del vuelo por SSE"
fi
rm -f "$SSE_LOG"

echo -e "\n=== 10. Compra sobre vuelo vencido (espera 410 Gone con motivo expirado) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_EXP_ID\", \"usuario_id\": \"tarde_user\", \"idempotency_key\": \"k-tarde_user-$$-L68\", \"tipo_asiento\": \"ventana\"}" | jq .

echo -e "\n=== 11. Consulta del vuelo vencido (espera historico_ets con estado expirado) ==="
curl -s "$HOST/vuelos/$VUELO_EXP_ID" | jq .

VUELO_MULTI_ID="VUE-SMOKE-MULTI-$(date +%s)"

echo -e "\n=== 12. Publicando vuelo con 2 ventanas y 2 pasillos para compra múltiple ==="
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_MULTI_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2026-11-15T14:30\", \"tiempo_oferta_ms\": 120000, \"asientos\": {\"ventana\": 2, \"pasillo\": 2, \"entre_asientos\": 0}}")
echo "$RESPUESTA" | jq .
# El id lo asigna el sistema: se toma de la respuesta
VUELO_MULTI_ID=$(echo "$RESPUESTA" | jq -r .vuelo.id)

echo -e "\n=== 13. Comprando 2 ventanas + 1 pasillo en un solo pedido (espera 200 OK con asientos) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_MULTI_ID\", \"usuario_id\": \"familia_user\", \"asientos\": {\"ventana\": 2, \"pasillo\": 1}, \"idempotency_key\": \"k-smoke-multi\"}" | jq .

echo -e "\n=== 14. Pidiendo 1 ventana + 1 pasillo sin ventanas (espera 409 sin comprar nada, con disponibles) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_MULTI_ID\", \"usuario_id\": \"tarde_user\", \"idempotency_key\": \"k-tarde_user-$$-L88\", \"asientos\": {\"ventana\": 1, \"pasillo\": 1}}" | jq .

echo -e "\n=== 15. Consulta del vuelo (espera activo con 0 ventanas y 1 pasillo: el pedido rechazado no descontó) ==="
curl -s "$HOST/vuelos/$VUELO_MULTI_ID" | jq .

echo -e "\n=== 16. Comprando 1 asiento sin preferencia, tipo_asiento null (espera 200 OK con asientos: pasillo 1) ==="
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_MULTI_ID\", \"usuario_id\": \"indeciso_user\", \"tipo_asiento\": null, \"idempotency_key\": \"k-smoke-sin-preferencia\"}" | jq .

echo -e "\n=== 17. Consulta del vuelo (espera historico_ets con estado agotado: era el último asiento) ==="
curl -s "$HOST/vuelos/$VUELO_MULTI_ID" | jq .

echo -e "\n=== Smoke test finalizado con éxito ==="
