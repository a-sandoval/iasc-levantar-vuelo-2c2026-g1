#!/usr/bin/env bash
# Comprador para la prueba de concurrencia: espera a que se publique el vuelo y repite
# su pedido sin parar hasta que el vuelo cierra o ya no queda nada de lo que busca.
#
# Uso: ./scripts/carrera_comprador.sh NOMBRE NUMERO_VUELO [PEDIDO] [HOST]
#
#   NUMERO_VUELO: número del vuelo, de la aerolínea CARRERA. El comprador lo busca en el
#                 catálogo para conocer su id, que asigna el sistema al publicar.
#   PEDIDO: qué asientos pide en cada compra (por defecto 1).
#     - Un número N: N asientos sin preferencia de tipo.
#     - Una lista tipo:cantidad separada por comas, con los tipos ventana, pasillo,
#       entre_asientos y cualquiera (sin preferencia). Ejemplos:
#         ventana:2,pasillo:1        2 ventanas y 1 pasillo
#         ventana:1,cualquiera:2     1 ventana y 2 de cualquier tipo
#       En el pedido HTTP, "cualquiera" viaja como tipo_asiento null.
#
# Cada pedido es todo o nada. Si no alcanza el cupo, el servidor lo rechaza informando lo
# disponible y el comprador achica su pedido a lo que queda ("elegir otra selección").
#
# Abrir una consola por comprador y después publicar con carrera_publicar.sh.

USO="Uso: carrera_comprador.sh NOMBRE NUMERO_VUELO [PEDIDO] [HOST]"
NOMBRE="${1:?$USO}"
NUMERO_VUELO="${2:?$USO}"
PEDIDO="${3:-1}"
HOST="${4:-http://localhost:4000}"

TIPOS="ventana pasillo entre_asientos"
pide_ventana=0
pide_pasillo=0
pide_entre_asientos=0
pide_null=0

# --- Interpretar el pedido ---
case "$PEDIDO" in
  *[!0-9]*)
    IFS=',' read -ra items <<< "$PEDIDO"
    for item in "${items[@]}"; do
      tipo="${item%%:*}"
      cantidad="${item##*:}"
      case "$cantidad" in
        '' | *[!0-9]*) echo "Cantidad inválida en '$item'. $USO"; exit 1 ;;
      esac
      case "$tipo" in
        ventana) pide_ventana=$((pide_ventana + cantidad)) ;;
        pasillo) pide_pasillo=$((pide_pasillo + cantidad)) ;;
        entre_asientos) pide_entre_asientos=$((pide_entre_asientos + cantidad)) ;;
        cualquiera | null) pide_null=$((pide_null + cantidad)) ;;
        *) echo "Tipo de asiento desconocido: '$tipo'. $USO"; exit 1 ;;
      esac
    done
    ;;
  *)
    pide_null=$PEDIDO
    ;;
esac

total_pedido() {
  echo $((pide_ventana + pide_pasillo + pide_entre_asientos + pide_null))
}

describir_pedido() {
  local partes=""
  if [ "$pide_ventana" -gt 0 ]; then partes="$partes${partes:+,}ventana:$pide_ventana"; fi
  if [ "$pide_pasillo" -gt 0 ]; then partes="$partes${partes:+,}pasillo:$pide_pasillo"; fi
  if [ "$pide_entre_asientos" -gt 0 ]; then partes="$partes${partes:+,}entre_asientos:$pide_entre_asientos"; fi
  if [ "$pide_null" -gt 0 ]; then partes="$partes${partes:+,}cualquiera:$pide_null"; fi
  echo "$partes"
}

# Lista JSON de ítems {tipo_asiento, cantidad}; "cualquiera" se envía como tipo_asiento null
pedido_json() {
  local partes=""
  if [ "$pide_ventana" -gt 0 ]; then
    partes="$partes${partes:+, }{\"tipo_asiento\": \"ventana\", \"cantidad\": $pide_ventana}"
  fi
  if [ "$pide_pasillo" -gt 0 ]; then
    partes="$partes${partes:+, }{\"tipo_asiento\": \"pasillo\", \"cantidad\": $pide_pasillo}"
  fi
  if [ "$pide_entre_asientos" -gt 0 ]; then
    partes="$partes${partes:+, }{\"tipo_asiento\": \"entre_asientos\", \"cantidad\": $pide_entre_asientos}"
  fi
  if [ "$pide_null" -gt 0 ]; then
    partes="$partes${partes:+, }{\"tipo_asiento\": null, \"cantidad\": $pide_null}"
  fi
  echo "[$partes]"
}

# Cupo de un tipo según el campo "disponibles" de una respuesta 409
disponible() {
  echo "$1" | grep -o '"disponibles":{[^}]*}' | grep -o "\"$2\":[0-9]*" | grep -o '[0-9]*$'
}

if [ "$(total_pedido)" -eq 0 ]; then
  echo "El pedido tiene que incluir al menos un asiento. $USO"
  exit 1
fi

echo "[$NOMBRE] Esperando a que se publique el vuelo $NUMERO_VUELO en $HOST (pedido: $(describir_pedido)) ..."
VUELO_ID=""
until [ -n "$VUELO_ID" ]; do
  sleep 0.05
  # El id del vuelo activo con ese número (el primer "id" de vuelos_activos)
  VUELO_ID=$(curl -s "$HOST/vuelos?aerolinea=CARRERA&numero_vuelo=$NUMERO_VUELO" |
    grep -o '"vuelos_activos":\[{[^]]*' | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
done

echo "[$NOMBRE] Vuelo publicado: comprando"
pedidos=0
asientos=0
rechazados=0
motivo="El vuelo cerró"

intento=0
while true; do
  intento=$((intento + 1))
  respuesta=$(curl -s -w "\n%{http_code}" -X POST "$HOST/reservas" \
    -H "Content-Type: application/json" \
    -d "{\"vuelo_id\": \"$VUELO_ID\", \"usuario_id\": \"$NOMBRE\", \"asientos\": $(pedido_json), \"idempotency_key\": \"k-$NOMBRE-$$-$intento\"}")

  codigo="${respuesta##*$'\n'}"
  cuerpo="${respuesta%$'\n'*}"

  case "$codigo" in
    200)
      pedidos=$((pedidos + 1))
      asientos=$((asientos + $(total_pedido)))
      ;;
    409)
      # No alcanza el cupo para el pedido completo: no se compró ninguno. Se achica el
      # pedido a lo disponible: primero los tipos elegidos, y lo que sobre para "cualquiera".
      rechazados=$((rechazados + 1))
      anterior="$(describir_pedido)"
      libres=0

      q_v=$(disponible "$cuerpo" "ventana"); q_v=${q_v:-0}
      if [ "$pide_ventana" -gt "$q_v" ]; then pide_ventana=$q_v; fi
      libres=$((libres + q_v - pide_ventana))

      q_p=$(disponible "$cuerpo" "pasillo"); q_p=${q_p:-0}
      if [ "$pide_pasillo" -gt "$q_p" ]; then pide_pasillo=$q_p; fi
      libres=$((libres + q_p - pide_pasillo))

      q_e=$(disponible "$cuerpo" "entre_asientos"); q_e=${q_e:-0}
      if [ "$pide_entre_asientos" -gt "$q_e" ]; then pide_entre_asientos=$q_e; fi
      libres=$((libres + q_e - pide_entre_asientos))

      if [ "$pide_null" -gt "$libres" ]; then pide_null=$libres; fi

      if [ "$(total_pedido)" -eq 0 ]; then
        echo "[$NOMBRE] Rechazado $anterior: ya no queda cupo de lo que busca"
        motivo="Se quedó sin opciones"
        break
      fi
      echo "[$NOMBRE] Rechazado $anterior por falta de cupo; ahora pide $(describir_pedido)"
      ;;
    410)
      break
      ;;
    *)
      echo "[$NOMBRE] Respuesta inesperada: HTTP $codigo $cuerpo"
      motivo="Cortó por un error"
      break
      ;;
  esac
done

echo "[$NOMBRE] $motivo. Asientos comprados: $asientos en $pedidos pedidos (pedidos rechazados por falta de cupo: $rechazados)"
