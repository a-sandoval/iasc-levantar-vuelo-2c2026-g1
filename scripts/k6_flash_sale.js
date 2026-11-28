// Prueba "flash sale": muchos compradores compiten al mismo tiempo por los pocos asientos de UN vuelo.
//
// A diferencia de k6_hpa.js (tráfico repartido en 20 vuelos con cupo de sobra), acá toda la carga
// cae sobre la líder Raft de un único vuelo, que ordena las compras de a una. Mide dos cosas:
//   - Corrección: se venden exactamente los asientos publicados, sin sobreventa ni compras dobles.
//   - Rendimiento: cuánto tarda cada comprador en tener una respuesta definitiva y cuánto tarda
//     el vuelo en agotarse con la cola acumulada en la líder.
//
// Uso (con el Ingress de pruebas, que no tiene rate limit):
//   kubectl apply -f k8s/ingress-pruebas.yaml
//   k6 run scripts/k6_flash_sale.js
//   COMPRADORES=2000 ASIENTOS=ventana:50,pasillo:50 k6 run scripts/k6_flash_sale.js
//   BASE_URL=http://localhost:4000 k6 run scripts/k6_flash_sale.js   (sin Kubernetes)
//
// Variables de entorno:
//   BASE_URL     URL del sistema (por defecto http://pruebas.localhost:8080, el Ingress de pruebas
//                de kind; sin ingress-pruebas.yaml cae en el Ingress normal y aparecen 429)
//   COMPRADORES  compradores simultáneos, uno por VU (por defecto 1000)
//   ASIENTOS     cupo del vuelo, "tipo:cantidad,..." (por defecto ventana:40,pasillo:40,entre_asientos:20)
//   INTENTOS     reintentos por comprador ante 429, 503 o error de red (por defecto 8)

import http from 'k6/http';
import { check, sleep, fail } from 'k6';
import { Counter, Trend } from 'k6/metrics';

// El Ingress normal limita a 150 req/s por IP y todos los compradores salen de esta máquina:
// con él, NGINX rechazaría casi toda la ráfaga y la prueba mediría el rate limit, no el sistema
const BASE_URL = __ENV.BASE_URL || 'http://pruebas.localhost:8080';
const COMPRADORES = parseInt(__ENV.COMPRADORES || '1000', 10);
const INTENTOS = parseInt(__ENV.INTENTOS || '8', 10);
const ASIENTOS = parsearAsientos(__ENV.ASIENTOS || 'ventana:40,pasillo:40,entre_asientos:20');
const TOTAL_ASIENTOS = Object.values(ASIENTOS).reduce((a, b) => a + b, 0);

// Cada comprador compra un asiento, así que se tienen que confirmar exactamente estas compras
const COMPRAS_ESPERADAS = Math.min(COMPRADORES, TOTAL_ASIENTOS);

// Preferencias posibles de un comprador; null es "sin preferencia" (el vuelo asigna el que quede)
const PREFERENCIAS = ['ventana', 'pasillo', 'entre_asientos', null];

// Resultado definitivo de cada comprador
const compras_confirmadas = new Counter('compras_confirmadas');
const compradores_sin_asiento = new Counter('compradores_sin_asiento');
const compradores_sin_respuesta = new Counter('compradores_sin_respuesta');
const respuestas_inesperadas = new Counter('respuestas_inesperadas');
// Lo que pasó en el camino
const cambios_de_asiento = new Counter('cambios_de_asiento');
// Rechazos del rate limit del Ingress (429)
const reintentos_rate_limit = new Counter('reintentos_rate_limit');
// 503 de la aplicación: el vuelo no tuvo líder que respondiera a tiempo
const reintentos_sin_lider = new Counter('reintentos_sin_lider');
// 503 de la aplicación: el nodo ya tenía demasiadas compras del vuelo esperando a la líder
const reintentos_saturado = new Counter('reintentos_saturado');
const reintentos_red = new Counter('reintentos_red');
// Verificación final contra el estado del vuelo en el servidor
const verificaciones_fallidas = new Counter('verificaciones_fallidas');

// Cuánto esperó cada comprador, desde la ráfaga hasta su respuesta definitiva. Como todos
// arrancan juntos, el máximo de espera_con_asiento es lo que tardó el vuelo en agotarse.
const espera_con_asiento = new Trend('espera_con_asiento', true);
const espera_sin_asiento = new Trend('espera_sin_asiento', true);

export const options = {
  scenarios: {
    // Todos los VUs se inicializan antes y arrancan juntos al terminar setup(): una ráfaga real
    flash_sale: {
      executor: 'per-vu-iterations',
      vus: COMPRADORES,
      iterations: 1,
      maxDuration: '3m',
    },
  },
  setupTimeout: '60s',
  teardownTimeout: '60s',
  // pruebas.localhost apunta a esta máquina sin depender del DNS de cada sistema operativo
  hosts: { 'pruebas.localhost': '127.0.0.1' },
  summaryTrendStats: ['min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  thresholds: {
    compras_confirmadas: [`count==${COMPRAS_ESPERADAS}`],
    respuestas_inesperadas: ['count==0'],
    compradores_sin_respuesta: ['count==0'],
    verificaciones_fallidas: ['count==0'],
  },
};

// 409 y 410 son respuestas de negocio (sin cupo, agotado, vencido), no fallas técnicas:
// así http_req_failed cuenta solo 429, 5xx y errores de red.
http.setResponseCallback(http.expectedStatuses({ min: 200, max: 299 }, 409, 410));

const headers = { 'Content-Type': 'application/json' };

export function setup() {
  // Muestras en cero para que los umbrales "count==0" se evalúen aunque nunca pase nada
  for (const contador of [respuestas_inesperadas, compradores_sin_respuesta, verificaciones_fallidas]) {
    contador.add(0);
  }

  const corrida = String(Date.now() % 1000000).padStart(6, '0');
  const body = JSON.stringify({
    aerolinea: 'FLASH',
    numero_vuelo: corrida,
    origen: 'EZE',
    destino: 'BRC',
    fecha_hora: '2026-12-20T09:00',
    tipo_avion: 'Airbus 320',
    // Tiene que sobrevivir a toda la prueba sin vencer
    tiempo_oferta_ms: 300000,
    asientos: ASIENTOS,
  });

  let vueloId = null;
  for (let intento = 0; intento < 10 && !vueloId; intento++) {
    const res = http.post(`${BASE_URL}/vuelos`, body, { headers, tags: { op: 'publicar' } });
    if (res.status === 201 || res.status === 200) {
      vueloId = res.json('vuelo.id');
    } else {
      sleep(0.5);
    }
  }
  if (!vueloId) fail('no se pudo publicar el vuelo de la flash sale');

  console.log(
    `Flash sale: vuelo ${vueloId} con ${TOTAL_ASIENTOS} asientos ${JSON.stringify(ASIENTOS)} ` +
      `y ${COMPRADORES} compradores contra ${BASE_URL}`
  );

  return { vueloId, corrida };
}

// Un comprador: elige un asiento y no para hasta tener una respuesta definitiva
export default function (data) {
  let preferencia = PREFERENCIAS[Math.floor(Math.random() * PREFERENCIAS.length)];
  let pedido = 1;
  const inicio = Date.now();

  for (let intento = 0; intento < INTENTOS; intento++) {
    // La misma clave en cada reintento: si la compra ya había entrado, se devuelve la original
    const clave = `flash-${data.corrida}-${__VU}-${pedido}`;
    const res = http.post(
      `${BASE_URL}/reservas`,
      JSON.stringify({
        vuelo_id: data.vueloId,
        usuario_id: `comprador_${__VU}`,
        tipo_asiento: preferencia,
        idempotency_key: clave,
      }),
      { headers, tags: { op: 'compra' } }
    );

    const error = codigoError(res);

    if (res.status === 200) {
      compras_confirmadas.add(1);
      espera_con_asiento.add(Date.now() - inicio);
      return;
    }

    if (res.status === 409 && error === 'sin_cupo_del_tipo' && preferencia !== null) {
      // Como en el enunciado: se agotó el tipo elegido, el comprador pide otro asiento cualquiera.
      // Es un pedido nuevo (el anterior no compró nada), así que lleva otra clave.
      cambios_de_asiento.add(1);
      preferencia = null;
      pedido++;
      continue;
    }

    if (
      (res.status === 409 && ['sin_cupo_del_tipo', 'vuelo_agotado'].includes(error)) ||
      (res.status === 410 && ['vuelo_finalizado', 'vuelo_expirado'].includes(error))
    ) {
      compradores_sin_asiento.add(1);
      espera_sin_asiento.add(Date.now() - inicio);
      return;
    }

    if (res.status === 429) {
      reintentos_rate_limit.add(1);
    } else if (res.status === 503 && error === 'vuelo_no_disponible') {
      reintentos_sin_lider.add(1);
    } else if (res.status === 503 && error === 'vuelo_saturado') {
      reintentos_saturado.add(1);
    } else if (res.status === 0 || res.status >= 500) {
      // Incluye un 503 sin JSON: NGINX no encontró un Pod que respondiera
      reintentos_red.add(1);
    } else {
      // 400, 404, 409 idempotency_key_en_conflicto o cualquier otra cosa: es un bug
      respuestas_inesperadas.add(1);
      console.error(`comprador_${__VU}: respuesta inesperada ${res.status} ${String(res.body).slice(0, 200)}`);
      return;
    }

    // Espera creciente con jitter para no volver todos juntos
    sleep(Math.min(2, 0.05 * Math.pow(2, intento)) * (0.5 + Math.random()));
  }

  compradores_sin_respuesta.add(1);
  console.error(`comprador_${__VU}: sin respuesta definitiva tras ${INTENTOS} intentos`);
}

// Al terminar, compara lo que vieron los clientes con el estado final del vuelo en el servidor
export function teardown(data) {
  sleep(1); // da tiempo a que el histórico se replique a todos los Pods

  let vuelo = null;
  for (let intento = 0; intento < 10 && !vuelo; intento++) {
    const res = http.get(`${BASE_URL}/vuelos/${data.vueloId}/reservas`, { tags: { op: 'verificar' } });
    if (res.status === 200) {
      vuelo = res.json('vuelo');
    } else {
      sleep(0.5);
    }
  }

  if (!vuelo) {
    verificaciones_fallidas.add(1);
    console.error('no se pudo consultar el vuelo para verificar el resultado');
    return;
  }

  const compras = Object.values(vuelo.compras || {});
  const vendidos = compras.reduce((total, compra) => total + sumar(compra.asientos), 0);
  const compradores = new Set(compras.map((compra) => compra.usuario_id));
  const disponibles = sumar(vuelo.disponibles);
  const estadoEsperado = COMPRADORES >= TOTAL_ASIENTOS ? 'agotado' : 'activo';

  const resultados = {
    [`se vendieron exactamente ${COMPRAS_ESPERADAS} asientos (hubo ${vendidos})`]:
      vendidos === COMPRAS_ESPERADAS,
    [`quedan ${TOTAL_ASIENTOS - COMPRAS_ESPERADAS} disponibles (hay ${disponibles})`]:
      disponibles === TOTAL_ASIENTOS - COMPRAS_ESPERADAS,
    [`ningún comprador tiene dos compras (${compras.length} compras, ${compradores.size} compradores)`]:
      compras.length === compradores.size,
    [`el vuelo quedó ${estadoEsperado} (está ${vuelo.estado})`]: vuelo.estado === estadoEsperado,
  };

  for (const [descripcion, ok] of Object.entries(resultados)) {
    check(null, { [descripcion]: () => ok }, { fase: 'verificacion' });
    if (!ok) verificaciones_fallidas.add(1);
  }
}

// Código de error de la aplicación, o null si la respuesta no vino de ella (las respuestas
// propias de NGINX, como el 429 del rate limit, son HTML)
function codigoError(res) {
  const tipo = res.headers['Content-Type'] || '';
  if (!tipo.includes('application/json')) return null;

  try {
    return res.json('error') || null;
  } catch (_e) {
    return null;
  }
}

function sumar(mapa) {
  return Object.values(mapa || {}).reduce((total, cantidad) => total + cantidad, 0);
}

function parsearAsientos(texto) {
  const asientos = {};
  for (const parte of texto.split(',')) {
    const [tipo, cantidad] = parte.split(':').map((s) => s.trim());
    const n = parseInt(cantidad, 10);
    if (!tipo || isNaN(n) || n < 0) throw new Error(`ASIENTOS inválido: "${texto}"`);
    asientos[tipo] = n;
  }
  return asientos;
}
