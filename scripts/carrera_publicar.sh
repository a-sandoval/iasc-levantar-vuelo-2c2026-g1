#!/usr/bin/env bash
# Publica el vuelo de la prueba de concurrencia, espera a que cierre (por agotarse o por
# vencer la oferta) y verifica, tipo por tipo, que no se haya vendido ni un asiento de más.
#
# Uso: ./scripts/carrera_publicar.sh NUMERO_VUELO [ASIENTOS] [OFERTA_MS] [HOST]
#
#   NUMERO_VUELO: número del vuelo, de la aerolínea CARRERA. El id lo asigna el sistema.
#   ASIENTOS:  cupo publicado como ventana,pasillo,entre_asientos (por defecto 10,10,10).
#              Un solo número N publica N de cada tipo.
#   OFERTA_MS: duración de la oferta en milisegundos (por defecto 60000).
#
# Para ver un cierre por vencimiento, publicar más asientos de los que se llegan a comprar
# en el tiempo de oferta, por ejemplo: carrera_publicar.sh carrera3 2000 3000
#
# Antes, dejar corriendo carrera_comprador.sh en dos o más consolas con el mismo NUMERO_VUELO.

USO="Uso: carrera_publicar.sh NUMERO_VUELO [ASIENTOS] [OFERTA_MS] [HOST]"
NUMERO_VUELO="${1:?$USO}"
ASIENTOS="${2:-10,10,10}"
OFERTA_MS="${3:-60000}"
HOST="${4:-http://localhost:4000}"

TIPOS="ventana pasillo entre_asientos"
pub_ventana=0
pub_pasillo=0
pub_entre_asientos=0

case "$ASIENTOS" in
  *,*,*) IFS=',' read -r pub_ventana pub_pasillo pub_entre_asientos <<< "$ASIENTOS" ;;
  *) pub_ventana=$ASIENTOS; pub_pasillo=$ASIENTOS; pub_entre_asientos=$ASIENTOS ;;
esac

for cant in "$pub_ventana" "$pub_pasillo" "$pub_entre_asientos"; do
  case "$cant" in
    '' | *[!0-9]*) echo "ASIENTOS debe ser N o ventana,pasillo,entre_asientos. $USO"; exit 1 ;;
  esac
done

# Suma los números que encuentra en la entrada
sumar() { grep -o '[0-9]*' | awk '{s += $1} END {print s + 0}'; }

echo "Publicando el vuelo $NUMERO_VUELO con $pub_ventana ventana, $pub_pasillo pasillo y $pub_entre_asientos entre_asientos (oferta de $OFERTA_MS ms)"
respuesta=$(curl -s -w "\n%{http_code}" -X POST "$HOST/vuelos" \
  -H "Content-Type: application/json" \
  -d "{\"aerolinea\": \"CARRERA\", \"numero_vuelo\": \"$NUMERO_VUELO\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"2026-11-15T14:30\", \"tiempo_oferta_ms\": $OFERTA_MS, \"asientos\": {\"ventana\": $pub_ventana, \"pasillo\": $pub_pasillo, \"entre_asientos\": $pub_entre_asientos}}")

codigo="${respuesta##*$'\n'}"

if [ "$codigo" != "201" ]; then
  echo "No se pudo publicar (HTTP $codigo). Si el número de vuelo ya se usó, elegir otro."
  exit 1
fi

# El id lo asigna el sistema
VUELO_ID=$(echo "${respuesta%$'\n'*}" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)

echo "Esperando a que el vuelo cierre ..."
until curl -s "$HOST/vuelos/$VUELO_ID" | grep -q '"origen_datos":"historico_ets"'; do
  sleep 0.2
done

vuelo=$(curl -s "$HOST/vuelos/$VUELO_ID/reservas")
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

get_publicado() {
  case "$1" in
    ventana) echo "$pub_ventana" ;;
    pasillo) echo "$pub_pasillo" ;;
    entre_asientos) echo "$pub_entre_asientos" ;;
  esac
}

for tipo in $TIPOS; do
  pub=$(get_publicado "$tipo")
  vendidos=$(echo "$asignados" | grep -o "\"$tipo\":[0-9]*" | cut -d: -f2 | sumar)
  restantes=$(echo "$sin_vender" | grep -o "\"$tipo\":[0-9]*" | cut -d: -f2 | sumar)
  total_restantes=$((total_restantes + restantes))
  printf "%-16s %10s %10s %12s\n" "$tipo" "$pub" "$vendidos" "$restantes"

  if [ $((vendidos + restantes)) -ne "$pub" ]; then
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
