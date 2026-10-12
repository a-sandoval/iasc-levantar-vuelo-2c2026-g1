#!/usr/bin/env bash
# Prueba de alertas: crea alertas que coinciden y que no coinciden con un vuelo, lo publica,
# espera a que cierre y verifica que cada usuario haya recibido exactamente los avisos que
# le corresponden.
#
# Uso: ./scripts/alertas.sh [HOST]
#
# Usuarios de la prueba (se crean con un sufijo distinto en cada corrida):
#   pedro   alerta por la ruta del vuelo, con un rango que incluye su fecha   -> recibe avisos
#   lucia   alerta por la ruta, para el día exacto; se conecta después del
#           cierre y recibe los avisos que le quedaron pendientes             -> recibe avisos
#   martin  alerta por la ruta, pero para un período posterior                -> no recibe nada
#   sofia   alerta para las mismas fechas, pero por otra ruta                 -> no recibe nada
#
# Las fechas se calculan a partir de hoy, así la prueba no deja de funcionar con el tiempo.

HOST="${1:-http://localhost:4000}"
OFERTA_MS=4000

# Fecha AAAA-MM-DD a N días de hoy (GNU date o BSD date)
dia() { date -d "+$1 days" +%Y-%m-%d 2>/dev/null || date -v+"$1"d +%Y-%m-%d; }

if [ "$(curl -s -m 2 -o /dev/null -w "%{http_code}" "$HOST/vuelos")" != "200" ]; then
  echo "El servidor no responde en $HOST. Levantarlo con: mix run --no-halt"
  exit 1
fi

SUFIJO="$(date +%s)"
VUELO_ID="alertas-$SUFIJO"
FECHA_VUELO="$(dia 30)"
TMP_DIR="$(mktemp -d)"

# Usuario | origen | destino | fecha_inicio | fecha_fin | descripción de la alerta
ALERTAS=(
  "pedro|EZE|MAD|$(dia 15)|$(dia 45)|misma ruta, rango que incluye la fecha"
  "lucia|EZE|MAD|$FECHA_VUELO|$FECHA_VUELO|misma ruta, fecha exacta"
  "martin|EZE|MAD|$(dia 60)|$(dia 90)|misma ruta, fechas posteriores"
  "sofia|EZE|MIA|$(dia 15)|$(dia 45)|otra ruta, mismas fechas"
)

# Avisos que debe recibir cada uno: publicación y cierre del vuelo
declare -A ESPERADOS=([pedro]=2 [lucia]=2 [martin]=0 [sofia]=0)
declare -A DESCRIPCION
declare -A CONEXION=([pedro]="desde el inicio" [lucia]="tras el cierre" [martin]="desde el inicio" [sofia]="desde el inicio")

abrir_stream() {
  curl -s -N "$HOST/notificaciones/stream?usuario_id=$1_$SUFIJO" > "$TMP_DIR/$1.log" &
}

echo "=== 1. Creando alertas ==="
for alerta in "${ALERTAS[@]}"; do
  IFS='|' read -r nombre origen destino inicio fin descripcion <<< "$alerta"
  DESCRIPCION[$nombre]="$descripcion"

  codigo=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$HOST/alertas" \
    -H "Content-Type: application/json" \
    -d "{\"usuario_id\": \"${nombre}_$SUFIJO\", \"origen\": \"$origen\", \"destino\": \"$destino\", \"fecha_inicio\": \"$inicio\", \"fecha_fin\": \"$fin\"}")

  printf "  %-7s %s -> %s del %s al %s (HTTP %s)\n" "$nombre" "$origen" "$destino" "$inicio" "$fin" "$codigo"
done

echo
echo "=== 2. Conectando a pedro, martin y sofia a su stream de notificaciones ==="
for nombre in pedro martin sofia; do abrir_stream "$nombre"; done
sleep 1

echo
echo "=== 3. Publicando el vuelo $VUELO_ID: EZE -> MAD el $FECHA_VUELO (oferta de $OFERTA_MS ms) ==="
codigo=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$HOST/vuelos" \
  -H "Content-Type: application/json" \
  -d "{\"id\": \"$VUELO_ID\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"${FECHA_VUELO}T14:30\", \"tiempo_oferta_ms\": $OFERTA_MS, \"asientos\": {\"ventana\": 2}}")

if [ "$codigo" != "201" ]; then
  echo "No se pudo publicar el vuelo (HTTP $codigo)"
  kill $(jobs -p) 2>/dev/null
  exit 1
fi

echo "Esperando a que venza la oferta y el vuelo cierre ..."
until curl -s "$HOST/vuelos/$VUELO_ID" | grep -q '"origen_datos":"historico_ets"'; do
  sleep 0.2
done

echo
echo "=== 4. Conectando a lucia después del cierre (recibe lo que le quedó pendiente) ==="
abrir_stream lucia
sleep 2

kill $(jobs -p) 2>/dev/null
wait 2>/dev/null

echo
echo "=== Resultado ==="
# Los textos de la tabla van sin tildes para que las columnas queden alineadas
printf "%-8s %-40s %-16s %9s %9s  %s\n" "Usuario" "Alerta" "Conectado" "Esperados" "Recibidos" ""
error=0

for nombre in pedro lucia martin sofia; do
  avisos=$(grep "\"vuelo_id\":\"$VUELO_ID\"" "$TMP_DIR/$nombre.log" 2>/dev/null)
  recibidos=$(echo "$avisos" | grep -c '"tipo"')
  tipos=$(echo "$avisos" | grep -o '"tipo":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ')

  if [ "$recibidos" -eq "${ESPERADOS[$nombre]}" ]; then estado="OK"; else estado="ERROR"; error=1; fi

  printf "%-8s %-40s %-16s %9s %9s  %s %s\n" \
    "$nombre" "${DESCRIPCION[$nombre]}" "${CONEXION[$nombre]}" "${ESPERADOS[$nombre]}" "$recibidos" "$estado" "$tipos"
done

rm -rf "$TMP_DIR"

echo
if [ "$error" -eq 0 ]; then
  echo "OK: cada usuario recibió solo los avisos del vuelo que coincide con su alerta"
else
  echo "ERROR: algún usuario recibió avisos de más o de menos"
  exit 1
fi
