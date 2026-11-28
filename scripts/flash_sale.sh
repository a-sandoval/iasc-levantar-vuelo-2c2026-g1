#!/usr/bin/env bash
# Flash sale sobre Kubernetes con un solo comando: 1000 compradores compiten a la vez por los
# 100 asientos de un vuelo. Prepara el clúster, espera a que esté listo y corre k6_flash_sale.js.
# Tiene que pasar: se venden exactamente los asientos, sin sobreventa ni compras dobles.
#
# Uso: ./scripts/flash_sale.sh
#
# Variables de entorno opcionales (se pasan a k6):
#   COMPRADORES  compradores simultáneos (por defecto 1000)
#   ASIENTOS     cupo del vuelo (por defecto ventana:40,pasillo:40,entre_asientos:20)
#   K6_EN_KIND   con 1, corre k6 en un contenedor conectado a la red Docker de kind, contra la
#                IP del nodo. Las conexiones no pasan por el reenvío de puertos del host, que
#                en Docker Desktop rechaza conexiones con miles de compradores. Usa la imagen
#                grafana/k6 en lugar del k6 instalado.
#
# Requiere el clúster de kind levantado (./k8s/up.sh), kubectl, k6, curl y jq. Aplica
# k8s/ingress-pruebas.yaml (Ingress sin rate limit en pruebas.localhost) y lo deja aplicado.
#
# También define las funciones que usa flash_sale_sobrecarga.sh.

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NS="levantar-vuelo"
BASE_URL="${BASE_URL:-http://pruebas.localhost:8080}"

verificar_requisitos() {
  local faltan=() herramientas=(kubectl curl jq)
  if [ "${K6_EN_KIND:-0}" = "1" ]; then herramientas+=(docker); else herramientas+=(k6); fi
  for cmd in "${herramientas[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || faltan+=("$cmd")
  done
  if [ ${#faltan[@]} -gt 0 ]; then
    echo "Faltan herramientas: ${faltan[*]} (ver los requisitos en el README)" >&2
    exit 1
  fi
  if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
    echo "No encuentro el clúster: levantalo con ./k8s/up.sh" >&2
    exit 1
  fi
}

preparar_ingress() {
  echo "Aplicando el Ingress de pruebas (sin rate limit, en pruebas.localhost)..."
  kubectl apply -f "$RAIZ/k8s/ingress-pruebas.yaml" >/dev/null || exit 1
}

# Espera a que estén todos los Pods del Deployment y a que se vean entre sí: publicar un vuelo
# necesita 3 nodos conectados
esperar_cluster() {
  echo "Esperando a que los Pods estén listos y conectados entre sí..."
  if ! kubectl rollout status deployment/levantar-vuelo -n "$NS" --timeout=180s >/dev/null; then
    echo "Los Pods no quedaron listos. Revisalos con: kubectl get pods -n $NS" >&2
    exit 1
  fi

  local conectados
  for _ in $(seq 1 60); do
    conectados=$(curl -s -m 2 "$BASE_URL/health" | jq -r '.total_nodos_conectados // 0' 2>/dev/null)
    if [ "${conectados:-0}" -ge 2 ] 2>/dev/null; then
      echo "Clúster listo: $((conectados + 1)) nodos conectados."
      return 0
    fi
    sleep 2
  done
  echo "El clúster no llegó a tener 3 nodos conectados" >&2
  exit 1
}

K6_IMAGEN="grafana/k6:2.2.0"
NODO_KIND="levantar-vuelo-control-plane"

# Ruta que entiende Docker: en Git Bash (Windows) convierte /c/... o /tmp/... en C:\...
ruta_docker() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else echo "$1"; fi
}

# Corre la prueba y deja la salida y el resumen de k6 en $SALIDA. Devuelve el código de k6
# (distinto de 0 si falló algún umbral).
correr_flash_sale() {
  SALIDA="$(mktemp -d)"
  chmod 777 "$SALIDA" # el usuario del contenedor de k6 escribe ahí el resumen

  if [ "${K6_EN_KIND:-0}" = "1" ]; then
    local ip
    ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$NODO_KIND") || exit 1
    echo "Corriendo la flash sale: ${COMPRADORES:-1000} compradores desde la red de kind contra $ip"
    echo
    MSYS_NO_PATHCONV=1 docker run --rm --network kind \
      -v "$(ruta_docker "$RAIZ/scripts"):/scripts:ro" -v "$(ruta_docker "$SALIDA"):/salida" \
      -e BASE_URL=http://pruebas.localhost -e INGRESS_IP="$ip" \
      -e COMPRADORES -e ASIENTOS -e INTENTOS \
      "$K6_IMAGEN" run --summary-export /salida/resumen.json /scripts/k6_flash_sale.js \
      2>&1 | tee "$SALIDA/k6.log"
    return "${PIPESTATUS[0]}"
  fi

  echo "Corriendo la flash sale: ${COMPRADORES:-1000} compradores contra $BASE_URL"
  echo
  (cd "$RAIZ" && BASE_URL="$BASE_URL" k6 run --summary-export "$SALIDA/resumen.json" \
    scripts/k6_flash_sale.js) 2>&1 | tee "$SALIDA/k6.log"
  return "${PIPESTATUS[0]}"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  verificar_requisitos
  preparar_ingress
  esperar_cluster
  correr_flash_sale
  codigo=$?
  rm -rf "$SALIDA"

  echo
  if [ $codigo -eq 0 ]; then
    echo "✅ Flash sale correcta: se vendieron exactamente los asientos, sin sobreventa ni compras dobles."
  else
    echo "❌ La flash sale falló: buscá arriba los umbrales y verificaciones marcados con ✗."
  fi
  exit $codigo
fi
