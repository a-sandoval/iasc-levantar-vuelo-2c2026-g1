#!/usr/bin/env bash
# Lanza una prueba de concurrencia completa con un solo comando: abre una consola por
# comprador, publica el vuelo y muestra el resultado en la consola actual.
#
# Uso: ./scripts/carrera.sh [ESCENARIO] [--misma-consola] [--cerrar] [HOST]
#
#   ESCENARIO (por defecto: mezclados)
#     mezclados    tres compradores con pedidos de tipos distintos; el vuelo se agota
#     rechazos     pedidos grandes y poco cupo; se ven rechazos y cómo achican el pedido
#     vencimiento  más asientos de los que se llegan a comprar; el vuelo cierra por tiempo
#     sobrantes    nadie quiere un tipo de asiento; el vuelo cierra por tiempo con sobrantes
#
#   --misma-consola  no abre ventanas: corre los compradores en segundo plano en esta consola
#   --cerrar         las ventanas de los compradores se cierran solas al terminar
#   HOST             URL del servidor (por defecto http://localhost:4000)
#
# Abrir ventanas solo funciona en Windows (Git Bash). En otros sistemas se usa siempre
# --misma-consola. Si el servidor no está corriendo, en Windows lo levanta en otra ventana.

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
ESCENARIO="mezclados"
HOST="http://localhost:4000"
VENTANAS=1
CERRAR=0

for arg in "$@"; do
  case "$arg" in
    --misma-consola) VENTANAS=0 ;;
    --cerrar) CERRAR=1 ;;
    http://* | https://*) HOST="$arg" ;;
    -h | --help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "Opción desconocida: $arg"; exit 1 ;;
    *) ESCENARIO="$arg" ;;
  esac
done

# --- Escenarios: cupo publicado, duración de la oferta y pedido de cada comprador ---
case "$ESCENARIO" in
  mezclados)
    ASIENTOS="6,6,3"; OFERTA_MS=60000
    COMPRADORES=("ana ventana:2,pasillo:1" "beto ventana:1,cualquiera:2" "caro cualquiera:3")
    ;;
  rechazos)
    ASIENTOS="9,8,8"; OFERTA_MS=60000
    COMPRADORES=("ana cualquiera:3" "beto cualquiera:4")
    ;;
  vencimiento)
    ASIENTOS="2000"; OFERTA_MS=3000
    COMPRADORES=("ana cualquiera:1" "beto cualquiera:2")
    ;;
  sobrantes)
    ASIENTOS="4"; OFERTA_MS=6000
    COMPRADORES=("ana ventana:2" "beto ventana:1,pasillo:1")
    ;;
  *)
    echo "Escenario desconocido: $ESCENARIO (opciones: mezclados, rechazos, vencimiento, sobrantes)"
    exit 1
    ;;
esac

case "$(uname -s)" in
  MINGW* | MSYS*) EN_WINDOWS=1 ;;
  *) EN_WINDOWS=0 ;;
esac

if [ "$VENTANAS" -eq 1 ] && [ "$EN_WINDOWS" -eq 0 ]; then
  echo "Abrir ventanas solo está soportado en Windows: los compradores corren en esta consola."
  VENTANAS=0
fi

servidor_responde() {
  [ "$(curl -s -m 2 -o /dev/null -w "%{http_code}" "$HOST/vuelos")" = "200" ]
}

# Abre una ventana de consola nueva que ejecuta un script de bash
abrir_ventana() {
  local titulo="$1" script="$2"
  cmd.exe //c start "$titulo" "$(cygpath -w "$BASH")" "$(cygpath -w "$script")"
}

TMP_DIR="$(mktemp -d)"

# --- 1. Servidor ---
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

# --- 2. Compradores ---
NUMERO_VUELO="CARRERA-$ESCENARIO-$(date +%s)"
echo "Escenario '$ESCENARIO': vuelo $NUMERO_VUELO con cupo $ASIENTOS y oferta de $OFERTA_MS ms"

for comprador in "${COMPRADORES[@]}"; do
  read -r nombre pedido <<< "$comprador"
  echo "  comprador $nombre pide $pedido"

  if [ "$VENTANAS" -eq 1 ]; then
    {
      echo "cd '$RAIZ'"
      echo "bash scripts/carrera_comprador.sh '$nombre' '$NUMERO_VUELO' '$pedido' '$HOST'"
      if [ "$CERRAR" -eq 1 ]; then
        echo "sleep 4"
      else
        echo "echo"
        echo "read -n 1 -s -r -p 'Presionar una tecla para cerrar'"
      fi
    } > "$TMP_DIR/comprador_$nombre.sh"
    abrir_ventana "Comprador $nombre" "$TMP_DIR/comprador_$nombre.sh"
  else
    bash "$RAIZ/scripts/carrera_comprador.sh" "$nombre" "$NUMERO_VUELO" "$pedido" "$HOST" &
  fi
done

# Margen para que todos los compradores queden esperando la publicación
sleep 3

# --- 3. Publicar y verificar ---
bash "$RAIZ/scripts/carrera_publicar.sh" "$NUMERO_VUELO" "$ASIENTOS" "$OFERTA_MS" "$HOST"
resultado=$?

if [ "$VENTANAS" -eq 0 ]; then wait; fi
exit $resultado
