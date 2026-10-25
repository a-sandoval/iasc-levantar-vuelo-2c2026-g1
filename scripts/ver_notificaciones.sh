#!/usr/bin/env bash
# Muestra en vivo las notificaciones que recibe un usuario por su stream SSE, una por línea.
# Queda conectado hasta que se lo corta con Ctrl+C.
#
# Uso: ./scripts/ver_notificaciones.sh USUARIO [HOST]
#
# integracion.sh lo usa para abrir una ventana por usuario. En ese caso recibe por variables
# de entorno un archivo donde copiar lo recibido (LOG_NOTIFICACIONES) y un archivo cuya
# aparición indica que la prueba terminó (ARCHIVO_FIN).

USUARIO="${1:?Uso: ver_notificaciones.sh USUARIO [HOST]}"
HOST="${2:-http://localhost:4000}"
LOG="${LOG_NOTIFICACIONES:-/dev/null}"

echo "Notificaciones de $USUARIO ($HOST)"
if [ -n "$DESCRIPCION_ALERTA" ]; then echo "Alerta: $DESCRIPCION_ALERTA"; fi
echo

mostrar() {
  local linea tipo vuelo motivo
  while IFS= read -r linea; do
    case "$linea" in
      data:*)
        tipo=$(echo "$linea" | grep -o '"tipo":"[^"]*"' | cut -d'"' -f4)
        vuelo=$(echo "$linea" | grep -o '"vuelo_id":"[^"]*"' | cut -d'"' -f4)
        motivo=$(echo "$linea" | grep -o '"motivo":"[^"]*"' | cut -d'"' -f4)
        echo "$(date +%H:%M:%S)  $tipo  $vuelo${motivo:+  ($motivo)}"
        ;;
    esac
  done
}

if [ -z "$ARCHIVO_FIN" ]; then
  curl -s -N "$HOST/notificaciones/stream?usuario_id=$USUARIO" | tee "$LOG" | mostrar
  exit 0
fi

curl -s -N "$HOST/notificaciones/stream?usuario_id=$USUARIO" | tee "$LOG" | mostrar &

until [ -f "$ARCHIVO_FIN" ]; do sleep 0.5; done
sleep 1
echo
echo "La prueba terminó."
