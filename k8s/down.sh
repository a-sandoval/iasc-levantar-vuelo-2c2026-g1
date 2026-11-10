#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="levantar-vuelo"

echo "=== Eliminando clúster kind '${CLUSTER_NAME}' ==="
kind delete cluster --name "${CLUSTER_NAME}"
echo "✅ Clúster eliminado correctamente."
