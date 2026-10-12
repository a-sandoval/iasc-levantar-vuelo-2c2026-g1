# Scripts de prueba

Scripts para probar el sistema a mano contra un servidor en ejecución.

| Script | Para qué sirve | Requiere |
| :--- | :--- | :--- |
| [`smoke_test.sh`](./smoke_test.sh) | Recorre todos los casos de uso de la API, uno por uno | `curl`, `jq` |
| [`alertas.sh`](./alertas.sh) | Verifica qué usuarios reciben avisos de un vuelo según sus alertas | `curl` |
| [`carrera.sh`](./carrera.sh) | Lanza una prueba de concurrencia completa con un solo comando | `curl` |
| [`carrera_publicar.sh`](./carrera_publicar.sh) | Publica el vuelo de la prueba de concurrencia y verifica el resultado | `curl` |
| [`carrera_comprador.sh`](./carrera_comprador.sh) | Un comprador que compite por los asientos de ese vuelo | `curl` |

## Antes de empezar

**1. Levantar el servidor** en una consola y dejarlo corriendo (puerto 4000):

```bash
mix run --no-halt
```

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

## `alertas.sh`: quién recibe los avisos de un vuelo

Crea cuatro alertas, publica un vuelo, espera a que cierre y verifica que cada usuario haya recibido por su stream de notificaciones exactamente los avisos que le corresponden.

```bash
./scripts/alertas.sh [HOST]
```

El vuelo va de EZE a MAD, dentro de 30 días, con una oferta de 4 segundos. Los usuarios son:

| Usuario | Su alerta | Qué debe pasar |
| :--- | :--- | :--- |
| `pedro` | Misma ruta, rango de fechas que incluye la del vuelo | Recibe el aviso de publicación y el de cierre |
| `lucia` | Misma ruta, fecha exacta del vuelo | Recibe los dos avisos, aunque se conecta después del cierre |
| `martin` | Misma ruta, pero fechas posteriores | No recibe nada |
| `sofia` | Mismas fechas, pero otra ruta (EZE a MIA) | No recibe nada |

`lucia` muestra la entrega diferida: no está conectada cuando se publica ni cuando cierra el vuelo, y al conectarse recibe los avisos que le quedaron pendientes.

Al final imprime una tabla con los avisos esperados y recibidos por cada usuario, y termina con `OK` o con `ERROR` (código de salida 1):

```
=== Resultado ===
Usuario  Alerta                                   Conectado        Esperados Recibidos
pedro    misma ruta, rango que incluye la fecha   desde el inicio          2         2  OK vuelo_publicado vuelo_cerrado
lucia    misma ruta, fecha exacta                 tras el cierre           2         2  OK vuelo_publicado vuelo_cerrado
martin   misma ruta, fechas posteriores           desde el inicio          0         0  OK
sofia    otra ruta, mismas fechas                 desde el inicio          0         0  OK

OK: cada usuario recibió solo los avisos del vuelo que coincide con su alerta
```

Las fechas se calculan a partir del día en que se ejecuta y los usuarios llevan un sufijo distinto en cada corrida, así que se puede repetir sin reiniciar el servidor. Tarda unos 8 segundos, casi todo esperando a que venza la oferta.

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
./scripts/carrera_comprador.sh NOMBRE VUELO_ID [PEDIDO] [HOST]
```

| Argumento | Significado |
| :--- | :--- |
| `NOMBRE` | Usuario con el que compra |
| `VUELO_ID` | Vuelo por el que compite |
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
./scripts/carrera_publicar.sh VUELO_ID [ASIENTOS] [OFERTA_MS] [HOST]
```

| Argumento | Significado | Por defecto |
| :--- | :--- | :--- |
| `VUELO_ID` | Identificador del vuelo a publicar | |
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

- **El comprador queda en "Esperando a que se publique el vuelo".** Es lo normal hasta que se ejecuta `carrera_publicar.sh` con el mismo `VUELO_ID` y contra el mismo servidor. También queda así si el servidor no está corriendo.
- **"No se pudo publicar (HTTP 409)".** Ese `VUELO_ID` ya se usó: elegir otro.
- **"No se pudo publicar (HTTP 000)".** El servidor no responde en esa URL.
- **El publicador queda en "Esperando a que el vuelo cierre".** No hay compradores que agoten el vuelo; cierra solo al vencer la oferta.
