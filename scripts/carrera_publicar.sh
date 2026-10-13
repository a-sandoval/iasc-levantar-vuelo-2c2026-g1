#!/usr/bin/env bash
# Publica el vuelo de la prueba de concurrencia, espera a que cierre (por agotarse o por
# vencer la oferta) y verifica, tipo por tipo, que no se haya vendido ni un asiento de más.
#
# Uso: ./scripts/carrera_publicar.sh VUELO_ID [ASIENTOS] [OFERTA_MS] [HOST]
#
#   ASIENTOS:  cupo publicado como ventana,pasillo,entre_asientos (por defecto 10,10,10).
#              Un solo número N publica N de cada tipo.
#   OFERTA_MS: duración de la oferta en milisegundos (por defecto 60000).
#
# Para ver un cierre por vencimiento, publicar más asientos de los que se llegan a comprar
# en el tiempo de oferta, por ejemplo: carrera_publicar.sh carrera3 2000 3000
#
# Antes, dejar corriendo carrera_comprador.sh en dos o más consolas con el mismo VUELO_ID.

USO="Uso: carrera_publicar.sh VUELO_ID [ASIENTOS] [OFERTA_MS] [HOST]"
VUELO_ID="${1:?$USO}"
ASIENTOS="${2:-10,10,10}"
OFERTA_MS="${3:-60000}"
HOST="${4:-http://localhost:4000}"

TIPOS="ventana pasillo entre_asientos"
declare -A publicado

case "$ASIENTOS" in
  *,*,*) IFS=',' read -r publicado[ventana] publicado[pasillo] publicado[entre_asientos] <<< "$ASIENTOS" ;;
  *) publicado[ventana]=$ASIENTOS; publicado[pasillo]=$ASIENTOS; publicado[entre_asientos]=$ASIENTOS ;;
esac

for tipo in $TIPOS; do
  case "${publicado[$tipo]}" in
    '' | *[!0-9]*) echo "ASIENTOS debe ser N o ventana,pasillo,entre_asientos. $USO"; exit 1 ;;
  esac
done

# Suma los números que encuentra en la entrada
sumar() { grep -o '[0-9]*' | awk '{s += $1} END {print s + 0}'; }

echo "Publicando $VUELO_ID con ${publicado[ventana]} ventana, ${publicado[pasillo]} pasillo y ${publicado[entre_asientos]} entre_asientos (oferta de $OFERTA_MS ms)"
codigo=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$HOST/vuelos" \
  -H "Content-Type: application/json" \
  -d "{\"id\": \"$VUELO_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2026-11-15T14:30\", \"tiempo_oferta_ms\": $OFERTA_MS, \"asientos\": {\"ventana\": ${publicado[ventana]}, \"pasillo\": ${publicado[pasillo]}, \"entre_asientos\": ${publicado[entre_asientos]}}}")

if [ "$codigo" != "201" ]; then
  echo "No se pudo publicar (HTTP $codigo). Si el ID ya se usó, elegir otro."
  exit 1
fi

echo "Esperando a que el vuelo cierre ..."
until curl -s "$HOST/vuelos/$VUELO_ID" | grep -q '"origen_datos":"historico_ets"'; do
  sleep 0.2
done

vuelo=$(curl -s "$HOST/vuelos/$VUELO_ID")
estado=$(echo "$vuelo" | grep -o '"estado":"[^"]*"' | head -1 | cut -d'"' -f4)

# Asientos asignados en cada compra, y cupo que quedó en el vuelo
asignados=$(echo "$vuelo" | grep -o '"asientos":{[^}]*}')
sin_vender=$(echo "$vuelo" | grep -o '"disponibles":{[^}]*}')

echo
echo "=== Resultado ==="
echo "Cierre del vuelo: $estado"
echo "Pedidos confirmados por usuario:"
echo "$vuelo" | grep -o '"usuario_id":"[^"]*"' | cut -d'"' -f4 | sort | uniq -c

error=0
total_restantes=0
printf "%-16s %10s %10s %12s\n" "Tipo" "Publicado" "Vendido" "Sin vender"

for tipo in $TIPOS; do
  vendidos=$(echo "$asignados" | grep -o "\"$tipo\":[0-9]*" | cut -d: -f2 | sumar)
  restantes=$(echo "$sin_vender" | grep -o "\"$tipo\":[0-9]*" | cut -d: -f2 | sumar)
  total_restantes=$((total_restantes + restantes))
  printf "%-16s %10s %10s %12s\n" "$tipo" "${publicado[$tipo]}" "$vendidos" "$restantes"

  if [ $((vendidos + restantes)) -ne "${publicado[$tipo]}" ]; then
    echo "ERROR: en $tipo, vendido + sin vender no coincide con lo publicado"
    error=1
  fi
done

if [ "$error" -ne 0 ]; then exit 1; fi

case "$estado" in
  agotado)
    if [ "$total_restantes" -ne 0 ]; then
      echo "ERROR: el vuelo cerró como agotado pero quedaron asientos"
      exit 1
    fi
    echo "OK: se agotó y se vendieron exactamente los asientos publicados de cada tipo"
    ;;
  expirado)
    echo "OK: venció la oferta; en cada tipo, lo vendido más lo que quedó coincide con lo publicado"
    ;;
  *)
    echo "ERROR: estado final inesperado"
    exit 1
    ;;
esac
