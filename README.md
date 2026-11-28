# Levantar Vuelo — Plataforma Distribuida de Pasajes en Tiempo Real

> **Trabajo Práctico de Implementación de Arquitecturas de Software Concurrentes (IASC)**  
> **2C 2026 — Grupo 1**  
> Implementado en **Elixir / OTP 27** sobre la máquina virtual BEAM.

---

## 1. Descripción de la Arquitectura

Sistema concurrente y distribuido de reserva y compra de pasajes en ofertas de alta concurrencia y tiempo limitado. El sistema aplica una separación física de responsabilidades para satisfacer el teorema CAP según el tipo de dato:

* **Hot Path Transaccional (CP):**
  * **Inventario estrictamente decreciente y atómico:** Las compras descuentan cupos en firme (`:ventana`, `:pasillo`, `:entre_asientos`). No existen reservas pendientes ni sobreventas (*zero overbooking*).
  * **Functional Core determinista (`LevantarVuelo.Vuelo.Core`):** Máquina de estados pura sin efectos colaterales (timestamps e IDs inyectados desde la frontera), replicada por el log de consenso Raft.
  * **Consenso Raft propio y 100% en memoria (`LevantarVuelo.Raft`):** Cada vuelo activo tiene N réplicas (`RAFT_CLUSTER_SIZE`, 3 por defecto) en nodos distintos. Una compra se confirma recién cuando la tiene la mayoría; si cae la líder, otra réplica asume y el vuelo sigue vendiendo. Detalle en la decisión 16 de [`docs/decisiones-de-diseno.md`](docs/decisiones-de-diseno.md).
  * **Idempotencia transaccional:** Tolera reintentos de red sin cobros duplicados mediante `idempotency_key`.
  * **Imperative Shell (`LevantarVuelo.Vuelo`):** Cada réplica es un GenServer que ejecuta los efectos de Raft (timers, mensajes a las otras réplicas con `GenServer.cast/2`), aplica las entradas confirmadas sobre su `Core` y publica su ubicación en `:pg` (`:vuelos_activos`, `{:vuelo, id}` y `{:vuelo, id, réplica}`). Solo la líder tiene el temporizador de vencimiento de la oferta.
* **Cold Path de Catálogo e Históricos (AP):**
  * **Almacén en RAM (`LocalStore`):** Tablas `:ets` con concurrencia habilitada (`read_concurrency: true`, `write_concurrency: true`).
  * **Repositorios de Dominio:** Encapsulan el acceso a datos (`VuelosHistoricos`, `Suscripciones` y `Notificaciones`).
  * **Consistencia Eventual Fuerte (CvRDT):** Implementación de **G-Sets** para suscripciones y **2P-Sets (Two-Phase Sets)** para notificaciones ($\text{Pendientes} = \text{Recibidas} \setminus \text{Leídas}$).
* **Two-Step Fallback (HTTP 200 / 409 / 410 / 404):**
  * Cualquier consulta o intento de compra evalúa primero si el vuelo vive en memoria activa (`:pg`).
  * Si el vuelo agotó sus asientos o expiró, ejecuta un *Graceful Exit* volcando su instantánea al histórico. La API resuelve el fallback consultando `VuelosHistoricos` en ETS, respondiendo **HTTP 410 Gone** con el motivo de cierre (`:agotado` o `:expirado`) en lugar de un error de proceso colapsado.
* **Streaming en Tiempo Real (SSE):**
  * Patrón **Fan-out on Write**: eventos difundidos por `:pg` al bus `:cluster_eventos` y ruteados a conexiones abiertas vía `LevantarVuelo.SseRegistry`.
  * **Tópico acotado a la ruta (`{origen, destino}`):** El bus de eventos notifica exclusivamente a los interesados en la ruta. Las compras de pasajes son operaciones síncronas en el Hot Path sin eventos asíncronos residuales.

---

## 2. Requisitos según el Modo de Ejecución

El sistema puede ejecutarse en **3 modos** distintos según qué fase se quiera probar:

### Modo A — Local en Nodo Único (Fase 1)
* **Elixir 1.17+** y **Erlang/OTP 27**

### Modo B — Clúster Fijo de 3 Nodos con Docker Compose (Fases 2 y 3)
* **Docker** y **Docker Compose**
* `curl` y `jq` (para los scripts de prueba)

### Modo C — Clúster Elástico en Kubernetes con HPA y Rate Limiting (Fase 4)
* **Docker Desktop** (o Docker Engine en Linux) corriendo
* **`kind`** (Kubernetes in Docker): crea el clúster local de Kubernetes dentro de un contenedor Docker
* **`kubectl`**: cliente oficial de línea de comandos para operar el clúster
* **`k6`**: herramienta de carga para disparar el autoescalado horizontal (HPA) y probar el Rate Limiting (429)
* **`k9s`** *(opcional, recomendado)*: interfaz visual en terminal para monitorear en vivo CPU, memoria, logs y el escalado de Pods ($3 \to 5 \to 3$)

Instalación rápida de herramientas de Kubernetes en **macOS** (con Homebrew):
```bash
brew install kind kubectl k6 k9s jq
```

Instalación rápida en **Windows** (con `winget`):
```powershell
winget install Kubernetes.kind Kubernetes.kubectl GrafanaLabs.k6 Derailed.k9s jqlang.jq
```

---

## 3. Ejecución Local en Nodo Único (Sin Docker — Fase 1)

En la Fase 1 validamos toda la lógica de negocio, los actores OTP, el almacén ETS y la API HTTP en un **nodo único**:

### 3.1 Instalar dependencias y compilar
```bash
mix deps.get
mix compile
```

### 3.2 Correr la suite de pruebas automatizadas
Ejecuta los tests unitarios del Core, concurrencia masiva (carreras de 10 procesos por el último asiento), repositorios ETS y endpoints HTTP:
```bash
mix test
```

### 3.3 Iniciar el servidor localmente
Podés levantar el nodo en modo servidor directamente en el puerto `4000`:

#### Opción A: Modo interactivo con consola Elixir (IEx)
```bash
iex -S mix
```
Esto levanta todo el árbol de supervisión (Data Store ETS, supervisores de vuelos, registry SSE y servidor Bandit en `http://localhost:4000`) y te deja una terminal interactiva para inspeccionar el estado en vivo.

#### Opción B: Modo servidor en segundo plano / terminal
```bash
mix run --no-halt
```

### 3.4 Inspección visual con Erlang Observer (`:observer.start()`)
En desarrollo local podés abrir la interfaz gráfica de Observer para examinar el árbol de supervisores, el uso de memoria de la BEAM y las tablas ETS:
```elixir
iex -S mix
iex(1)> :observer.start()
```

---

## 4. Especificación de la API HTTP / REST y SSE

La API expone los siguientes endpoints sobre el puerto `4000` (o `4001..4003` en Docker):

| Método | Endpoint | Descripción | Parámetros / Body | Códigos HTTP |
| :--- | :--- | :--- | :--- | :--- |
| `POST` | `/alertas` | Registra interés de un usuario en una ruta y rango de fechas | JSON: `usuario_id`, `origen`, `destino`, `fecha_inicio`, `fecha_fin` (fechas `AAAA-MM-DD`) | `201 Created`, `400 Bad Request` |
| `GET` | `/alertas` | Consulta todas las rutas suscritas por un usuario | Query param: `?usuario_id=...` | `200 OK`, `400 Bad Request` |
| `POST` | `/vuelos` | Publica un nuevo vuelo con oferta por tiempo limitado. El `id` lo asigna el sistema a partir de aerolínea, número y fecha y hora | JSON: `aerolinea`, `numero_vuelo`, `origen`, `destino`, `tipo_avion`, `fecha_hora` (`AAAA-MM-DDTHH:MM`), `asientos`, `tiempo_oferta_ms` | `201 Created`, `200 OK` (reintento con los mismos datos), `409 Conflict`, `400 Bad Request`, `503 Service Unavailable` |
| `GET` | `/vuelos` | Catálogo unificado (memoria activa en RAM + histórico en ETS) | Query params opcionales: `aerolinea`, `numero_vuelo`, `origen`, `destino`, `estado` (`activo`\|`agotado`\|`expirado`), `min_ventana`, `min_pasillo`, `min_entre_asientos` | `200 OK` |
| `GET` | `/vuelos/:id` | Two-Step Fallback: memoria activa $\to$ histórico ETS $\to$ 404. Si el vuelo está activo pero su réplica no responde a tiempo, 503 | Path param: `:id` | `200 OK`, `404 Not Found`, `503 Service Unavailable` |
| `GET` | `/vuelos/:id/reservas` | Consulta el historial de compras de un vuelo. Two-Step Fallback: memoria activa $\to$ histórico ETS $\to$ 404. Si el vuelo está activo pero su réplica no responde a tiempo, 503 | Path param: `:id` | `200 OK`, `404 Not Found`, `503 Service Unavailable` |
| `POST` | `/reservas` | Compra atómica de uno o varios asientos, con descuento de stock e idempotencia | JSON: `vuelo_id`, `usuario_id`, `tipo_asiento` (un asiento) **o** `asientos` (varios, p. ej. `{"ventana": 2, "pasillo": 1}`; o lista `[{"tipo_asiento": ..., "cantidad": ...}]`). `tipo_asiento` es nulleable: `null` u omitido pide un asiento sin preferencia, `idempotency_key` (obligatoria: texto único por compra, el mismo al reintentar; sin ella responde `400 idempotency_key_requerida`) | `200 OK`, `409 Conflict`, `410 Gone`, `400 Bad Request`, `404 Not Found`, `503 Service Unavailable` |
| `GET` | `/notificaciones/stream` | Canal de streaming Server-Sent Events (SSE) | Query param: `?usuario_id=...` | `200 OK` (chunked), `400 Bad Request` |
| `GET` | `/health` | Sonda de vida (*Liveness Probe*) y telemetría en memoria de la BEAM (`schedulers`, `memoria_mb`, `procesos`, `nodos_conectados`) | — | `200 OK` |
| `GET` | `/health/ready` | Sonda de preparación (*Readiness Probe*): responde `200` recién cuando el Pod se unió a la malla Erlang (`libcluster`) | — | `200 OK`, `503 Service Unavailable` |

---

## 5. Guía de Pruebas y Smoke Test Manual con cURL (Local: Puerto 4000)

Con el servidor corriendo localmente (`mix run --no-halt` o `iex -S mix`), podés probar todos los flujos de negocio contra `http://localhost:4000`:

### 1. Registrar una alerta de ruta y rango de fechas (`POST /alertas`)
Registra el interés del usuario `pedro` en vuelos desde Buenos Aires (`EZE`) hacia Madrid (`MAD`) para el mes de noviembre de 2026:
```bash
curl -X POST http://localhost:4000/alertas \
  -H "Content-Type: application/json" \
  -d '{
    "usuario_id": "pedro",
    "origen": "EZE",
    "destino": "MAD",
    "fecha_inicio": "2026-11-01",
    "fecha_fin": "2026-11-30"
  }'
```
**Respuesta esperada (`201 Created`):**
```json
{
  "status": "alerta_creada",
  "usuario_id": "pedro",
  "ruta": {"origen": "EZE", "destino": "MAD"},
  "fecha_inicio": "2026-11-01",
  "fecha_fin": "2026-11-30"
}
```

---

### 1b. Consultar las alertas configuradas de un usuario (`GET /alertas`)
```bash
curl http://localhost:4000/alertas?usuario_id=pedro
```
**Respuesta esperada (`200 OK`):**
```json
{
  "usuario_id": "pedro",
  "alertas": [
    {
      "origen": "EZE",
      "destino": "MAD",
      "fecha_inicio": "2026-11-01",
      "fecha_fin": "2026-11-30"
    }
  ],
  "total": 1
}
```

---

### 2. Conectar al stream de eventos SSE (`GET /notificaciones/stream`)
Abrí una segunda terminal para observar las notificaciones en vivo del usuario `pedro`:
```bash
curl -N -H "Accept: text/event-stream" "http://localhost:4000/notificaciones/stream?usuario_id=pedro"
```
*(Quedará abierta recibiendo eventos en tiempo real y enviando pings periódicos).*

---

### 3. Publicar un nuevo vuelo (`POST /vuelos`)
Publica una oferta con tipo de avión, fecha y horario, 1 asiento de ventana y 1 de pasillo, con temporizador de 120 segundos:
```bash
curl -X POST http://localhost:4000/vuelos \
  -H "Content-Type: application/json" \
  -d '{
    "aerolinea": "AR",
    "numero_vuelo": "1234",
    "origen": "EZE",
    "destino": "MAD",
    "tipo_avion": "Boeing 737",
    "fecha_hora": "2026-11-15T14:30",
    "asientos": {"ventana": 1, "pasillo": 1, "entre_asientos": 0},
    "tiempo_oferta_ms": 120000
  }'
```
**Respuesta esperada (`201 Created`):**
```json
{
  "status": "vuelo_publicado",
  "vuelo": {
    "id": "VUE-4e693bfd3a065c7b",
    "aerolinea": "AR",
    "numero_vuelo": "1234",
    "origen": "EZE",
    "destino": "MAD",
    "tipo_avion": "Boeing 737",
    "fecha_hora": "2026-11-15T14:30",
    "tiempo_oferta_ms": 120000,
    "disponibles": {"ventana": 1, "pasillo": 1, "entre_asientos": 0},
    "asientos_iniciales": {"ventana": 1, "pasillo": 1, "entre_asientos": 0},
    "estado": "activo"
  }
}
```
*(En la terminal de SSE verás ingresar inmediatamente la alerta `vuelo_publicado` para el usuario `pedro` dado que la fecha del vuelo coincide con su mes de interés).*

**El `id` lo asigna el sistema.** Un vuelo se identifica por aerolínea, número de vuelo y fecha y hora de salida, y el `id` se deriva de esos tres datos; si el pedido trae un `id`, se ignora. El `id` de la respuesta es el que se usa después para comprar y consultar. También se puede buscar el vuelo por aerolínea y número: `GET /vuelos?aerolinea=AR&numero_vuelo=1234`.

**Reintentos.** Publicar otra vez el mismo vuelo (misma aerolínea, número y fecha y hora) con los mismos datos responde `200` con `"status": "vuelo_ya_publicado"` y el vuelo que ya existía, sin publicarlo dos veces. Con otros datos (otra ruta, otros asientos u otro tiempo de oferta) responde `409` (`vuelo_ya_existe`).

---

### 4. Consultar el catálogo unificado de vuelos (`GET /vuelos`)
```bash
curl http://localhost:4000/vuelos
```
**Respuesta esperada (`200 OK`):**
```json
{
  "total_activos": 1,
  "total_historicos": 0,
  "vuelos_activos": [
    {
      "id": "VUE-4e693bfd3a065c7b",
      "aerolinea": "AR",
      "numero_vuelo": "1234",
      "origen": "EZE",
      "destino": "MAD",
      "tipo_avion": "Boeing 737",
      "fecha_hora": "2026-11-15T14:30",
      "tiempo_oferta_ms": 120000,
      "disponibles": {"ventana": 1, "pasillo": 1, "entre_asientos": 0},
      "estado": "activo"
    }
  ],
  "vuelos_historicos": []
}
```

---

### 5. Compra atómica de asiento (`POST /reservas`)
Compra el asiento de ventana enviando una clave de idempotencia:
```bash
curl -X POST http://localhost:4000/reservas \
  -H "Content-Type: application/json" \
  -d '{
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "usuario_id": "carlos",
    "tipo_asiento": "ventana",
    "idempotency_key": "k-carlos-1"
  }'
```
**Respuesta esperada (`200 OK`):**
```json
{
  "status": "confirmada",
  "compra": {
    "id": "k-carlos-1",
    "usuario_id": "carlos",
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "asientos": {"ventana": 1},
    "solicitado": [{"tipo_asiento": "ventana", "cantidad": 1}],
    "timestamp": 1775775939000
  }
}
```

---

### 5b. Compra de varios asientos en un solo pedido
En lugar de `tipo_asiento` se puede enviar `asientos` con la cantidad por tipo. La compra es atómica: se confirman todos los asientos pedidos o ninguno.
```bash
curl -i -X POST http://localhost:4000/reservas \
  -H "Content-Type: application/json" \
  -d '{
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "usuario_id": "familia",
    "asientos": {"ventana": 1, "pasillo": 1},
    "idempotency_key": "k-familia-1"
  }'
```
Si hay cupo para todo, responde `200 OK` con `"asientos": {"ventana": 1, "pasillo": 1}` dentro de `compra`. En este recorrido la ventana ya fue vendida en el paso 5, así que responde `409 Conflict` sin comprar nada e informa el cupo vigente para elegir otra selección:
```json
{
  "error": "sin_cupo_del_tipo",
  "solicitado": [{"tipo_asiento": "ventana", "cantidad": 1}, {"tipo_asiento": "pasillo", "cantidad": 1}],
  "disponibles": {"ventana": 0, "pasillo": 1, "entre_asientos": 0},
  "mensaje": "No hay cupo para todos los asientos solicitados; no se compró ninguno. Elegir otra selección"
}
```

---

### 5c. Compra sin preferencia de asiento (`tipo_asiento` nulo)
`tipo_asiento` es nulleable: quien no tiene preferencia envía `"tipo_asiento": null` (o lo omite). Para combinarlo con tipos elegidos, `asientos` admite una lista de ítems con `tipo_asiento` y `cantidad`, por ejemplo `"asientos": [{"tipo_asiento": "ventana", "cantidad": 1}, {"tipo_asiento": null, "cantidad": 2}]`. El vuelo reserva primero los tipos elegidos y asigna los asientos sin preferencia del cupo que quede, empezando por `entre_asientos`, después `pasillo` y por último `ventana`. La respuesta informa en `asientos` los tipos realmente asignados y en `solicitado` el pedido original:
```json
{
  "status": "confirmada",
  "compra": {
    "id": "k-indeciso-1",
    "usuario_id": "indeciso",
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "solicitado": [{"tipo_asiento": null, "cantidad": 1}],
    "asientos": {"pasillo": 1},
    "timestamp": 1775775939000
  }
}
```
*(No está incluido en el recorrido numerado: con este vuelo se llevaría el pasillo del paso 8.)*

---

### 6. Verificación de idempotencia transaccional (Reintento de red)
Reenviar exactamente la misma petición con `idempotency_key: "k-carlos-1"`:
```bash
curl -X POST http://localhost:4000/reservas \
  -H "Content-Type: application/json" \
  -d '{
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "usuario_id": "carlos",
    "tipo_asiento": "ventana",
    "idempotency_key": "k-carlos-1"
  }'
```
**Respuesta esperada (`200 OK` idéntico sin decrementar stock extra):**
```json
{
  "status": "confirmada",
  "compra": {
    "id": "k-carlos-1",
    "usuario_id": "carlos",
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "asientos": {"ventana": 1},
    "solicitado": [{"tipo_asiento": "ventana", "cantidad": 1}],
    "timestamp": 1775775939000
  }
}
```

---

### 7. Rechazo por falta de cupo del tipo solicitado (`409 Conflict`)
Intentar comprar otro asiento de ventana cuando el stock de ventana ya es 0:
```bash
curl -i -X POST http://localhost:4000/reservas \
  -H "Content-Type: application/json" \
  -d '{
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "usuario_id": "lucia",
    "tipo_asiento": "ventana"
  }'
```
**Respuesta esperada (`409 Conflict`):**
```json
{
  "error": "sin_cupo_del_tipo",
  "solicitado": [{"tipo_asiento": "ventana", "cantidad": 1}],
  "disponibles": {"ventana": 0, "pasillo": 1, "entre_asientos": 0},
  "mensaje": "No hay cupo para todos los asientos solicitados; no se compró ninguno. Elegir otra selección"
}
```

---

### 8. Agotar el vuelo y verificar el Two-Step Fallback
Comprar el último asiento restante (`pasillo`):
```bash
curl -X POST http://localhost:4000/reservas \
  -H "Content-Type: application/json" \
  -d '{
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "usuario_id": "maria",
    "tipo_asiento": "pasillo",
    "idempotency_key": "k-maria-2"
  }'
```
Al llegar a 0 asientos totales, el actor del vuelo vuelca el snapshot final a `:vuelos_historicos` en ETS, emite el evento de cierre por `:pg` a los suscriptores de la ruta y finaliza ordenadamente con `{:stop, :normal}`.

#### A. Consulta de estado post-mortem (`GET /vuelos/:id`):
```bash
curl http://localhost:4000/vuelos/VUE-4e693bfd3a065c7b
```
**Respuesta esperada (`200 OK` desde ETS):**
```json
{
  "origen_datos": "historico_ets",
  "vuelo": {
    "id": "VUE-4e693bfd3a065c7b",
    "aerolinea": "AR",
    "numero_vuelo": "1234",
    "estado": "agotado",
    "disponibles": {"ventana": 0, "pasillo": 0, "entre_asientos": 0}
  }
}
```

#### B. Intento de compra sobre el vuelo cerrado (`410 Gone`):
```bash
curl -i -X POST http://localhost:4000/reservas \
  -H "Content-Type: application/json" \
  -d '{
    "vuelo_id": "VUE-4e693bfd3a065c7b",
    "usuario_id": "tarde",
    "tipo_asiento": "pasillo"
  }'
```
**Respuesta esperada (`410 Gone`):**
```json
{
  "error": "vuelo_finalizado",
  "motivo": "agotado",
  "mensaje": "El vuelo ya no acepta compras porque ha finalizado"
}
```

---

### 8b. Consultar el historial de compras del vuelo agotado (`GET /vuelos/:id/reservas`)

Con el vuelo ya cerrado en ETS, se puede auditar el registro completo de compras:

```bash
curl http://localhost:4000/vuelos/VUE-4e693bfd3a065c7b/reservas
```
**Respuesta esperada (`200 OK`):**
```json
{
  "origen_datos": "historico_ets",
  "vuelo": {
    "id": "VUE-4e693bfd3a065c7b",
    "aerolinea": "AR",
    "numero_vuelo": "1234",
    "estado": "agotado",
    "disponibles": {"ventana": 0, "pasillo": 0, "entre_asientos": 0},
    "compras": {
      "COMPRA-abc123": {
        "id": "COMPRA-abc123",
        "usuario_id": "pasajero_1",
        "asientos": {"ventana": 1},
        "timestamp": 1731670200000
      }
    }
  }
}
```

---

### 9. Consulta de un identificador inexistente (`404 Not Found`)
```bash
curl -i http://localhost:4000/vuelos/VUELO-FANTASMA-999
```
**Respuesta esperada (`404 Not Found`):**
```json
{
  "error": "vuelo_no_encontrado",
  "mensaje": "El identificador no corresponde a ningún vuelo activo ni histórico"
}
```

---

## 6. Herramientas de Prueba y Validación

Disponés de 3 vías adicionales para validar la solución completa:

1. **Script Bash automatizado:**
   ```bash
   ./scripts/smoke_test.sh
   # O especificando URL alternativa:
   ./scripts/smoke_test.sh http://localhost:4000
   ```
   También hay una prueba de concurrencia con varios compradores en consolas distintas (`carrera_publicar.sh` y `carrera_comprador.sh`). El uso de todos los scripts está en [`scripts/README.md`](./scripts/README.md).
2. **Colección de Postman:**
   Importar el archivo [`levantar_vuelo.postman_collection.json`](./levantar_vuelo.postman_collection.json) (v2.1). Cuenta con todas las peticiones numeradas en secuencia, cuerpos en formato `JSON` nativo y variables parametrizadas (`{{base_url}}`, `{{vuelo_id}}`).
3. **Cliente REST de VS Code / IDE:**
   Utilizar el archivo [`requests.http`](./requests.http) para disparar peticiones directamente desde el editor.

---

## 7. Despliegue con Docker Compose (Clúster Fijo de 3 Nodos — Fases 2 y 3)

Empaqueta el proyecto con el [`Dockerfile`](./Dockerfile) multi-etapa (Mix Release sobre OTP 27) y levanta 3 contenedores interconectados por `libcluster` (estrategia `Cluster.Strategy.Epmd`):

| Servicio | Nodo BEAM | Puerto HTTP Host |
| :--- | :--- | :--- |
| `nodo1` | `levantar_vuelo@nodo1` | `http://localhost:4001` |
| `nodo2` | `levantar_vuelo@nodo2` | `http://localhost:4002` |
| `nodo3` | `levantar_vuelo@nodo3` | `http://localhost:4003` |

```bash
# Iniciar clúster de 3 nodos
docker compose up -d --build

# Probar replicación AP (Fase 2) y resiliencia Raft con caída de nodo líder (Fase 3)
./scripts/cluster_test.sh
./scripts/cluster_resiliencia.sh

# Detener clúster
docker compose down
```

---

## 8. Despliegue en Kubernetes con Autoescalado (HPA) y Rate Limiting (Fase 4)

En la Fase 4 el sistema corre sobre un clúster local de Kubernetes (**`kind`**) expuesto en **`http://localhost:8080`** a través de un **NGINX Ingress Controller**. Los Pods utilizan la **misma imagen compilada por el [`Dockerfile`](./Dockerfile)** de la raíz (`levantar-vuelo:latest`), inyectada directamente dentro de `kind` sin necesidad de subirla a Docker Hub.

### 8.1 Qué hace cada archivo de la carpeta [`k8s/`](./k8s/)

| Archivo | Rol en la arquitectura |
| :--- | :--- |
| [`k8s/kind-config.yaml`](./k8s/kind-config.yaml) | Configura el nodo `control-plane` de `kind` con la etiqueta `ingress-ready=true` y mapea el puerto `80` del Ingress al puerto **`8080`** de tu máquina (`http://localhost:8080`). |
| [`k8s/ingress-nginx.yaml`](./k8s/ingress-nginx.yaml) | Manifiesto oficial del **NGINX Ingress Controller** para `kind` guardado localmente en el repo (evita depender de descargas externas). |
| [`k8s/metrics-server.yaml`](./k8s/metrics-server.yaml) | Instala **`metrics-server`** con `--kubelet-insecure-tls` y `--metric-resolution=15s` para recolectar CPU y memoria de los contenedores cada 15 segundos y alimentar al HPA y a `k9s`. |
| [`k8s/levantar-vuelo-complete.yaml`](./k8s/levantar-vuelo-complete.yaml) | Define en el namespace `levantar-vuelo`:<br>1. **Headless Service (`levantar-vuelo-headless`)**: publica las IPs DNS de los Pods (`publishNotReadyAddresses: true`) para que `libcluster` (`Cluster.Strategy.Kubernetes.DNS`) arme la malla Erlang.<br>2. **ClusterIP Service (`levantar-vuelo`)**: balancea el tráfico HTTP hacia los Pods en estado `Ready`.<br>3. **Deployment (`levantar-vuelo`)**: arranca con 3 réplicas, configura la BEAM para contenedores (`ERL_MAX_PORTS=65536`, `+S 2:2 +sbwt none`), fija `requests.cpu: 100m` / `limits.cpu: 300m` y separa `livenessProbe` (`/health`) de `readinessProbe` (`/health/ready`).<br>4. **HorizontalPodAutoscaler (`levantar-vuelo-hpa`)**: escala automáticamente entre **3 y 5 Pods** cuando la utilización promedio de CPU supera el `40%`, y desescala de a 1 Pod cada 25s tras 45s de enfriamiento. |
| [`k8s/ingress.yaml`](./k8s/ingress.yaml) | Configura el Ingress en `localhost:8080` con **Rate Limiting nativo en NGINX** (`limit-rps: "150"`, `limit-burst-multiplier: "5"`; el exceso se rechaza con `429`, configurado con `limit-req-status-code` en el ConfigMap del controlador, en `ingress-nginx.yaml`) y desactiva el buffering (`proxy-buffering: "off"`) para streaming SSE. |
| [`k8s/ingress-pruebas.yaml`](./k8s/ingress-pruebas.yaml) | Ingress opcional para pruebas de carga: mismo balanceo, sin rate limit, solo en `pruebas.localhost:8080`. Lo usa `scripts/k6_flash_sale.js`; `up.sh` no lo aplica. |
| [`k8s/up.sh`](./k8s/up.sh) y [`k8s/down.sh`](./k8s/down.sh) | Automatizan de punta a punta la creación del clúster, el `docker build`, la carga de la imagen en `kind`, el despliegue de todos los manifiestos y el apagado limpio. |

### 8.2 Levantar el clúster de Kubernetes (un solo comando)

*(Si tenías `docker compose` o `mix run` prendidos, cerralos antes para liberar recursos).*

```bash
./k8s/up.sh
```

Una vez que termina, deja configurado el contexto de `kubectl` en el namespace `levantar-vuelo`. Podés abrir el monitor visual en otra consola con:

```bash
k9s
```
*(Comandos útiles dentro de `k9s`: `:pods` para ver los Pods con su `%CPU` y `MEM`, `:hpa` para ver el autoescalador, `l` sobre un Pod para ver sus logs `[Raft]` en vivo, `Ctrl+D` sobre un Pod para matarlo y ver el auto-healing).*

### 8.3 Probar todos los casos funcionales y de resiliencia sobre Kubernetes

Todos los scripts del proyecto funcionan directamente contra el Ingress de Kubernetes pasando `http://localhost:8080`:

```bash
# 1. Flujo funcional completo (44 verificaciones: alertas, publicación, compras, histórico, vencimiento y SSE)
./scripts/integracion.sh --misma-consola http://localhost:8080

# 2. Carrera de concurrencia por asientos
./scripts/carrera.sh mezclados --misma-consola http://localhost:8080

# 3. Suite de Caos y Resiliencia en Kubernetes (concurrencia, partición Anti-Entropy,
#    migración SSE y muerte real del Pod Líder Raft con kubectl delete pod + auto-healing)
./scripts/k8s_resiliencia.sh
```

### 8.4 Probar el Autoescalado Horizontal (HPA) y el Rate Limiting con `k6`

Con `k9s` abierto en `:pods` o `:hpa` en una terminal, ejecutá en otra:

```bash
# Prueba 1: Autoescalado HPA (sube la carga de CPU -> escala de 3 a 5 Pods -> frena -> vuelve a 3 Pods)
k6 run scripts/k6_hpa.js

# Prueba 2: Rate Limiting en el Ingress NGINX (ráfaga de 250 req/s -> ~80% 200 OK y ~20% bloqueadas con 429)
MODO=ratelimit k6 run scripts/k6_hpa.js
```

### 8.5 Conceptos Clave de la Arquitectura en Kubernetes

* **Servidor Web (Bandit vs NGINX):**
  * La aplicación sigue corriendo sobre el servidor nativo **Bandit** (`lib/levantar_vuelo/web_supervisor.ex`) en el puerto `4000` de cada Pod.
  * **NGINX Ingress Controller** se utiliza exclusivamente como puerta de entrada perimetral en `http://localhost:8080`, aplicando Rate Limiting L7 (`150 req/s`) y balanceando peticiones solo hacia los Pods que hayan superado `GET /health/ready`.
* **Multi-Raft y Sharding (3 Réplicas fijas por vuelo):**
  * Cada vuelo mantiene un grupo Raft estricto de **3 réplicas** (`cluster_size: 3`), independientemente de si el clúster escala a 5 o más Pods.
  * El autoescalado distribuye los vuelos entre los Pods disponibles (*sharding*), reduciendo la presión de CPU/memoria y manteniendo el quórum mínimo en 2/3 sin penalizaciones de latencia de red.
* **Mecánica de Scale-Down y Protección de Quórum (~2 minutos):**
  * Al terminar un pico de carga, el HPA no destruye los Pods de inmediato. Aplica una ventana de enfriamiento de **45 segundos** (`stabilizationWindowSeconds: 45`) y luego retira **1 solo Pod cada 25 segundos**.
  * Este retraso total de ~2 minutos garantiza que la líder de cada vuelo disponga de tiempo suficiente para detectar la réplica ausente, reubicarla en otro Pod sobreviviente mediante [`nodo_destino_recreacion/2`](./lib/levantar_vuelo/vuelo.ex) y sincronizar su log antes de que se apague el siguiente Pod.

### 8.6 Apagar y eliminar el clúster de Kubernetes

```bash
./k8s/down.sh
```
