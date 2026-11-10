import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';
const MODO = __ENV.MODO || 'hpa';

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
        // Modo HPA: ráfaga controlada que satura CPU (> 40%) y escala Pods de 3 a 5 sin ahogar Docker
        stages: [
          { duration: '15s', target: 8 },  // Calentamiento
          { duration: '40s', target: 24 }, // Rampa para superar 40% de CPU y escalar a 5 Pods
          { duration: '30s', target: 28 }, // Pico sostenido con los 5 Pods activos
          { duration: '35s', target: 4 },  // Scale-down gradual a 3 Pods
        ],
        thresholds: {
          http_req_duration: ['p(95)<3000'],
          http_req_failed: ['rate<0.05'],
        },
      };

const headers = { 'Content-Type': 'application/json' };

export default function () {
  const vuId = __VU;
  const iter = __ITER;
  const rand = Math.random();

  if (MODO === 'ratelimit') {
    // Pegar rápido a /health para probar la cuota del Ingress
    const res = http.get(`${BASE_URL}/health`);
    if (res.status === 429 || res.status === 503) {
      peticiones_bloqueadas_429.add(1);
    } else if (res.status === 200) {
      peticiones_permitidas_200.add(1);
    }

    check(res, {
      'status 200 o 429/503 (rate limited)': (r) => r.status === 200 || r.status === 429 || r.status === 503,
    });
    return;
  }

  // Modo HPA normal: mezcla de tráfico representativo del sistema
  if (rand < 0.20) {
    // 20%: Publicar vuelos nuevos (ejecuta consenso Raft para arrancar réplicas)
    const aerolinea = `AERO_${vuId}`;
    const numVuelo = String(1000 + (iter % 800));
    const body = JSON.stringify({
      aerolinea: aerolinea,
      numero_vuelo: numVuelo,
      origen: 'EZE',
      destino: 'MAD',
      fecha_hora: '2026-12-01T10:00',
      tipo_avion: 'Boeing 787',
      tiempo_oferta_ms: 120000,
      asientos: {
        ventana: 10,
        pasillo: 10,
        entre_asientos: 10,
      },
    });

    const res = http.post(`${BASE_URL}/vuelos`, body, { headers });
    check(res, {
      'vuelo creado o existente (200 o 201)': (r) => r.status === 201 || r.status === 200,
    });

    // Si se creó o ya existía, intentamos una compra inmediata
    if (res.status === 201 || res.status === 200) {
      try {
        const json = JSON.parse(res.body);
        const vueloId = json.vuelo && json.vuelo.id;
        if (vueloId) {
          const compraBody = JSON.stringify({
            vuelo_id: vueloId,
            usuario_id: `user_k6_${vuId}_${iter}`,
            tipo_asiento: 'ventana',
          });
          const compraRes = http.post(`${BASE_URL}/reservas`, compraBody, { headers });
          check(compraRes, {
            'compra atendida (200, 409 o 410)': (r) => [200, 409, 410].includes(r.status),
          });
        }
      } catch (e) {
        // Ignorar errores de parseo transitorios
      }
    }
  } else if (rand < 0.65) {
    // 45%: Consultar catálogo de vuelos (lectura distribuida memoria + ETS)
    const res = http.get(`${BASE_URL}/vuelos`);
    check(res, {
      'catalogo 200': (r) => r.status === 200,
    });
  } else {
    // 35%: Health check (evalúa estado del Pod y BEAM)
    const res = http.get(`${BASE_URL}/health`);
    check(res, {
      'health 200': (r) => r.status === 200,
    });
  }

  sleep(0.1 + Math.random() * 0.2);
}
