#!/usr/bin/env bash
# Prueba de integración: recorre el flujo completo del sistema contra un servidor en
# ejecución y verifica cada respuesta. A diferencia de smoke_test.sh, no hay que comparar
# nada a ojo: cada paso informa OK o FALLA y el script termina con código 1 si algo falló.
#
# Uso: ./scripts/integracion.sh [--misma-consola] [--cerrar] [HOST]
#
# Por defecto abre una ventana de consola por usuario, donde se ven llegar sus
# notificaciones en vivo, y deja en esta consola el avance de las verificaciones. Si el
# servidor no está corriendo, lo levanta en otra ventana.
#
#   --misma-consola  no abre ventanas: todo corre en esta consola
#   --cerrar         las ventanas de los usuarios se cierran solas al terminar
#   HOST             URL del servidor (por defecto http://localhost:4000)
#
# Abrir ventanas solo funciona en Windows (Git Bash); en otros sistemas se usa siempre
# --misma-consola y el servidor hay que levantarlo a mano.
#
# Qué recorre:
#   1. Alertas: cuatro usuarios, dos con alertas que coinciden con los vuelos y dos que no.
#   2. Publicación de un vuelo, con sus validaciones.
#   3. Compras: un asiento, reintento idempotente, varios asientos, sin preferencia,
#      rechazo por falta de cupo y pedidos inválidos, hasta agotar el vuelo.
#   4. Vuelo agotado: consulta en el histórico, compras posteriores y reintentos.
#   5. Vuelo que cierra por vencimiento de la oferta.
#   6. Notificaciones: quién recibió avisos por SSE, en vivo y al conectarse tarde.
#
# Las fechas se calculan a partir de hoy y los usuarios y vuelos llevan un sufijo distinto
# en cada corrida, así que se puede repetir sin reiniciar el servidor. No necesita jq.

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
HOST="http://localhost:4000"
VENTANAS=1
CERRAR=0

for arg in "$@"; do
  case "$arg" in
    --misma-consola) VENTANAS=0 ;;
    --cerrar) CERRAR=1 ;;
    http://* | https://*) HOST="$arg" ;;
    -h | --help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Opción desconocida: $arg"; exit 1 ;;
  esac
done

case "$(uname -s)" in
  MINGW* | MSYS*) ;;
  *) VENTANAS=0 ;;
esac

OFERTA_CORTA_MS=3000

TOTAL=0
FALLAS=0

# verificar DESCRIPCION ESPERADO OBTENIDO
verificar() {
  TOTAL=$((TOTAL + 1))
  if [ "$2" = "$3" ]; then
    echo "  OK     $1"
  else
    echo "  FALLA  $1 (esperaba: $2, obtuvo: $3)"
    FALLAS=$((FALLAS + 1))
  fi
}

# pedir METODO RUTA [CUERPO_JSON]: deja la respuesta en CODIGO y CUERPO
pedir() {
  local respuesta
  if [ -n "$3" ]; then
    respuesta=$(curl -s -w "\n%{http_code}" -X "$1" "$HOST$2" -H "Content-Type: application/json" -d "$3")
  else
    respuesta=$(curl -s -w "\n%{http_code}" -X "$1" "$HOST$2")
  fi
  CODIGO="${respuesta##*$'\n'}"
  CUERPO="${respuesta%$'\n'*}"
}

# Valor de un campo de texto de la última respuesta
texto() { echo "$CUERPO" | grep -o "\"$1\":\"[^\"]*\"" | head -1 | cut -d'"' -f4; }

# Cupo disponible de un tipo de asiento según la última respuesta
cupo() { echo "$CUERPO" | grep -o '"disponibles":{[^}]*}' | grep -o "\"$1\":[0-9]*" | cut -d: -f2; }

# Asientos de un tipo asignados en la compra de la última respuesta (0 si no le tocó ninguno)
asignados() {
  local n
  n=$(echo "$CUERPO" | grep -o '"asientos":{[^}]*}' | head -1 | grep -o "\"$1\":[0-9]*" | cut -d: -f2)
  echo "${n:-0}"
}

# Cupo del vuelo como ventana/pasillo/entre_asientos
cupo_vuelo() {
  pedir GET "/vuelos/$1"
  echo "$(cupo ventana)/$(cupo pasillo)/$(cupo entre_asientos)"
}

# Fecha AAAA-MM-DD a N días de hoy (GNU date o BSD date)
dia() { date -d "+$1 days" +%Y-%m-%d 2>/dev/null || date -v+"$1"d +%Y-%m-%d; }

servidor_responde() {
  [ "$(curl -s -m 2 -o /dev/null -w "%{http_code}" "$HOST/vuelos")" = "200" ]
}

# Abre una ventana de consola nueva que ejecuta un script de bash
abrir_ventana() {
  cmd.exe //c start "$1" "$(cygpath -w "$BASH")" "$(cygpath -w "$2")"
}

TMP_DIR="$(mktemp -d)"

if ! servidor_responde; then
  if [ "$VENTANAS" -eq 1 ] && [ "$HOST" = "http://localhost:4000" ]; then
    echo "El servidor no responde en $HOST: levantándolo en otra ventana ..."
    {
      echo "cd '$RAIZ'"
      echo "mix run --no-halt"
    } > "$TMP_DIR/servidor.sh"
    abrir_ventana "Servidor Levantar Vuelo" "$TMP_DIR/servidor.sh"

    for _ in $(seq 1 90); do
      servidor_responde && break
      sleep 1
    done
  fi

  if ! servidor_responde; then
    echo "El servidor no responde en $HOST. Levantarlo con: mix run --no-halt"
    exit 1
  fi
fi

S="$(date +%s)"
# Números de vuelo de la prueba; los id los asigna el sistema al publicar
NUMERO="IA-$S"
NUMERO_CORTO="IA-CORTO-$S"
FECHA="$(dia 30)"

# abrir_stream NOMBRE DESCRIPCION_DE_SU_ALERTA
# Conecta al usuario a su stream de notificaciones y guarda lo recibido en un archivo.
# Con ventanas, lo hace en una consola propia donde se ven llegar los avisos.
abrir_stream() {
  if [ "$VENTANAS" -eq 1 ]; then
    {
      echo "cd '$RAIZ'"
      echo "export LOG_NOTIFICACIONES='$TMP_DIR/$1.log'"
      echo "export ARCHIVO_FIN='$TMP_DIR/fin'"
      echo "export DESCRIPCION_ALERTA='$2'"
      echo "bash scripts/ver_notificaciones.sh '$1_$S' '$HOST'"
      if [ "$CERRAR" -eq 1 ]; then
        echo "sleep 4"
      else
        echo "read -n 1 -s -r -p 'Presionar una tecla para cerrar'"
      fi
    } > "$TMP_DIR/ventana_$1.sh"
    abrir_ventana "Notificaciones de $1" "$TMP_DIR/ventana_$1.sh"
  else
    curl -s -N "$HOST/notificaciones/stream?usuario_id=$1_$S" > "$TMP_DIR/$1.log" &
  fi
}

# Avisos de un vuelo recibidos por un usuario; con un tercer argumento, filtra por texto
avisos() {
  grep "\"vuelo_id\":\"$2\"" "$TMP_DIR/$1.log" 2>/dev/null | grep -c "${3:-\"tipo\"}"
}

crear_alerta() {
  pedir POST /alertas "{\"usuario_id\": \"$1_$S\", \"origen\": \"$2\", \"destino\": \"$3\", \"fecha_inicio\": \"$4\", \"fecha_fin\": \"$5\"}"
}

comprar() {
  pedir POST /reservas "{\"vuelo_id\": \"$1\", \"usuario_id\": \"$2_$S\", $3}"
}

echo "Prueba de integración contra $HOST (vuelos EZE -> MAD del $FECHA)"

# ------------------------------------------------------------------------------
echo
echo "=== 1. Alertas ==="
crear_alerta pedro EZE MAD "$(dia 15)" "$(dia 45)"
verificar "pedro crea una alerta por la ruta con un rango que incluye la fecha" 201 "$CODIGO"

crear_alerta lucia EZE MAD "$FECHA" "$FECHA"
verificar "lucia crea una alerta por la ruta para la fecha exacta" 201 "$CODIGO"

crear_alerta martin EZE MAD "$(dia 60)" "$(dia 90)"
verificar "martin crea una alerta por la ruta para fechas posteriores" 201 "$CODIGO"

crear_alerta sofia EZE MIA "$(dia 15)" "$(dia 45)"
verificar "sofia crea una alerta para esas fechas pero por otra ruta" 201 "$CODIGO"

pedir GET "/alertas?usuario_id=pedro_$S"
verificar "pedro ve su alerta al listarlas" 1 "$(echo "$CUERPO" | grep -o '"total":[0-9]*' | cut -d: -f2)"

crear_alerta pedro EZE MAD "2030-02-30" "2030-03-10"
verificar "una alerta con una fecha inexistente se rechaza" "400 fecha_invalida" "$CODIGO $(texto error)"

crear_alerta pedro EZE MAD "$(dia 45)" "$(dia 15)"
verificar "una alerta con las fechas invertidas se rechaza" 400 "$CODIGO"

# pedro, martin y sofia quedan conectados a su stream; lucia se conecta al final
abrir_stream pedro "EZE -> MAD, rango de fechas que incluye la de los vuelos (debe recibir avisos)"
abrir_stream martin "EZE -> MAD, fechas posteriores a las de los vuelos (no debe recibir nada)"
abrir_stream sofia "EZE -> MIA, otra ruta (no debe recibir nada)"
sleep 2

# ------------------------------------------------------------------------------
echo
echo "=== 2. Publicación de un vuelo (2 ventana, 2 pasillo, 1 entre_asientos) ==="
DATOS_VUELO="\"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"${FECHA}T14:30\""

PUBLICACION="{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$NUMERO\", $DATOS_VUELO, \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 2, \"pasillo\": 2, \"entre_asientos\": 1}}"
pedir POST /vuelos "$PUBLICACION"
verificar "la aerolínea publica el vuelo" 201 "$CODIGO"
VUELO=$(texto id)

pedir POST /vuelos "$PUBLICACION"
verificar "reintentar la publicación devuelve el mismo vuelo" "200 vuelo_ya_publicado $VUELO" "$CODIGO $(texto status) $(texto id)"

pedir POST /vuelos "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$NUMERO\", $DATOS_VUELO, \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 2}}"
verificar "publicar el mismo vuelo con otros datos se rechaza" "409 vuelo_ya_existe" "$CODIGO $(texto error)"

pedir POST /vuelos "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"IA-SIN-ASIENTOS-$S\", $DATOS_VUELO, \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 0}}"
verificar "un vuelo sin asientos se rechaza" 400 "$CODIGO"

pedir POST /vuelos "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"IA-FECHA-$S\", \"origen\": \"EZE\", \"destino\": \"MAD\", \"tipo_avion\": \"Boeing 737\", \"fecha_hora\": \"15/11/2030 14:30\", \"tiempo_oferta_ms\": 60000, \"asientos\": {\"ventana\": 1}}"
verificar "un vuelo con la fecha mal formada se rechaza" "400 fecha_invalida" "$CODIGO $(texto error)"

pedir GET "/vuelos/$VUELO"
verificar "el vuelo se consulta como activo" "200 memoria_activa activo" "$CODIGO $(texto origen_datos) $(texto estado)"

# ------------------------------------------------------------------------------
echo
echo "=== 3. Compras ==="
comprar "$VUELO" carlos "\"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-carlos-$S\""
verificar "carlos compra una ventana" "200 1" "$CODIGO $(asignados ventana)"
COMPRA_CARLOS="$(texto id)"

comprar "$VUELO" carlos "\"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-carlos-$S\""
verificar "el reintento de carlos devuelve la misma compra" "200 $COMPRA_CARLOS" "$CODIGO $(texto id)"
verificar "el reintento no descontó otro asiento (cupo ventana/pasillo/entre)" "1/2/1" "$(cupo_vuelo "$VUELO")"

comprar "$VUELO" intruso "\"tipo_asiento\": \"pasillo\", \"idempotency_key\": \"k-carlos-$S\""
verificar "otro usuario no puede usar la key de carlos" "409 idempotency_key_en_conflicto" "$CODIGO $(texto error)"

comprar "$VUELO" lucas "\"tipo_asiento\": \"business\", \"idempotency_key\": \"k-lucas-$S-L246\""
verificar "un tipo de asiento inexistente se rechaza" "400 tipo_asiento_invalido" "$CODIGO $(texto error)"

comprar "$VUELO" lucas "\"asientos\": {\"ventana\": 0}, \"idempotency_key\": \"k-lucas-$S-L249\""
verificar "un pedido sin asientos se rechaza" "400 asientos_invalidos" "$CODIGO $(texto error)"

comprar "$VUELO" familia "\"asientos\": {\"ventana\": 2, \"pasillo\": 1}, \"idempotency_key\": \"k-familia-$S-L252\""
verificar "pedir 2 ventanas + 1 pasillo con una sola ventana se rechaza" "409 sin_cupo_del_tipo" "$CODIGO $(texto error)"
verificar "el rechazo informa el cupo disponible" "1/2/1" "$(cupo ventana)/$(cupo pasillo)/$(cupo entre_asientos)"
verificar "el pedido rechazado no compró nada, ni el pasillo que sí había" "1/2/1" "$(cupo_vuelo "$VUELO")"

comprar "$VUELO" familia "\"asientos\": [{\"tipo_asiento\": \"ventana\", \"cantidad\": 1}, {\"tipo_asiento\": null, \"cantidad\": 2}], \"idempotency_key\": \"k-familia-$S-L257\""
verificar "la familia compra 1 ventana + 2 asientos sin preferencia" 200 "$CODIGO"
verificar "le tocaron 1 ventana, 1 entre_asientos y 1 pasillo" "1/1/1" "$(asignados ventana)/$(asignados entre_asientos)/$(asignados pasillo)"
verificar "queda un solo asiento, de pasillo" "0/1/0" "$(cupo_vuelo "$VUELO")"

comprar "$VUELO" tardio "\"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-tardio-$S-L262\""
verificar "pedir una ventana cuando ya no quedan se rechaza" "409 sin_cupo_del_tipo" "$CODIGO $(texto error)"

comprar "$VUELO" indeciso "\"tipo_asiento\": null, \"idempotency_key\": \"k-indeciso-$S\""
verificar "quien no tiene preferencia se lleva el último asiento (pasillo)" "200 1" "$CODIGO $(asignados pasillo)"

# ------------------------------------------------------------------------------
echo
echo "=== 4. Vuelo agotado ==="
pedir GET "/vuelos/$VUELO"
verificar "el vuelo cerró y se consulta desde el histórico" "200 historico_ets agotado" "$CODIGO $(texto origen_datos) $(texto estado)"

comprar "$VUELO" tardio "\"tipo_asiento\": null, \"idempotency_key\": \"k-tardio-$S-L274\""
verificar "comprar en un vuelo agotado se rechaza" "410 vuelo_finalizado agotado" "$CODIGO $(texto error) $(texto motivo)"

comprar "$VUELO" carlos "\"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-carlos-$S\""
verificar "el reintento de carlos sigue devolviendo su compra con el vuelo cerrado" "200 $COMPRA_CARLOS" "$CODIGO $(texto id)"

pedir GET "/vuelos/vuelo-que-no-existe-$S"
verificar "consultar un vuelo inexistente responde 404" 404 "$CODIGO"

comprar "vuelo-que-no-existe-$S" tardio "\"tipo_asiento\": null, \"idempotency_key\": \"k-tardio-$S-L283\""
verificar "comprar en un vuelo inexistente responde 404" 404 "$CODIGO"

# ------------------------------------------------------------------------------
echo
echo "=== 5. Vuelo que vence (oferta de $OFERTA_CORTA_MS ms, 2 ventanas) ==="
pedir POST /vuelos "{\"aerolinea\": \"IA\", \"numero_vuelo\": \"$NUMERO_CORTO\", $DATOS_VUELO, \"tiempo_oferta_ms\": $OFERTA_CORTA_MS, \"asientos\": {\"ventana\": 2}}"
verificar "la aerolínea publica un vuelo con oferta corta" 201 "$CODIGO"
VUELO_CORTO=$(texto id)

comprar "$VUELO_CORTO" carlos "\"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-carlos-$S-L293\""
verificar "carlos compra una ventana antes del vencimiento" 200 "$CODIGO"

echo "  ...    esperando a que venza la oferta"
until curl -s "$HOST/vuelos/$VUELO_CORTO" | grep -q '"origen_datos":"historico_ets"'; do
  sleep 0.2
done

pedir GET "/vuelos/$VUELO_CORTO"
verificar "el vuelo cerró por vencimiento" "historico_ets expirado" "$(texto origen_datos) $(texto estado)"
verificar "quedó sin vender la ventana que nadie compró" "1/0/0" "$(cupo ventana)/$(cupo pasillo)/$(cupo entre_asientos)"

comprar "$VUELO_CORTO" tardio "\"tipo_asiento\": \"ventana\", \"idempotency_key\": \"k-tardio-$S-L305\""
verificar "comprar en un vuelo vencido se rechaza" "410 vuelo_finalizado expirado" "$CODIGO $(texto error) $(texto motivo)"

# ------------------------------------------------------------------------------
echo
echo "=== 6. Notificaciones ==="
# lucia se conecta recién ahora: recibe los avisos que le quedaron pendientes
abrir_stream lucia "EZE -> MAD, fecha exacta de los vuelos; se conecta al final (debe recibir los avisos pendientes)"
sleep 3

if [ "$VENTANAS" -eq 0 ]; then
  kill $(jobs -p) 2>/dev/null
  wait 2>/dev/null
fi

verificar "pedro, conectado desde el inicio, recibió publicación y cierre del primer vuelo" 2 "$(avisos pedro "$VUELO")"
verificar "el cierre que recibió pedro dice que el vuelo se agotó" 1 "$(avisos pedro "$VUELO" '"motivo":"agotado"')"
verificar "pedro recibió publicación y cierre del vuelo que venció" 2 "$(avisos pedro "$VUELO_CORTO")"
verificar "el cierre que recibió pedro dice que el vuelo expiró" 1 "$(avisos pedro "$VUELO_CORTO" '"motivo":"expirado"')"
verificar "lucia, conectada al final, recibió los 4 avisos que tenía pendientes" 4 "$(( $(avisos lucia "$VUELO") + $(avisos lucia "$VUELO_CORTO") ))"
verificar "martin, con alerta para otras fechas, no recibió nada" 0 "$(( $(avisos martin "$VUELO") + $(avisos martin "$VUELO_CORTO") ))"
verificar "sofia, con alerta para otra ruta, no recibió nada" 0 "$(( $(avisos sofia "$VUELO") + $(avisos sofia "$VUELO_CORTO") ))"

# Avisa a las ventanas de los usuarios que la prueba terminó; sin ventanas, limpia los temporales
if [ "$VENTANAS" -eq 1 ]; then touch "$TMP_DIR/fin"; else rm -rf "$TMP_DIR"; fi

# ------------------------------------------------------------------------------
echo
echo "=== Resultado ==="
if [ "$FALLAS" -eq 0 ]; then
  echo "OK: pasaron las $TOTAL verificaciones"
else
  echo "ERROR: fallaron $FALLAS de $TOTAL verificaciones"
  exit 1
fi
