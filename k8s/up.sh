#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="levantar-vuelo"
NAMESPACE="levantar-vuelo"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLUSTER_NUEVO=0

echo "=== 1. Verificando clúster kind '${CLUSTER_NAME}' ==="
if ! kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
  echo "Creando clúster kind con mapeo a http://localhost:8080..."
  kind create cluster --name "${CLUSTER_NAME}" --config "${SCRIPT_DIR}/kind-config.yaml"
  CLUSTER_NUEVO=1
else
  echo "El clúster kind '${CLUSTER_NAME}' ya existe."
fi

echo "=== 2. Construyendo imagen Docker de Levantar Vuelo ==="
cd "${PROJECT_ROOT}"
docker build -t levantar-vuelo:latest .

echo "=== 3. Cargando imagen al clúster kind ==="
kind load docker-image levantar-vuelo:latest --name "${CLUSTER_NAME}"

if [ "${CLUSTER_NUEVO}" -eq 1 ]; then
  echo "=== 4. Desplegando Ingress NGINX y Metrics Server ==="
  kubectl apply -f "${SCRIPT_DIR}/ingress-nginx.yaml"
  kubectl apply -f "${SCRIPT_DIR}/metrics-server.yaml"

  echo "=== 5. Esperando a que el controlador Ingress NGINX esté listo ==="
  kubectl wait --namespace ingress-nginx \
    --for=condition=ready pod \
    --selector=app.kubernetes.io/component=controller \
    --timeout=120s
else
  echo "=== 4-5. Ingress NGINX y Metrics Server ya están activos (salteando) ==="
fi

# Verificamos si el deployment ya existía antes de aplicar cambios
YA_EXISTIA_DEPLOYMENT=0
if kubectl get deployment levantar-vuelo -n "${NAMESPACE}" >/dev/null 2>&1; then
  YA_EXISTIA_DEPLOYMENT=1
fi

echo "=== 6. Desplegando Levantar Vuelo (Namespace: ${NAMESPACE}) ==="
kubectl apply -f "${SCRIPT_DIR}/levantar-vuelo-complete.yaml"

for intento in $(seq 1 10); do
  if kubectl apply -f "${SCRIPT_DIR}/ingress.yaml" 2>/dev/null; then
    break
  fi
  echo "Esperando webhook de admisión de Ingress NGINX (intento ${intento}/10)..."
  sleep 3
done

kubectl config set-context --current --namespace="${NAMESPACE}"

echo "=== 7. Esperando a que los Pods pasen Readiness ==="
if [ "${YA_EXISTIA_DEPLOYMENT}" -eq 1 ]; then
  echo "Reiniciando Pods para tomar la nueva imagen compilada..."
  kubectl rollout restart deployment/levantar-vuelo --namespace="${NAMESPACE}"
fi

kubectl rollout status deployment/levantar-vuelo --namespace="${NAMESPACE}" --timeout=120s

echo ""
echo "================================================================="
echo "✅ Clúster Levantar Vuelo listo y operativo!"
echo "🏷️  Namespace activo: ${NAMESPACE}"
echo "📡 Ingress disponible en: http://localhost:8080"
echo "🔍 Health check: curl -i http://localhost:8080/health"
echo "📊 Monitorear con k9s (abrirá directo en ${NAMESPACE})"
echo "🧪 Ejecutar prueba de carga: k6 run scripts/k6_hpa.js"
echo "================================================================="
