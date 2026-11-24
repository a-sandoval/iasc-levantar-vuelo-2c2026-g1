# Scripts de prueba

Scripts para probar el sistema a mano contra un servidor en ejecución.

| Script | Para qué sirve | Requiere |
| :--- | :--- | :--- |
| [`smoke_test.sh`](./smoke_test.sh) | Recorre todos los casos de uso de la API, uno por uno | `curl`, `jq` |
| [`integracion.sh`](./integracion.sh) | Recorre el flujo completo y verifica cada respuesta | `curl` |
| [`cluster_test.sh`](./cluster_test.sh) | Verifica la replicación distribuida AP entre 3 nodos (Fase 2) | `curl`, `jq` |
| [`cluster_resiliencia.sh`](./cluster_resiliencia.sh) | Concurrencia cruzada, caída real de un nodo Docker (`docker stop/start`), migración SSE y caída del nodo líder de un vuelo (Raft, Fase 3) | `curl`, `docker`, `jq` |
| [`k8s_resiliencia.sh`](./k8s_resiliencia.sh) | Resiliencia, partición, migración SSE y muerte real del Pod líder (`kubectl delete pod`) con auto-healing sobre Kubernetes (Fase 4) | `curl`, `kubectl`, `jq` |
| [`k6_hpa.js`](./k6_hpa.js) | Prueba de carga con `k6` para disparar el HPA (3 -> 5 -> 3 Pods) y verificar Rate Limiting (429) en el Ingress NGINX | `k6` |
| [`k6_flash_sale.js`](./k6_flash_sale.js) | Flash sale con `k6`: 1000 compradores a la vez contra un vuelo de 100 asientos; verifica que no se venda de más y mide la espera | `k6` |
| [`flash_sale.sh`](./flash_sale.sh) | Flash sale con un solo comando: prepara el clúster y corre `k6_flash_sale.js` con 1000 compradores | `kubectl`, `k6`, `curl`, `jq` |
| [`flash_sale_sobrecarga.sh`](./flash_sale_sobrecarga.sh) | Flash sale con 3000 compradores: reproduce la caída por memoria (hoy falla), muestra un diagnóstico y deja el clúster sano | `kubectl`, `k6`, `curl`, `jq` |
| [`caida.sh`](./caida.sh) | Mata una réplica de un vuelo y verifica que el vuelo sigue sin perder ventas | `curl`, `elixir` |
| [`ver_notificaciones.sh`](./ver_notificaciones.sh) | Muestra en vivo las notificaciones de un usuario | `curl` |
| [`carrera.sh`](./carrera.sh) | Lanza una prueba de concurrencia completa con un solo comando | `curl` |
| [`carrera_publicar.sh`](./carrera_publicar.sh) | Publica el vuelo de la prueba de concurrencia y verifica el resultado | `curl` |
| [`carrera_comprador.sh`](./carrera_comprador.sh) | Un comprador que compite por los asientos de ese vuelo | `curl` |

## Antes de empezar

**1. Levantar el servidor** en una consola y dejarlo corriendo (puerto 4000):

```bash
mix run --no-halt
```

Con un solo nodo, cada vuelo tiene una sola réplica Raft: sin distribución, `RAFT_CLUSTER_SIZE` vale 1 por defecto, porque publicar exige tantos nodos conectados como réplicas. Alcanza para todos los scripts salvo `caida.sh`, que necesita varias réplicas: ver [su sección](#caidash-una-réplica-que-se-cae). Los scripts de clúster usan los 3 nodos de Docker ([`cluster_test.sh` y `cluster_resiliencia.sh`](#clúster-docker-de-3-nodos)).

**2. Ejecutar los scripts con bash**, desde la raíz del proyecto, en otra consola.

En Linux, macOS o Git Bash:

```bash
./scripts/smoke_test.sh
```

En PowerShell hay que llamar a Git Bash por su ruta, porque `bash` a secas suele abrir WSL:

```powershell
& "C:\Program Files\Git\bin\bash.exe" scripts/smoke_test.sh
```

Los ejemplos de este documento usan la forma corta (`./scripts/...`); en PowerShell se reemplaza por la de arriba.

**3. Todos los scripts aceptan la URL del servidor como último argumento.** Si se omite, usan `http://localhost:4000`. Para probar contra un nodo del `docker compose`, pasar por ejemplo `http://localhost:4001`.

## `smoke_test.sh`: recorrido de la API

Ejecuta en orden los casos de uso y muestra el JSON de cada respuesta.

```bash
./scripts/smoke_test.sh [HOST]
```

Necesita `jq` para formatear las respuestas. En Windows se instala con `winget install jqlang.jq` (después hay que abrir una consola nueva).

| Pasos | Qué prueba |
| :--- | :--- |
| 1 y 1b | Crear una alerta y listarla |
| 2 a 4 | Publicar un vuelo, comprar un asiento y reintentar con la misma `idempotency_key` |
| 5 a 7 | Agotar el vuelo, intentar comprar después (410) y consultarlo en el histórico |
| 8 a 11 | Vuelo con oferta de 2 segundos: vence, llegan los avisos por SSE y ya no se puede comprar |
| 12 a 15 | Compra de varios asientos en un pedido, y rechazo sin compra parcial cuando falta cupo |
| 16 y 17 | Compra sin preferencia de asiento (`tipo_asiento` nulo) del último asiento |

El script no verifica las respuestas: cada título indica qué se espera (por ejemplo "espera 409") y hay que compararlo a ojo con lo que se imprime. Siempre termina con "finalizado con éxito", aunque alguna respuesta no sea la esperada.

Se puede ejecutar varias veces seguidas: los identificadores de vuelo incluyen la hora.

## `integracion.sh`: flujo completo con verificación

Recorre todo el sistema de punta a punta y verifica cada respuesta. A diferencia de `smoke_test.sh`, no hay que comparar nada a ojo: cada paso informa `OK` o `FALLA`.

```bash
./scripts/integracion.sh [--misma-consola] [--cerrar] [HOST]
```

Por defecto abre una ventana de consola por usuario (`pedro`, `martin`, `sofia` y, al final, `lucia`), donde se ven llegar sus notificaciones en vivo, y deja en la consola principal el avance de las verificaciones. Si el servidor no está corriendo en `http://localhost:4000`, lo levanta en otra ventana.

| Opción | Efecto |
| :--- | :--- |
| `--misma-consola` | No abre ventanas: todo corre en la consola actual |
| `--cerrar` | Las ventanas de los usuarios se cierran solas al terminar; sin esta opción quedan abiertas hasta presionar una tecla |

Abrir ventanas solo funciona en Windows (Git Bash); en Linux y macOS se usa siempre `--misma-consola` y el servidor hay que levantarlo a mano.

| Etapa | Qué verifica |
| :--- | :--- |
| 1. Alertas | Cuatro usuarios crean alertas (dos coinciden con los vuelos y dos no); se rechazan fechas inexistentes o invertidas |
| 2. Publicación | Publicar un vuelo; el reintento devuelve el mismo vuelo; se rechazan el mismo vuelo con otros datos, el vuelo sin asientos y la fecha mal formada |
| 3. Compras | Un asiento, reintento con la misma `idempotency_key`, key usada por otro usuario, tipo inexistente, pedido de varios asientos rechazado sin compra parcial, lista con tipos elegidos y sin preferencia, y compra del último asiento |
| 4. Vuelo agotado | Consulta desde el histórico, compra rechazada, reintento que sigue devolviendo la compra original, vuelo inexistente |
| 5. Vencimiento | Un vuelo con oferta de 3 segundos: se compra un asiento, vence, queda cupo sin vender y ya no se puede comprar |
| 6. Notificaciones | Quién recibió avisos por SSE de los dos vuelos: conectado desde el inicio, conectado al final (avisos pendientes), y los dos usuarios cuya alerta no coincide |

Salida (resumida):

```
=== 3. Compras ===
  OK     carlos compra una ventana
  OK     el reintento de carlos devuelve la misma compra
  OK     pedir 2 ventanas + 1 pasillo con una sola ventana se rechaza
  ...
=== Resultado ===
OK: pasaron las 44 verificaciones
```

Si algo no coincide, la línea dice qué se esperaba y qué se obtuvo, y el script termina con código de salida 1:

```
  FALLA  carlos compra una ventana (esperaba: 200 2, obtuvo: 200 1)
```

Las fechas se calculan a partir del día en que se ejecuta, y los usuarios y vuelos llevan un sufijo distinto en cada corrida, así que se puede repetir sin reiniciar el servidor. Tarda unos 10 segundos.

## `caida.sh`: una réplica que se cae

Mata una réplica de un vuelo y verifica que el vuelo sigue atendiendo sin perder ventas ni vender de más. Si la réplica era la líder, las otras eligen una nueva; la réplica muerta la reinicia el supervisor, vuelve vacía y se pone al día con la líder.

```bash
./scripts/caida.sh [NODO] [HOST]
```

La réplica se mata conectándose al nodo del servidor, así que **el servidor tiene que estar levantado con nombre**. Además, con un solo nodo hay que pedir que las 3 réplicas de cada vuelo se creen en ese nodo con `RAFT_MISMO_NODO=true`:

```bash
RAFT_MISMO_NODO=true elixir --sname levantar_vuelo -S mix run --no-halt
```

Sin `RAFT_MISMO_NODO`, cada vuelo tiene una sola réplica: si se la mata, vuelve vacía y no queda ninguna líder que la ponga al día, así que el vuelo deja de vender (es el límite de "menos nodos que réplicas" de la decisión 16 de [`decisiones-de-diseno.md`](../docs/decisiones-de-diseno.md)).

`NODO` es ese nombre (por defecto `levantar_vuelo`). En Windows, si no hay ningún servidor en el puerto 4000, el script lo levanta así en otra ventana. Si el servidor ya está corriendo sin nombre o sin `RAFT_MISMO_NODO` (por ejemplo con `mix run --no-halt`), hay que detenerlo y volver a levantarlo como arriba.

También se puede correr contra el clúster Docker, donde cada réplica está en un nodo distinto y no hace falta `RAFT_MISMO_NODO`:

```bash
./scripts/caida.sh nodo1 http://localhost:4001
```

| Etapa | Qué verifica |
| :--- | :--- |
| A. Caída sin carga | Publica un vuelo, hace dos compras y mata una réplica. El vuelo vuelve a atender con el mismo cupo y las mismas compras, el reintento con la misma `idempotency_key` devuelve la compra original, y se puede seguir comprando |
| B. Caídas bajo carga | Un comprador compra sin parar mientras se matan réplicas 3 veces. Los pedidos que encuentran el vuelo sin líder (503) se reintentan con la misma key. Al final, lo vendido según el servidor coincide con lo confirmado al comprador |

Termina con `OK: pasaron las 15 verificaciones` o con `ERROR` y código de salida 1.

Prueba la caída de una réplica. La caída de un nodo entero la prueba [`cluster_resiliencia.sh`](#cluster_resilienciash-resiliencia-y-caída-de-nodos-en-docker).

El script usa [`matar_vuelo.exs`](./matar_vuelo.exs), que también se puede ejecutar a mano para tirar una réplica de cualquier vuelo activo:

```bash
elixir --sname cliente scripts/matar_vuelo.exs levantar_vuelo ID_DEL_VUELO
```

## `ver_notificaciones.sh`: notificaciones de un usuario en vivo

Se conecta al stream de un usuario y muestra una línea por cada notificación que recibe. Queda conectado hasta cortarlo con Ctrl+C.

```bash
./scripts/ver_notificaciones.sh USUARIO [HOST]
```

```
Notificaciones de pedro (http://localhost:4000)

12:09:26  vuelo_publicado  VUE-OFERTA-10
12:09:28  vuelo_cerrado  VUE-OFERTA-10  (expirado)
```

Sirve para dejar abierto en una consola mientras se usa cualquier otra prueba (Postman, `requests.http`, la carrera). `integracion.sh` lo usa para las ventanas de los usuarios.

## Prueba de concurrencia

Varios compradores, cada uno en su consola, compiten por los asientos de un mismo vuelo. Al cerrar el vuelo se verifica que no se haya vendido ningún asiento de más.

Hay dos formas de correrla: con `carrera.sh`, que arma todo solo, o a mano con `carrera_comprador.sh` y `carrera_publicar.sh`, para elegir los compradores y el cupo.

### Todo con un comando: `carrera.sh`

```bash
./scripts/carrera.sh [ESCENARIO] [--misma-consola] [--cerrar] [HOST]
```

Abre una ventana de consola por comprador, publica el vuelo y muestra el resultado en la consola desde la que se ejecutó. Si el servidor no está corriendo en `http://localhost:4000`, lo levanta en otra ventana y espera a que responda (la primera vez puede tardar, porque compila).

| Escenario | Qué muestra |
| :--- | :--- |
| `mezclados` (por defecto) | Tres compradores con pedidos de tipos distintos; el vuelo se agota |
| `rechazos` | Pedidos grandes y poco cupo: se ven los rechazos y cómo cada comprador achica su pedido |
| `vencimiento` | Más asientos de los que se llegan a comprar: el vuelo cierra por tiempo |
| `sobrantes` | Nadie quiere un tipo de asiento: el vuelo cierra por tiempo y quedan asientos sin vender |

| Opción | Efecto |
| :--- | :--- |
| `--misma-consola` | No abre ventanas: los compradores corren en segundo plano en la misma consola |
| `--cerrar` | Las ventanas de los compradores se cierran solas al terminar; sin esta opción quedan abiertas hasta presionar una tecla |

Ejemplos:

```bash
./scripts/carrera.sh
./scripts/carrera.sh rechazos
./scripts/carrera.sh vencimiento --misma-consola
```

Abrir ventanas solo funciona en Windows (Git Bash); en Linux y macOS se usa siempre `--misma-consola` y el servidor hay que levantarlo a mano. La ventana del servidor queda abierta al terminar la prueba: se cierra a mano cuando ya no se necesita.

### A mano, consola por consola

**1. Abrir una consola por comprador.** Cada uno queda esperando a que el vuelo exista:

```bash
./scripts/carrera_comprador.sh ana carrera1 ventana:2,pasillo:1
```

```bash
./scripts/carrera_comprador.sh beto carrera1 ventana:1,cualquiera:2
```

**2. En otra consola, publicar el vuelo.** En ese momento arrancan todos los compradores a la vez:

```bash
./scripts/carrera_publicar.sh carrera1 6,6,3
```

El identificador del vuelo (`carrera1`) tiene que ser el mismo en todas las consolas. Para repetir la prueba hay que usar uno nuevo (`carrera2`, ...), porque un identificador ya usado no se puede volver a publicar mientras el servidor siga corriendo.

### `carrera_comprador.sh`

```bash
./scripts/carrera_comprador.sh NOMBRE NUMERO_VUELO [PEDIDO] [HOST]
```

| Argumento | Significado |
| :--- | :--- |
| `NOMBRE` | Usuario con el que compra |
| `NUMERO_VUELO` | Número del vuelo por el que compite (aerolínea `CARRERA`). Lo busca en el catálogo para conocer su `id`, que asigna el sistema |
| `PEDIDO` | Asientos que pide en cada compra (por defecto `1`) |

Formas de `PEDIDO`:

| Ejemplo | Qué pide en cada compra |
| :--- | :--- |
| `1` | 1 asiento de cualquier tipo |
| `3` | 3 asientos de cualquier tipo |
| `ventana:2` | 2 ventanas |
| `ventana:2,pasillo:1` | 2 ventanas y 1 pasillo |
| `ventana:1,cualquiera:2` | 1 ventana y 2 de cualquier tipo |

Los tipos válidos son `ventana`, `pasillo`, `entre_asientos` y `cualquiera` (sin preferencia). En el pedido HTTP, `cualquiera` se envía como `tipo_asiento` nulo.

El comprador repite su pedido sin parar. Cada pedido es todo o nada:

- Si el servidor lo rechaza por falta de cupo (409), achica el pedido a lo que queda disponible y sigue.
- Si ya no queda nada de lo que busca, termina.
- Si el vuelo cerró (410), termina.

Al final informa cuántos asientos compró, en cuántos pedidos, y cuántos pedidos le rechazaron.

### `carrera_publicar.sh`

```bash
./scripts/carrera_publicar.sh NUMERO_VUELO [ASIENTOS] [OFERTA_MS] [HOST]
```

| Argumento | Significado | Por defecto |
| :--- | :--- | :--- |
| `NUMERO_VUELO` | Número del vuelo a publicar, de la aerolínea `CARRERA` (el `id` lo asigna el sistema) | |
| `ASIENTOS` | Cupo como `ventana,pasillo,entre_asientos`; un solo número publica esa cantidad de cada tipo | `10,10,10` |
| `OFERTA_MS` | Duración de la oferta en milisegundos | `60000` |

Publica el vuelo, espera a que cierre y muestra el resultado:

```
=== Resultado ===
Cierre del vuelo: agotado
Pedidos confirmados por usuario:
      1 ana
      2 beto
Tipo              Publicado    Vendido   Sin vender
ventana                   6          6            0
pasillo                   6          6            0
entre_asientos            3          3            0
OK: se agotó y se vendieron exactamente los asientos publicados de cada tipo
```

Termina con `OK` si, en cada tipo, lo vendido más lo que quedó sin vender coincide con lo publicado (y, si el vuelo se agotó, si no quedó ninguno). Si no, termina con `ERROR` y código de salida 1.

### Escenarios para probar

**Agotamiento con tipos mezclados.** Tres consolas de compradores y una que publica:

```bash
./scripts/carrera_comprador.sh ana carrera1 ventana:2,pasillo:1
./scripts/carrera_comprador.sh beto carrera1 ventana:1,cualquiera:2
./scripts/carrera_comprador.sh caro carrera1 3
./scripts/carrera_publicar.sh carrera1 6,6,3
```

**Rechazos por falta de cupo.** Con pedidos grandes y poco cupo, los últimos pedidos no entran completos y se ve cómo cada comprador achica el suyo:

```bash
./scripts/carrera_comprador.sh ana carrera2 3
./scripts/carrera_comprador.sh beto carrera2 4
./scripts/carrera_publicar.sh carrera2 9,8,8
```

**Cierre por vencimiento.** Se publican muchos más asientos de los que se llegan a comprar en el tiempo de oferta:

```bash
./scripts/carrera_comprador.sh ana carrera3 1
./scripts/carrera_comprador.sh beto carrera3 2
./scripts/carrera_publicar.sh carrera3 2000 3000
```

**Sobran asientos de un tipo.** Si todos los compradores piden tipos concretos y nadie quiere alguno de los publicados, los compradores terminan cuando se quedan sin opciones y el vuelo cierra recién al vencer la oferta. Conviene acortarla:

```bash
./scripts/carrera_comprador.sh ana carrera4 ventana:2
./scripts/carrera_comprador.sh beto carrera4 ventana:1,pasillo:1
./scripts/carrera_publicar.sh carrera4 4 6000
```

### Si algo no arranca

- **El comprador queda en "Esperando a que se publique el vuelo".** Es lo normal hasta que se ejecuta `carrera_publicar.sh` con el mismo `NUMERO_VUELO` y contra el mismo servidor. También queda así si el servidor no está corriendo.
- **"No se pudo publicar (HTTP 409)".** Ese `NUMERO_VUELO` ya se usó con otros datos: elegir otro.
- **"No se pudo publicar (HTTP 000)".** El servidor no responde en esa URL.
- **El publicador queda en "Esperando a que el vuelo cierre".** No hay compradores que agoten el vuelo; cierra solo al vencer la oferta.

---

## Clúster Docker de 3 nodos

`cluster_test.sh` y `cluster_resiliencia.sh` corren contra los 3 nodos de [`docker-compose.yml`](../docker-compose.yml) (`nodo1`, `nodo2` y `nodo3`, en los puertos 4001, 4002 y 4003). Cada vuelo publicado tiene una réplica Raft en cada nodo.

```bash
docker compose up -d --build
```

```bash
docker compose down
```

Los dos scripts aceptan las URL de los nodos como argumentos; si se omiten, usan `http://localhost:4001`, `http://localhost:4002` y `http://localhost:4003`. En Windows, `jq` se instala con `winget install jqlang.jq`.

## `cluster_test.sh`: replicación del data store (Fase 2)

Verifica la replicación de datos en tiempo real y la convergencia CvRDT entre los 3 nodos:

```bash
./scripts/cluster_test.sh [NODE1_URL] [NODE2_URL] [NODE3_URL]
```

| Paso | Qué verifica |
| :--- | :--- |
| 1. Conectividad | Los 3 nodos están activos y enlazados |
| 2. Replicación G-Set de alertas | Una alerta creada en el nodo 1 se consulta de inmediato en los nodos 2 y 3 |
| 3. Despacho reactivo SSE | Con el stream de notificaciones abierto en el nodo 2, se publica un vuelo en el nodo 1 y llega en vivo el evento `vuelo_publicado` |
| 4. Compras y cierre | Se compra el cupo desde el nodo 3, llega el aviso `vuelo_cerrado` al nodo 2, y los nodos 1 y 2 responden desde el histórico (`historico_ets`) con 410 a compras posteriores |

## `cluster_resiliencia.sh`: resiliencia y caída de nodos en Docker

Detiene y vuelve a levantar contenedores reales, así que necesita `docker` además de `curl` y `jq`:

```bash
./scripts/cluster_resiliencia.sh [NODE1_URL] [NODE2_URL] [NODE3_URL]
```

| Escenario | Qué verifica |
| :--- | :--- |
| 1. Concurrencia cruzada | Publica un vuelo con 9 asientos en el nodo 1 y compran 3 asientos a la vez desde los 3 nodos. Las compras pasan por la líder del vuelo, que las serializa: el vuelo se agota exactamente, sin sobreventa |
| 2. Caída de un nodo y anti-entropy (Fase 2) | `docker stop nodo3`, se crea una alerta y se cierra un vuelo en los otros nodos, `docker start nodo3`. El nodo vuelto recupera la alerta y el histórico por anti-entropy y responde 410 a compras sobre el vuelo cerrado |
| 3. Migración de sesión SSE | Un usuario recibe una notificación pendiente en el nodo 3; la marca de leída se replica, y al reconectarse al nodo 2 no la recibe de nuevo |
| 4. Caída del nodo líder (Raft, Fase 3) | Publica un vuelo de 10 ventanas y compran dos usuarios. Busca en qué nodo está la réplica líder y detiene ese contenedor: otra réplica asume, se sigue comprando y ninguna compra se pierde. Al volver el contenedor, la líder nueva recrea la réplica que faltaba, que se pone al día y sale de `recovering`, y se puede comprar también desde ese nodo |

El escenario 4 muestra las réplicas del vuelo en cada momento (nodo, rol, si está en `recovering`, ventanas y compras), consultándolas con `docker exec ... rpc`:

```
Réplicas con nodo1 caído:
nodo3@nodo3 follower recovering=false ventana=7 compras=3
nodo2@nodo2 leader recovering=false ventana=7 compras=3
```

Termina con `TODAS LAS PRUEBAS DE RESILIENCIA EN CLÚSTER PASARON EXITOSAMENTE.` o con `[FALLA]` y código de salida 1. Si falla con un contenedor detenido, el script lo vuelve a levantar antes de salir.

---

## Clúster Kubernetes (`kind` + NGINX Ingress + HPA, Fase 4)

Levantar y apagar el clúster local `kind` (mapeado en `http://localhost:8080`):

```bash
./k8s/up.sh
```

```bash
./k8s/down.sh
```

Todos los scripts de integración y concurrencia funcionan directamente contra el Ingress de Kubernetes pasando `http://localhost:8080` como URL:

```bash
./scripts/smoke_test.sh http://localhost:8080
./scripts/integracion.sh --misma-consola http://localhost:8080
./scripts/carrera.sh mezclados --misma-consola http://localhost:8080
```

### `k8s_resiliencia.sh`: resiliencia, caos y auto-healing en Kubernetes

Equivalente nativo en Kubernetes de `cluster_resiliencia.sh`, usando `kubectl` y el Ingress (`http://localhost:8080`):

```bash
./scripts/k8s_resiliencia.sh [INGRESS_URL]
```

Ejecuta 4 fases de pruebas de caos e inyección de fallas en caliente:

| Escenario | Mecánica técnica y qué verifica |
| :--- | :--- |
| **1. Concurrencia cruzada** | Publica un vuelo con 9 asientos y lanza 3 compras paralelas a través del Ingress; balanceadas entre los Pods, se agota sin sobreventa (0 sobreventas). |
| **2. Aislamiento de Pod y Anti-Entropy** | Desconecta el 3er Pod de la malla Erlang (`Node.disconnect/1`), crea una alerta y agota un vuelo en la mayoría (2/3). Al reconectar (`Node.connect/1`), el evento `:nodeup` dispara automáticamente el handshake Anti-Entropy ETS; verifica que el Pod aislado recupere la alerta y el histórico (`410 Gone`). |
| **3. Migración de sesión SSE** | Simula la caída de una conexión SSE con notificaciones pendientes y su reconexión a través del balanceador; verifica que el tombstone del CRDT 2P-Set replicado evite la entrega de notificaciones duplicadas. |
| **4. Muerte real del Pod líder y Auto-Healing** | 1. Localiza qué Pod físico aloja la réplica líder del vuelo consultando `:pg`.<br>2. Elimina el Pod abruptamente con `kubectl delete pod --grace-period=0 --force`.<br>3. Comprueba que las réplicas sobrevivientes eligen nuevo líder en milisegundos y atienden compras sin perder ventas.<br>4. Espera a que Kubernetes cree el Pod de reemplazo (*auto-healing*).<br>5. Verifica que la líder detecta el Pod nuevo, reubica la 3ra réplica mediante [`nodo_destino_recreacion/2`](../lib/levantar_vuelo/vuelo.ex), completa el catch-up por `AppendEntries` (`recovering=false`) y el clúster vuelve a quedar con sus 3/3 réplicas sincronizadas. |

---

### `k6_hpa.js`: escalado horizontal (HPA) y Rate Limiting con `k6`

Script de pruebas de volumen, estrés y validación perimetral con dos modos de operación:

#### Modo 1 (por defecto): Escalado automático HPA (3 -> 5 -> 3 Pods)

```bash
k6 run scripts/k6_hpa.js
```

* **Grupo fijo de vuelos (`POOL`, 20 por defecto):** `setup()` publica los vuelos una sola vez antes de la carga (con números propios de cada corrida y 10 minutos de oferta) y todo el tráfico opera sobre ellos. Así la carga sale del tráfico HTTP y no de la cantidad de vuelos vivos: cada vuelo activo cuesta CPU aunque nadie lo use (latidos de Raft entre sus 3 réplicas), y la versión anterior, que publicaba un vuelo nuevo en cada escritura, terminaba midiendo cientos de vuelos acumulados (p95 de 8,3 s a 12,7 req/s).
* **Etapas de carga (*stages*):**
  1. **Calentamiento (`15s`, 8 VUs).**
  2. **Rampa (`40s`, sube a 24 VUs):** supera el umbral del **40% de CPU** y el HPA escala a 5 Pods (`stabilizationWindowSeconds: 0`).
  3. **Pico sostenido (`30s`, 28 VUs).**
  4. **Baja de carga (`35s`, baja a 4 VUs):** k6 termina antes de que el HPA vuelva a 3 Pods; la baja (45 s de estabilización y luego 1 Pod cada 25 s) se observa después con `kubectl get hpa -w`.
* **Mezcla de tráfico simulado:**
  * **20% Compras:** `POST /reservas` sobre un vuelo del grupo; cada compra es un commit de Raft en la mayoría.
  * **45% Lecturas de Catálogo:** `GET /vuelos` (lectura combinada de memoria activa + ETS histórico).
  * **35% Salud:** `GET /health`.
* **Umbrales:** `p(95)<3000` global y por endpoint (`{op:catalogo}`, `{op:reserva}`, `{op:health}`), para ver en el resumen cuál domina la latencia, y `http_req_failed` < 5%.
* **Checks:** `compra atendida (200, 409 o 410)` acepta las compras confirmadas (`200`), los rechazos por cupo (`409`) y los vuelos vencidos (`410`).
* **Criterio de falla:** `http_req_failed` usa el criterio por defecto de k6: cualquier respuesta `4xx` o `5xx` cuenta como falla, incluidos `409` y `410`. Es a propósito. Con 600 asientos por vuelo y 10 minutos de oferta, ningún vuelo se agota ni vence durante la prueba, así que un `409` o un `410` no debería aparecer y, si aparece, es una señal de alarma. Así se detectó el bug de las claves de idempotencia repetidas entre Pods: ~1,3% de `409 idempotency_key_en_conflicto`. Si se achica el grupo de vuelos o su cupo, hay que revisar este criterio. Una compra que no encuentra líder responde `503` y también cuenta como falla. [`k6_flash_sale.js`](#k6_flash_salejs-muchos-compradores-contra-un-solo-vuelo) usa el criterio contrario, porque prueba otra cosa.
* **Referencia medida** (kind en Docker Desktop, 16 CPUs, latido de Raft de 50 ms): p95 global ≈ 400 ms (`catalogo` ≈ 550 ms, `reserva` ≈ 65 ms, `health` ≈ 40 ms) a ~56 req/s, sin fallas.

#### Modo 2: Ráfaga de Rate Limiting en NGINX Ingress

```bash
MODO=ratelimit k6 run scripts/k6_hpa.js
```

* Genera una ráfaga a tasa constante de **250 peticiones/segundo** durante 15 segundos dirigida a `http://localhost:8080/health`.
* Valida que el Ingress aplique la regla de capa 7 (`limit-rps: 150`, ráfaga `5x`), dejando pasar las peticiones permitidas (`200 OK`) y bloqueando el exceso con código `429 Too Many Requests`.
* Métrica de umbral: `peticiones_bloqueadas_429: ['count>100']`.

### `k6_flash_sale.js`: muchos compradores contra un solo vuelo

Esta prueba simula el escenario del enunciado: muchos compradores compran los asientos de un vuelo al mismo tiempo. Toda la carga va a la réplica líder de un solo vuelo. `k6_hpa.js` reparte la carga entre 20 vuelos y no prueba este caso.

**Requisitos**

- El clúster de kind está levantado (`./k8s/up.sh`).
- `kubectl`, `k6`, `curl` y `jq` están instalados.

**Uso**

| Comando | Compradores | Resultado esperado hoy |
| :--- | :--- | :--- |
| `./scripts/flash_sale.sh` | 1000 | Pasa |
| `./scripts/flash_sale_sobrecarga.sh` | 3000 | Falla. Es un problema conocido: ver el [tema 6 de `discusiones-pendientes.md`](../docs/discusiones-pendientes.md#6-pérdida-de-líder-en-cascada-con-muchos-compradores) |

Variables de entorno opcionales:

- `COMPRADORES`: cantidad de compradores. Ejemplo: `COMPRADORES=2000 ./scripts/flash_sale.sh`.
- `ASIENTOS`: cupo del vuelo, con el formato `tipo:cantidad,...`. Valor por defecto: `ventana:40,pasillo:40,entre_asientos:20`.
- `INTENTOS`: cantidad máxima de intentos de cada comprador. Valor por defecto: 8.

**Qué hacen los scripts**

1. Aplican el Ingress de pruebas (`k8s/ingress-pruebas.yaml`).
2. Esperan a que los Pods estén listos y conectados entre sí.
3. Ejecutan `k6_flash_sale.js`.
4. Devuelven el código de salida de k6.

Después de k6, `flash_sale_sobrecarga.sh` también:

1. Espera 15 s, para que Kubernetes registre los reinicios.
2. Muestra los Pods que Kubernetes terminó por memoria (`OOMKilled`) durante la prueba.
3. Muestra el rol, el término y las compras de cada réplica del vuelo.
4. Muestra la respuesta de `GET /vuelos/:id/reservas`.
5. Si el vuelo queda sin líder, informa la cantidad mínima de compras confirmadas que se perdieron.
6. Reinicia los Pods. Con la opción `--sin-limpiar`, deja el clúster sin cambios para inspeccionarlo.

**Qué hace cada comprador**

1. Pide 1 asiento de un tipo al azar, o 1 asiento sin preferencia.
2. Si recibe `409 sin_cupo_del_tipo`, pide 1 asiento sin preferencia con una clave de idempotencia nueva.
3. Si recibe `429`, `503` o un error de red, reintenta con la misma clave de idempotencia.
4. Termina cuando recibe una respuesta definitiva: `200`, `409` o `410`.

**Verificaciones**

La prueba falla si una de estas condiciones no se cumple:

- `compras_confirmadas` es igual al cupo del vuelo. Si hay menos compradores que asientos, es igual a la cantidad de compradores.
- `respuestas_inesperadas` es 0. Una respuesta inesperada es `400`, `404` o `409 idempotency_key_en_conflicto`.
- `compradores_sin_respuesta` es 0.
- `verificaciones_fallidas` es 0. Al final, `teardown()` consulta `GET /vuelos/:id/reservas` y verifica:
  - los asientos vendidos son iguales al cupo;
  - no quedan asientos disponibles;
  - ningún comprador tiene 2 compras;
  - el estado del vuelo es `agotado`.

`flash_sale_sobrecarga.sh` también falla si Kubernetes terminó un Pod por memoria durante la prueba.

**Métricas**

- `espera_con_asiento` y `espera_sin_asiento`: tiempo de cada comprador hasta su respuesta definitiva. El máximo de `espera_con_asiento` es el tiempo hasta que el vuelo se agota.
- `reintentos_rate_limit`: respuestas `429` del Ingress.
- `reintentos_sin_lider`: respuestas `503 vuelo_no_disponible` de la aplicación.
- `reintentos_red`: errores de red y respuestas `5xx` de NGINX.

**Criterio de falla**

- Las respuestas `409` y `410` no cuentan en `http_req_failed`.
- Con 1000 compradores y 100 asientos, 900 compradores reciben `409` o `410`. Este resultado es correcto.
- La prueba clasifica cada `409` por su campo `error`. Solo `sin_cupo_del_tipo` y `vuelo_agotado` son respuestas válidas.
- `http_req_failed` cuenta solo fallas técnicas: `429`, `5xx` y errores de red.
- [`k6_hpa.js`](#k6_hpajs-escalado-horizontal-hpa-y-rate-limiting-con-k6) usa el criterio contrario. Su sección explica el motivo.

**Por qué el Ingress de pruebas**

- El rate limit de `k8s/ingress.yaml` es de 150 pedidos por segundo por IP.
- Todos los compradores de la prueba usan la misma IP. Con el rate limit, NGINX rechaza ~900 pedidos con `429`, y la prueba mide el rate limit, no el sistema.
- `k8s/ingress-pruebas.yaml` usa el mismo NGINX y el mismo balanceo hacia los Pods, sin rate limit. Atiende solo el host `pruebas.localhost`.
- `up.sh` no aplica el Ingress de pruebas. El resto del tráfico continúa con rate limit.
- Para eliminar el Ingress de pruebas, ejecutar `kubectl delete -f k8s/ingress-pruebas.yaml`.

**Ejecución manual de k6**

1. Ejecutar `kubectl apply -f k8s/ingress-pruebas.yaml`.
2. Ejecutar `k6 run scripts/k6_flash_sale.js`.

**Resultados de referencia**

Entorno: kind, 20 CPUs, límites de 300m de CPU y 300 MiB de memoria por Pod.

| Compradores | Corridas | Resultado |
| :--- | :--- | :--- |
| 1000 y 2000 | 6 | 100 de 100 asientos vendidos en todas las corridas. Sin sobreventa ni compras dobles. El vuelo se agota en 0,8–5,4 s. |
| 3000 | 7 | Pods terminados por memoria en 6 corridas. Vuelo sin líder de forma permanente en 3 corridas. Compras confirmadas perdidas en 1 corrida. |

La causa y las opciones de corrección están en el [tema 6 de `discusiones-pendientes.md`](../docs/discusiones-pendientes.md#6-pérdida-de-líder-en-cascada-con-muchos-compradores).
