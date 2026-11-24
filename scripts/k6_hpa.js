import http from 'k6/http';
import { check, sleep, fail } from 'k6';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';
const MODO = __ENV.MODO || 'hpa';
// Cantidad de vuelos fijos sobre los que opera la prueba HPA
const POOL = parseInt(__ENV.POOL || '20', 10);

export const peticiones_bloqueadas_429 = new Counter('peticiones_bloqueadas_429');
export const peticiones_permitidas_200 = new Counter('peticiones_permitidas_200');

// Configuraciones de escenarios según el modo
export const options =
  MODO === 'ratelimit'
    ? {
        // Modo Rate Limiting: ráfaga intensa (250 req/s) para forzar respuestas 429 del Ingress
        scenarios: {
          rate_limit_burst: {
            executor: 'constant-arrival-rate',
            rate: 250,
            timeUnit: '1s',
            duration: '15s',
            preAllocatedVUs: 50,
            maxVUs: 100,
          },
        },
        thresholds: {
          // Esperamos que el Ingress ataje el exceso con rate limiting
          peticiones_bloqueadas_429: ['count>100'],
        },
      }
    : {
        // Modo HPA: la carga sale del tráfico HTTP sobre un grupo fijo de POOL vuelos.
        // Antes cada POST creaba un vuelo nuevo que vivía 120 s; los latidos de Raft de cientos
        // de vuelos acumulados saturaban la CPU aunque no hubiera tráfico, y la prueba medía eso.
        setupTimeout: '60s',
        stages: [
          { duration: '15s', target: 8 },  // Calentamiento
          { duration: '40s', target: 24 }, // Rampa: supera el 40% de CPU y escala a 5 Pods
          { duration: '30s', target: 28 }, // Pico sostenido
          { duration: '35s', target: 4 },  // Baja de carga (el scale-down a 3 Pods termina después de k6)
        ],
        thresholds: {
          http_req_duration: ['p(95)<3000'],
          http_req_failed: ['rate<0.05'],
          // Desglose por endpoint en el resumen
          'http_req_duration{op:catalogo}': ['p(95)<3000'],
          'http_req_duration{op:reserva}': ['p(95)<3000'],
          'http_req_duration{op:health}': ['p(95)<3000'],
        },
      };

const headers = { 'Content-Type': 'application/json' };
const TIPOS = ['ventana', 'pasillo', 'entre_asientos'];

// Publica POOL vuelos una sola vez, antes de la carga. Cada corrida usa números de vuelo
// propios para no chocar con la idempotencia de una corrida anterior todavía viva.
export function setup() {
  if (MODO === 'ratelimit') return { vuelos: [] };

  const corrida = String(Date.now() % 100000).padStart(5, '0');
  const vuelos = [];

  for (let i = 1; i <= POOL; i++) {
    const body = JSON.stringify({
      aerolinea: 'K6POOL',
      numero_vuelo: `${corrida}${String(i).padStart(2, '0')}`,
      origen: 'EZE',
      destino: 'MAD',
      fecha_hora: '2026-12-01T10:00',
      tipo_avion: 'Boeing 787',
      // Tiene que sobrevivir a toda la prueba (~2 min) sin vencer
      tiempo_oferta_ms: 600000,
      asientos: { ventana: 200, pasillo: 200, entre_asientos: 200 },
    });

    let id = null;
    for (let intento = 0; intento < 10 && !id; intento++) {
      const res = http.post(`${BASE_URL}/vuelos`, body, { headers, tags: { fase: 'setup' } });
      if (res.status === 201 || res.status === 200) {
        id = res.json('vuelo.id');
      } else {
        sleep(0.5);
      }
    }
    if (!id) fail(`no se pudo publicar el vuelo ${i} del pool`);
    vuelos.push(id);
  }

  return { vuelos };
}

export default function (data) {
  const vuId = __VU;
  const iter = __ITER;
  const rand = Math.random();

  if (MODO === 'ratelimit') {
    // Pegar rápido a /health para probar la cuota del Ingress
    const res = http.get(`${BASE_URL}/health`);
    // Solo 429: un 503 no es el rate limit sino un Pod que no respondió, y tiene que fallar el check
    if (res.status === 429) {
      peticiones_bloqueadas_429.add(1);
    } else if (res.status === 200) {
      peticiones_permitidas_200.add(1);
    }

    check(res, {
      'status 200 o 429 (rate limited)': (r) => r.status === 200 || r.status === 429,
    });
    return;
  }

  // Modo HPA normal: mezcla de tráfico representativo del sistema
  if (rand < 0.20) {
    // 20%: Compra sobre un vuelo del pool (cada compra es un commit de Raft en la mayoría)
    const vueloId = data.vuelos[Math.floor(Math.random() * data.vuelos.length)];
    const compraBody = JSON.stringify({
      vuelo_id: vueloId,
      usuario_id: `user_k6_${vuId}_${iter}`,
      tipo_asiento: TIPOS[Math.floor(Math.random() * TIPOS.length)],
      idempotency_key: `k6-${vuId}-${iter}`,
    });
    const res = http.post(`${BASE_URL}/reservas`, compraBody, { headers, tags: { op: 'reserva' } });
    check(res, {
      'compra atendida (200, 409 o 410)': (r) => [200, 409, 410].includes(r.status),
    });
  } else if (rand < 0.65) {
    // 45%: Consultar catálogo de vuelos (lectura distribuida memoria + ETS)
    const res = http.get(`${BASE_URL}/vuelos`, { tags: { op: 'catalogo' } });
    check(res, {
      'catalogo 200': (r) => r.status === 200,
    });
  } else {
    // 35%: Health check (evalúa estado del Pod y BEAM)
    const res = http.get(`${BASE_URL}/health`, { tags: { op: 'health' } });
    check(res, {
      'health 200': (r) => r.status === 200,
    });
  }

  sleep(0.1 + Math.random() * 0.2);
}
