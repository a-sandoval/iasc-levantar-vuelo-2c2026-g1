#!/usr/bin/env bash
# Flash sale con 3000 compradores contra un vuelo de 100 asientos: reproduce una falla conocida.
#
# Hoy falla. Kubernetes mata por memoria (OOMKilled) Pods con réplicas del vuelo y el vuelo queda
# trabado sin líder: la réplica con las compras se postula sin parar y la recreada, en recovering,
# no vota (caso 2 de docs/discusiones-pendientes.md). Cuando se arregle, esta prueba tiene que
# pasar igual que flash_sale.sh.
#
# Uso: ./scripts/flash_sale_sobrecarga.sh [--sin-limpiar]
#
#   --sin-limpiar  no reinicia los Pods al final: deja el clúster roto para inspeccionarlo
#
# Variables de entorno opcionales: COMPRADORES (por defecto 3000) y ASIENTOS, como flash_sale.sh.
#
# Al terminar muestra un diagnóstico: Pods reiniciados por memoria, estado de cada réplica del
# vuelo y lo que responde la API. Salvo --sin-limpiar, después reinicia los Pods para dejar el
# clúster sano (se pierden los vuelos y alertas cargados).

source "$(dirname "${BASH_SOURCE[0]}")/flash_sale.sh"

LIMPIAR=1
for arg in "$@"; do
  case "$arg" in
    --sin-limpiar) LIMPIAR=0 ;;
    *) echo "Opción desconocida: $arg (uso: $0 [--sin-limpiar])" >&2; exit 1 ;;
  esac
done

export COMPRADORES="${COMPRADORES:-3000}"

# Rol de cada réplica del vuelo, preguntándole a cualquier Pod que responda
estado_replicas() {
  local codigo_elixir pod
  codigo_elixir=$(cat <<EOF
miembros = :pg.get_members(:pg, {:vuelo, "$VUELO"})
if miembros == [], do: IO.puts("  no quedan réplicas vivas")
for pid <- miembros do
  try do
    s = :sys.get_state(pid, 3000)
    r = s.raft
    extra = if r.recovering, do: ", en recovering (no vota)", else: ""
    claves = for %{command: {:reservar, _, _, clave, _}} <- r.log, uniq: true, do: clave
    IO.puts("  #{node(pid)}: #{r.role}#{extra}, término #{r.current_term}, #{map_size(s.core.compras)} compras aplicadas, #{length(claves)} pedidos de compra en el log")
  catch
    _, _ -> IO.puts("  #{node(pid)}: no responde")
  end
end
EOF
)
  for pod in $(kubectl get pods -n "$NS" -l app=levantar-vuelo -o name); do
    if kubectl exec -n "$NS" "$pod" -- bin/levantar_vuelo rpc "$codigo_elixir" 2>/dev/null; then
      return 0
    fi
  done
  echo "  no pude consultar ningún Pod"
}

verificar_requisitos
preparar_ingress
esperar_cluster
echo "⚠️  Esta prueba puede dejar Pods reiniciados y un vuelo trabado."
INICIO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
correr_flash_sale
codigo=$?

VUELO=$(grep -o 'vuelo VUE-[0-9a-f]*' "$SALIDA/k6.log" | head -1 | cut -d' ' -f2)
CONFIRMADAS=$(jq -r '.metrics.compras_confirmadas.count // 0' "$SALIDA/resumen.json" 2>/dev/null)
rm -rf "$SALIDA"

# Kubernetes tarda unos segundos en registrar un contenedor muerto en el estado del Pod
echo
echo "Esperando a que Kubernetes registre los reinicios..."
sleep 15

echo
echo "=== Diagnóstico del vuelo $VUELO"
echo
echo "Pods reiniciados por falta de memoria (OOMKilled) durante la prueba:"
OOM=$(kubectl get pods -n "$NS" -o json | jq -r --arg inicio "$INICIO" '.items[] | .metadata.name as $pod
  | .status.containerStatuses[]? | .lastState.terminated // empty
  | select(.reason == "OOMKilled" and .finishedAt >= $inicio)
  | "  \($pod): murió a las \(.finishedAt)"')
echo "${OOM:-  ninguno}"

echo
echo "Réplicas del vuelo:"
REPLICAS=$(estado_replicas)
echo "$REPLICAS"

echo
echo "Lo que responde la API (GET /vuelos/:id/reservas):"
curl -s -m 10 "$BASE_URL/vuelos/$VUELO/reservas" 2>/dev/null |
  jq -r '"  estado \(.vuelo.estado), \(.vuelo.compras | length) compras, origen_datos \(.origen_datos)"' 2>/dev/null ||
  echo "  no responde"

# Trabado: quedan réplicas vivas y ninguna es líder. Si no queda ninguna, el vuelo se cerró.
TRABADO=0
if echo "$REPLICAS" | grep -qE ': (candidate|follower)' && ! echo "$REPLICAS" | grep -q ': leader'; then
  TRABADO=1
fi

echo
if [ $codigo -eq 0 ] && [ -z "$OOM" ]; then
  echo "✅ El sistema soportó $COMPRADORES compradores: la falla no se reprodujo."
elif [ $TRABADO -eq 1 ]; then
  echo "❌ Se reprodujo la falla: el vuelo quedó sin líder después de $CONFIRMADAS compras confirmadas al cliente."
  if echo "$REPLICAS" | grep -q 'recovering'; then
    echo "   Ninguna réplica puede ganar la elección: la recreada está en recovering y no vota"
    echo "   (caso 2 de docs/discusiones-pendientes.md)."
  else
    echo "   Murieron dos de sus tres réplicas y la que queda no alcanza para elegir líder."
  fi
  echo "   Sin líder no se vende de más (las compras responden 503), pero el vuelo no vuelve a vender ni vence."
  # Cota mínima: pedidos distintos en el log más completo que sobrevivió contra compras confirmadas
  EN_LOG=$(echo "$REPLICAS" | grep -oE '[0-9]+ pedidos de compra en el log' | awk '{print $1}' | sort -n | tail -1)
  if [ -n "$EN_LOG" ] && [ "$CONFIRMADAS" -gt "$EN_LOG" ] 2>/dev/null; then
    echo "   ⚠️  Al menos $((CONFIRMADAS - EN_LOG)) compras confirmadas al cliente no están en ninguna réplica viva: se perdieron."
  fi
  codigo=1
elif [ -n "$OOM" ]; then
  echo "⚠️  Murieron Pods por falta de memoria, pero el vuelo no quedó trabado: alcanzó a agotarse o"
  echo "   conservó líder. Si los Pods mueren en plena venta, el vuelo puede quedar trabado sin líder"
  echo "   (caso 2 de docs/discusiones-pendientes.md)."
  if [ $codigo -ne 0 ]; then
    echo "   Además fallaron umbrales de k6: buscá arriba los marcados con ✗."
  fi
  codigo=1
else
  echo "❌ El sistema no soportó $COMPRADORES compradores: buscá arriba los umbrales y verificaciones marcados con ✗."
fi

echo
if [ $LIMPIAR -eq 1 ]; then
  echo "Reiniciando los Pods para dejar el clúster sano (con --sin-limpiar se deja como quedó)..."
  kubectl delete pods --all -n "$NS" >/dev/null
  esperar_cluster
else
  echo "Clúster dejado como quedó. Para sanearlo: kubectl delete pods --all -n $NS"
fi

exit $codigo
