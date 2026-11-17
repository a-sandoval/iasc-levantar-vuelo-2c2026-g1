#!/usr/bin/env bash
set -e

# ==============================================================================
# k8s_resiliencia.sh: Pruebas de Resiliencia, Concurrencia y Caos en Kubernetes
#
# Equivalente nativo en Kubernetes (kubectl + Ingress) de cluster_resiliencia.sh:
#   1. Concurrencia cruzada (Cross-Pod Race): compras concurrentes a través del
#      Ingress balanceadas entre los Pods sobre un vuelo con 9 asientos.
#   2. Caída de un Pod y Anti-Entropy Catch-Up: aislamiento/baja de un Pod ->
#      creación de alerta y cierre de vuelo en la mayoría (2/3) -> reconexión /
#      auto-healing -> verificación de recuperación de alertas e histórico (410).
#   3. Migración de sesión SSE entre Pods (2P-Set Tombstone Replication):
#      entrega diferida de notificación y reconexión sin duplicados.
#   4. Muerte real del Pod Líder de un vuelo (kubectl delete pod <pod-lider>):
#      las réplicas sobrevivientes eligen nuevo líder en ~150ms -> se sigue
#      comprando sin perder ventas -> Kubernetes crea un Pod nuevo (Auto-Healing)
#      -> la líder reubica la 3ra réplica en el Pod nuevo y la pone al día
#      (recovering=false).
#
# Uso:
#   ./scripts/k8s_resiliencia.sh [INGRESS_URL]
# ==============================================================================

HOST="${1:-http://localhost:8080}"
NS="levantar-vuelo"

S="$(date +%s)"
VUELO_CARRERA="K8S-CROSS-$S"
VUELO_PARTICION="K8S-PART-$S"
VUELO_MIGRACION="K8S-MIGRA-$S"
USR_PART="user_k8s_part_$S"
USR_MIGRA="user_k8s_migra_$S"

echo "===================================================================="
echo "Iniciando Pruebas de Resiliencia y Caos en Kubernetes (Fases 2, 3 y 4)"
echo "Ingress URL: $HOST"
echo "Namespace:   $NS"
echo "===================================================================="

if ! curl -s --max-time 3 "$HOST/health" > /dev/null 2>&1; then
  echo "[ERROR] No se pudo conectar a $HOST/health. Asegurate de haber corrido ./k8s/up.sh"
  exit 1
fi

esperar_pods_ready() {
  local min_pods="${1:-3}"
  for _ in $(seq 1 60); do
    local ready_count
    ready_count=$(kubectl get pods -n "$NS" -l app=levantar-vuelo -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' 2>/dev/null | grep -c "true" || true)
    if [ "$ready_count" -ge "$min_pods" ]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

obtener_pods_ready() {
  kubectl get pods -n "$NS" -l app=levantar-vuelo --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[0].ready}{"\n"}{end}' | awk '$2 == "true" {print $1}'
}

pod_de_ip() {
  local ip_buscada="$1"
  kubectl get pods -n "$NS" -l app=levantar-vuelo --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{"\n"}{end}' | awk -v ip="$ip_buscada" '$2 == ip {print $1}'
}

if ! esperar_pods_ready 3; then
  echo "[ERROR] No hay 3 Pods Ready en el namespace $NS."
  exit 1
fi

PODS=($(obtener_pods_ready))
echo "[OK] Clúster Kubernetes operativo (${#PODS[@]} Pods Ready: ${PODS[*]})"

# ------------------------------------------------------------------------------
# 1. Concurrencia Cruzada Multi-Pod vía Ingress
# ------------------------------------------------------------------------------
echo -e "\n=== 1. Concurrencia Cruzada Multi-Pod (3 compras paralelas de 3 asientos) ==="
echo "Publicando vuelo $VUELO_CARRERA con 9 asientos ventana..."
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_CARRERA\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"B737\", \"fecha_hora\": \"2026-11-20T10:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 9}}")
echo "$RESPUESTA" | jq .
VUELO_CARRERA=$(echo "$RESPUESTA" | jq -r .vuelo.id)

echo "Lanzando 3 compras concurrentes de 3 asientos a través del Ingress..."
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u1\", \"idempotency_key\": \"k-u1-$$-L87\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID1=$!
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u2\", \"idempotency_key\": \"k-u2-$$-L89\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID2=$!
curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" -d "{\"vuelo_id\": \"$VUELO_CARRERA\", \"usuario_id\": \"u3\", \"idempotency_key\": \"k-u3-$$-L91\", \"asientos\": {\"ventana\": 3}}" > /dev/null &
PID3=$!

wait $PID1 $PID2 $PID3
sleep 0.5

ESTADO_VUELO=$(curl -s "$HOST/vuelos/$VUELO_CARRERA")
echo "Estado consultado tras la carrera:"
echo "$ESTADO_VUELO" | jq .

if echo "$ESTADO_VUELO" | grep -q '"estado":"agotado"'; then
  echo "[OK] Concurrencia cruzada: vuelo agotado exactamente con 9 asientos sin sobreventa."
else
  echo "[FALLA] Concurrencia cruzada: el vuelo no quedó agotado."
  exit 1
fi

# ------------------------------------------------------------------------------
# 2. Partición / Aislamiento de un Pod y Catch-Up Anti-Entropy
# ------------------------------------------------------------------------------
echo -e "\n=== 2. Aislamiento de un Pod, Quórum 2/3 y Catch-Up Anti-Entropy ==="
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_PARTICION\", \"origen\": \"COR\", \"destino\": \"BRC\", \"tipo_avion\": \"A320\", \"fecha_hora\": \"2026-12-05T12:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 1}}")
VUELO_PARTICION=$(echo "$RESPUESTA" | jq -r .vuelo.id)

PODS=($(obtener_pods_ready))
POD_1="${PODS[0]}"
POD_2="${PODS[1]}"
POD_3="${PODS[2]}"

IP_1=$(kubectl get pod -n "$NS" "$POD_1" -o jsonpath='{.status.podIP}')
IP_2=$(kubectl get pod -n "$NS" "$POD_2" -o jsonpath='{.status.podIP}')
IP_3=$(kubectl get pod -n "$NS" "$POD_3" -o jsonpath='{.status.podIP}')

echo "Aislando $POD_3 (IP $IP_3) de $POD_1 y $POD_2 mediante desconexión Erlang..."
MSYS_NO_PATHCONV=1 kubectl exec -n "$NS" "$POD_3" -- /app/bin/levantar_vuelo rpc "
  Node.disconnect(:\"levantar_vuelo@$IP_1\")
  Node.disconnect(:\"levantar_vuelo@$IP_2\")
" > /dev/null

echo "Creando alerta para $USR_PART en $POD_1 y agotando vuelo $VUELO_PARTICION en la mayoría (2/3)..."
MSYS_NO_PATHCONV=1 kubectl exec -n "$NS" "$POD_1" -- /app/bin/levantar_vuelo rpc "
  {:ok, _} = LevantarVuelo.Vuelo.crear_alerta(\"$USR_PART\", \"COR\", \"BRC\", \"2026-12-01\", \"2026-12-10\")
" > /dev/null

curl -s -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_PARTICION\", \"usuario_id\": \"comprador_k8s\", \"idempotency_key\": \"k-comprador_k8s-$$-L137\", \"tipo_asiento\": \"ventana\"}" > /dev/null

echo "Reconectando $POD_3 (el evento :nodeup dispara automáticamente el handshake Anti-Entropy)..."
MSYS_NO_PATHCONV=1 kubectl exec -n "$NS" "$POD_3" -- /app/bin/levantar_vuelo rpc "
  Node.connect(:\"levantar_vuelo@$IP_1\")
  Node.connect(:\"levantar_vuelo@$IP_2\")
" > /dev/null

sleep 1.5
ALERTA_POD3=$(MSYS_NO_PATHCONV=1 kubectl exec -n "$NS" "$POD_3" -- /app/bin/levantar_vuelo rpc "
  IO.puts(inspect(LevantarVuelo.Vuelo.listar_alertas(\"$USR_PART\")))
" 2>/dev/null | tr -d '\r')

if echo "$ALERTA_POD3" | grep -q "COR"; then
  echo "[OK] $POD_3 recuperó la alerta creada durante su aislamiento vía Anti-Entropy."
else
  echo "[FALLA] $POD_3 no recuperó la alerta ($ALERTA_POD3)."
  exit 1
fi

HIST_RESP=$(curl -s "$HOST/vuelos/$VUELO_PARTICION")
if echo "$HIST_RESP" | grep -q '"origen_datos":"historico_ets"'; then
  echo "[OK] Vuelo agotado migrado a historico_ets en todo el clúster Kubernetes."
else
  echo "[FALLA] El vuelo no figura en historico_ets."
  exit 1
fi

HTTP_COMPRA=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$HOST/reservas" -H "Content-Type: application/json" \
  -d "{\"vuelo_id\": \"$VUELO_PARTICION\", \"usuario_id\": \"intruso\", \"idempotency_key\": \"k-intruso-$$-L166\", \"tipo_asiento\": \"ventana\"}")

if [ "$HTTP_COMPRA" = "410" ]; then
  echo "[OK] El clúster rechaza con 410 Gone de inmediato compras sobre el vuelo cerrado."
else
  echo "[FALLA] Se esperaba 410 Gone pero se recibió $HTTP_COMPRA."
  exit 1
fi

# ------------------------------------------------------------------------------
# 3. Migración de Sesión SSE entre Pods (2P-Set Tombstone Replication)
# ------------------------------------------------------------------------------
echo -e "\n=== 3. Migración de Sesión SSE entre Pods (Replicación de Tombstone) ==="
echo "Creando alerta para $USR_MIGRA..."
curl -s -X POST "$HOST/alertas" -H "Content-Type: application/json" \
  -d "{\"usuario_id\": \"$USR_MIGRA\", \"origen\": \"SCL\", \"destino\": \"MIA\", \"fecha_inicio\": \"2026-11-01\", \"fecha_fin\": \"2026-11-30\"}" > /dev/null

echo "Publicando vuelo mientras $USR_MIGRA está offline..."
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_MIGRACION\", \"origen\": \"SCL\", \"destino\": \"MIA\", \"tipo_avion\": \"B787\", \"fecha_hora\": \"2026-11-10T08:00\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 5}}")
VUELO_MIGRACION=$(echo "$RESPUESTA" | jq -r .vuelo.id)

sleep 0.5

echo "Usuario se conecta por SSE a través del Ingress (1ra conexión: recibe pendiente)..."
SSE1_LOG="$(mktemp)"
curl -s -N "$HOST/notificaciones/stream?usuario_id=$USR_MIGRA" > "$SSE1_LOG" &
SSE1_PID=$!
sleep 1.5

kill "$SSE1_PID" 2>/dev/null || true
wait "$SSE1_PID" 2>/dev/null || true

if grep -q "vuelo_publicado" "$SSE1_LOG"; then
  echo "[OK] Primera conexión SSE entregó la notificación pendiente."
else
  echo "[FALLA] No se entregó la notificación pendiente por SSE."
  rm -f "$SSE1_LOG"
  exit 1
fi
rm -f "$SSE1_LOG"

sleep 0.5
echo "Usuario corta y vuelve a conectarse por SSE al Ingress (no debe duplicar aviso)..."
SSE2_LOG="$(mktemp)"
curl -s -N "$HOST/notificaciones/stream?usuario_id=$USR_MIGRA" > "$SSE2_LOG" &
SSE2_PID=$!
sleep 1.5

kill "$SSE2_PID" 2>/dev/null || true
wait "$SSE2_PID" 2>/dev/null || true

if grep -q "vuelo_publicado" "$SSE2_LOG"; then
  echo "[FALLA] Se entregó una notificación duplicada al reconectar SSE."
  rm -f "$SSE2_LOG"
  exit 1
else
  echo "[OK] El tombstone 2P-Set replicado evitó duplicados al reconectar SSE."
fi
rm -f "$SSE2_LOG"

# ------------------------------------------------------------------------------
# 4. Muerte del Pod Líder de un Vuelo (kubectl delete pod) + Auto-Healing Raft
# ------------------------------------------------------------------------------
echo -e "\n=== 4. Muerte Real del Pod Líder Raft (kubectl delete pod) + Auto-Healing ==="

replicas_de() {
  local pod="$1"
  MSYS_NO_PATHCONV=1 kubectl exec -n "$NS" "$pod" -- /app/bin/levantar_vuelo rpc "
    for p <- :pg.get_members(:pg, {:vuelo, \"$VUELO_LIDER\"}) do
      s = :sys.get_state(p)
      IO.puts(\"#{node(p)} #{s.raft.role} recovering=#{s.raft.recovering} ventana=#{s.core.disponibles.ventana} compras=#{map_size(s.core.compras)}\")
    end" 2>/dev/null | tr -d '\r'
}

comprar_con_reintentos() {
  local usuario="$1" codigo=""
  for _ in $(seq 1 15); do
    codigo=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$HOST/reservas" -H "Content-Type: application/json" \
      -d "{\"vuelo_id\": \"$VUELO_LIDER\", \"usuario_id\": \"$usuario\", \"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-$usuario\"}")
    [ "$codigo" = "200" ] && break
    sleep 0.4
  done
  echo "$codigo"
}

ventanas_en_cluster() {
  curl -s "$HOST/vuelos/$VUELO_LIDER" | jq -r '.vuelo.disponibles.ventana'
}

VUELO_LIDER="K8S-LIDER-$S"
echo "Publicando vuelo $VUELO_LIDER con 10 ventanas (3 réplicas Raft en 3 Pods distintos)..."
RESPUESTA=$(curl -s -X POST "$HOST/vuelos" -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$VUELO_LIDER\", \"origen\": \"EZE\", \"destino\": \"BRC\", \"tipo_avion\": \"A320\", \"fecha_hora\": \"2026-12-15T09:00\", \"tiempo_oferta_ms\": 180000, \"asientos\": {\"ventana\": 10}}")
VUELO_LIDER=$(echo "$RESPUESTA" | jq -r .vuelo.id)

[ "$(comprar_con_reintentos ana)" = "200" ] || { echo "[FALLA] ana no pudo comprar antes de la caída."; exit 1; }
[ "$(comprar_con_reintentos beto)" = "200" ] || { echo "[FALLA] beto no pudo comprar antes de la caída."; exit 1; }

PODS=($(obtener_pods_ready))
echo "Réplicas de $VUELO_LIDER antes de eliminar el Pod líder:"
replicas_de "${PODS[0]}"

LIDER_IP=$(replicas_de "${PODS[0]}" | awk '$2 == "leader" { split($1, n, "@"); print n[2] }')
POD_LIDER=$(pod_de_ip "$LIDER_IP")

if [ -z "$POD_LIDER" ]; then
  echo "[FALLA] No se pudo identificar el Pod líder para la IP $LIDER_IP"
  exit 1
fi

POD_TESTIGO=""
for p in "${PODS[@]}"; do
  if [ "$p" != "$POD_LIDER" ]; then
    POD_TESTIGO="$p"
    break
  fi
done

echo "Eliminando abruptamente el Pod líder ($POD_LIDER, IP $LIDER_IP) con kubectl delete pod --grace-period=0 --force..."
kubectl delete pod -n "$NS" "$POD_LIDER" --grace-period=0 --force > /dev/null 2>&1 || true
sleep 1

CODIGO=$(comprar_con_reintentos carla)
if [ "$CODIGO" = "200" ]; then
  echo "[OK] Con el Pod líder eliminado, las réplicas sobrevivientes eligieron nuevo líder y carla compró sin errores."
else
  echo "[FALLA] carla no pudo comprar tras eliminar el Pod líder (código: $CODIGO)."
  exit 1
fi

VENTANAS=$(ventanas_en_cluster)
if [ "$VENTANAS" = "7" ]; then
  echo "[OK] El clúster conserva las 3 compras (quedan 7 ventanas): 0 ventas perdidas."
else
  echo "[FALLA] Se esperaban 7 ventanas y se obtuvieron $VENTANAS."
  exit 1
fi

echo "Réplicas mientras el Pod líder anterior ($POD_LIDER) está caído:"
replicas_de "$POD_TESTIGO"

echo "Esperando que Kubernetes cree el Pod de reemplazo (Auto-Healing) y la líder reubique y sincronice la 3ra réplica..."
esperar_pods_ready 3

AL_DIA=0
for _ in $(seq 1 30); do
  COUNT_SINCRONIZADAS=$(replicas_de "$POD_TESTIGO" | grep -c "recovering=false ventana=7 compras=3" || true)
  if [ "$COUNT_SINCRONIZADAS" -eq 3 ]; then
    AL_DIA=1
    break
  fi
  sleep 1
done

if [ "$AL_DIA" -eq 1 ]; then
  echo "[OK] Auto-Healing completo: la 3ra réplica se recreó en el Pod nuevo, hizo catch-up por AppendEntries (7 ventanas, 3 compras) y salió de recovering."
else
  echo "Estado actual de las réplicas:"
  replicas_de "$POD_TESTIGO"
  echo "[FALLA] La 3ra réplica no se recreó o no terminó su catch-up a tiempo."
  exit 1
fi

CODIGO=$(comprar_con_reintentos dani)
VENTANAS=$(ventanas_en_cluster)
if [ "$CODIGO" = "200" ] && [ "$VENTANAS" = "6" ]; then
  echo "[OK] dani compra con el clúster autocurado y las 3 réplicas quedan con 6 ventanas."
else
  echo "[FALLA] La compra final devolvió $CODIGO y quedan $VENTANAS ventanas (se esperaban 200 y 6)."
  exit 1
fi

echo "Réplicas al final (en los 3 Pods):"
replicas_de "$POD_TESTIGO"

echo -e "\n===================================================================="
echo "TODAS LAS PRUEBAS DE RESILIENCIA EN KUBERNETES PASARON EXITOSAMENTE."
echo "===================================================================="
