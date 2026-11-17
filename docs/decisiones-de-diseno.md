# Decisiones de diseño

Registro de las decisiones tomadas en la solución y de las que siguen abiertas. Cada una indica qué se decidió, por qué y qué consecuencias tiene. El enunciado de referencia está en [enunciado.md](./enunciado.md).

Estado posible de cada decisión: **Implementada**, **Parcial**, **Abierta** o **Reemplazada** (cuando otra decisión posterior la dejó sin efecto).

## Resumen

| # | Decisión | Estado |
| :-- | :--- | :--- |
| 1 | Un grupo de réplicas por vuelo activo | Implementada |
| 2 | Núcleo funcional puro separado del proceso | Implementada |
| 3 | Reserva y compra en un solo paso, de uno o varios asientos | Implementada (simplificación) |
| 4 | Asientos como cupos por tipo, no como asientos individuales | Implementada |
| 5 | Vencimiento de la oferta con temporizador activo | Implementada |
| 6 | Al cerrar, el vuelo pasa a un histórico y su proceso termina | Implementada |
| 7 | Reintentos seguros con clave de idempotencia | Implementada |
| 8 | Alertas guardadas, por ruta y rango de fechas | Implementada |
| 9 | Notificaciones por Server-Sent Events con entrega diferida | Implementada |
| 10 | Todo el estado en memoria | Implementada |
| 11 | Consistencia fuerte para compras, eventual para alertas y notificaciones | Implementada |
| 12 | API REST como única interfaz | Implementada |
| 13 | Localización de procesos con `:pg` y malla con `libcluster` | Parcial |
| 14 | Respaldo del estado del vuelo para reinicios del proceso | Reemplazada por la 16 |
| 15 | Data Store AP Leaderless (CvRDTs + Anti-Entropy Gossip) | Implementada |
| 16 | Consenso Raft propio, en memoria, para los vuelos activos | Implementada |

## 1. Un grupo de réplicas por vuelo activo

**Decisión.** Cada vuelo publicado tiene N réplicas (`RAFT_CLUSTER_SIZE`, 3 por defecto), una por nodo. Cada réplica es un `GenServer` propio (`LevantarVuelo.Vuelo`), creado bajo el `DynamicSupervisor` de su nodo. Las réplicas forman un grupo Raft (decisión 16): una es la líder y es la única que acepta compras.

**Motivo.** El recurso disputado es el cupo de un vuelo. La líder procesa los pedidos de a uno, así que serializa las compras de ese vuelo sin locks, y dos compradores no pueden quedarse con el mismo asiento. Vuelos distintos no compiten entre sí, así que la carga se reparte entre procesos y, como cada vuelo elige sus nodos al azar, también entre nodos. Las otras réplicas tienen una copia del estado para que el vuelo sobreviva a la caída de un proceso o de un nodo.

**Consecuencias.** Un vuelo muy demandado tiene un único punto de entrada, su líder: su throughput es el de un proceso, y cada compra espera además a que la mayoría de las réplicas la tenga. Listar todos los vuelos activos implica consultar a cada réplica y quedarse con una por vuelo.

## 2. Núcleo funcional puro separado del proceso

**Decisión.** Las reglas del vuelo viven en `LevantarVuelo.Vuelo.Core`, un módulo de funciones puras sobre un struct. El `GenServer` solo guarda ese struct, maneja el temporizador y produce los efectos (guardar el histórico, emitir eventos). Los datos no deterministas (identificadores, marcas de tiempo) se generan fuera del núcleo y se le pasan como parámetro.

**Motivo.** Las reglas se testean sin levantar procesos. Además, una máquina de estados determinista se puede replicar entre nodos aplicando las mismas operaciones en el mismo orden: es lo que hace la decisión 16, donde todas las réplicas aplican sobre su `Core` las mismas entradas del log de Raft. El protocolo Raft sigue la misma idea y también es un módulo puro (`LevantarVuelo.Raft`).

**Consecuencias.** Toda operación nueva del dominio tiene dos partes: la transición pura en el `Core` y su efecto en el proceso.

## 3. Reserva y compra en un solo paso, de uno o varios asientos

**Decisión.** `POST /reservas` recibe el vuelo, el usuario y la selección de asientos, y confirma la compra en esa misma operación. La selección es un tipo (`tipo_asiento`, un asiento) o una cantidad por tipo (`asientos`, por ejemplo 2 ventanas + 1 pasillo). La compra es atómica: se confirman todos los asientos pedidos o ninguno; si falta cupo de algún tipo, se rechaza informando el cupo vigente para que el usuario elija de nuevo.

**Motivo.** Unificar reserva y compra es una simplificación deliberada para acotar el alcance: el foco del trabajo está en la concurrencia y en la distribución del estado, no en el flujo de compra. La selección de varios asientos sí se mantiene porque el enunciado la pide explícitamente y, al procesarse dentro del proceso del vuelo, resulta atómica sin costo adicional.

**Diferencias con el enunciado.** El enunciado describe dos pasos (reservar el vuelo y después elegir asientos). Al unificarlos:

- No existen reservas pendientes, por lo que no hay nada que cancelar cuando el vuelo cierra.
- No hay sobre-reserva: el cupo se valida en el único paso.
- En el escenario "Cancelación de reserva por completitud", el usuario A no llega a tener una reserva: su intento de compra se rechaza directamente por falta de cupo o porque el vuelo cerró.

**Pendiente.** Validar esta simplificación con el tutor, porque afecta un escenario explícito del enunciado.

## 4. Asientos como cupos por tipo

**Decisión.** El vuelo guarda cuántos asientos quedan de cada tipo (`ventana`, `pasillo`, `entre_asientos`). No se modelan asientos individuales, filas ni números.

**Motivo.** El enunciado pide publicar la "cantidad de asientos por tipo" y elegir por tipo. Un contador por tipo alcanza y hace que la compra sea una resta.

**Sin preferencia.** Al comprar, el tipo de asiento es nulleable: un `tipo_asiento` nulo u omitido pide un asiento sin preferencia ("cualquier opción" en el enunciado). Se eligió el nulo en lugar de un cuarto valor como "cualquiera" para no mezclar en el mismo campo los tipos reales de asiento con la ausencia de preferencia. El vuelo descuenta primero los tipos elegidos del pedido y asigna los asientos sin preferencia del cupo que quede, en orden `entre_asientos`, `pasillo`, `ventana`: quien no tiene preferencia recibe primero el tipo menos buscado y deja los demás para quienes sí eligen. El orden es fijo para que el resultado sea determinista. La compra guarda tanto lo solicitado como los tipos asignados.

**Consecuencias.** No se puede pedir un asiento puntual ni asientos contiguos.

## 5. Vencimiento con temporizador activo

**Decisión.** Al publicar, se fija una sola vez el instante de vencimiento (`vence_en = publicado_en + tiempo_oferta_ms`) y viaja a todas las réplicas. Solo la líder programa un mensaje a sí misma con `Process.send_after/3` para ese instante; cuando llega, propone en el log el comando `{:expirar, cerrado_en}`, y el vuelo se cierra como expirado en todas las réplicas al aplicarlo.

**Motivo.** El cierre tiene que notificarse en el momento en que ocurre. Con un vencimiento perezoso (calculado recién cuando alguien consulta), un vuelo vencido sin tráfico no avisaría a nadie. El diseño inicial del grupo contemplaba la variante perezosa; se cambió por esta razón. Que el vencimiento sea un comando del log, y no el reloj de cada réplica, hace que todas cierren en el mismo punto: la autoridad es el orden del log.

**Consecuencias.**

- Si cambia la líder, la nueva reprograma el temporizador con lo que falta (`vence_en - ahora`) o, si ya pasó, propone `:expirar` enseguida. Un reinicio no vuelve a empezar la oferta porque `vence_en` viaja en los datos de la réplica.
- Al aplicar una compra nueva cuyo instante (fijado al recibir el pedido) es posterior a `vence_en`, se rechaza con `vuelo_expirado`, aunque `:expirar` todavía no se haya confirmado. Un reintento de una compra ya hecha sigue devolviendo la original.
- Mientras no hay líder (durante una elección), el vuelo no vence; vence apenas asume una nueva.

## 6. Vuelos cerrados: histórico y fin del proceso

**Decisión.** Un vuelo cierra por agotamiento o por vencimiento. Cada réplica que aplica la entrada de cierre guarda una copia final de su estado en el histórico (`VuelosHistoricos`), emite un evento de cierre con el mismo `cerrado_en` (tomado del log) y termina normalmente. Las notificaciones se deduplican por su identificador, así que el aviso no llega repetido, y si la líder se cae justo al cerrar, las otras réplicas igual lo emiten. Las consultas y las compras buscan primero una réplica viva y, si no queda ninguna, el histórico.

Antes de terminar, la líder manda un último mensaje con lo confirmado para que las seguidoras cierren enseguida. Una réplica que estuvo aislada durante el cierre termina cuando le llega el histórico por replicación o, a más tardar, cuando le vence el timer de elección y lo encuentra en el histórico.

**Motivo.** Un vuelo cerrado ya no cambia, así que no necesita un proceso. Terminarlo libera recursos, y el histórico permite responder "el vuelo cerró" (410) en lugar de "no existe" (404).

**Consecuencias.** El histórico no se limpia, a propósito: es el registro de lo vendido en cada vuelo y lo que permite responder consultas y reintentos sobre vuelos ya cerrados. Crece con la cantidad de vuelos publicados, no con el tráfico.

## 7. Reintentos seguros con clave de idempotencia

**Decisión.** Toda compra lleva una `idempotency_key` elegida por el cliente; sin ella, `POST /reservas` responde `400 idempotency_key_requerida`. Si llega una compra con una clave ya procesada en ese vuelo, se devuelve la compra original sin descontar otro asiento.

**Motivo.** Ante un corte de red, el cliente no sabe si su compra entró. Con la clave puede reintentar sin riesgo de comprar dos veces.

**Reglas.**

- Un reintento es la misma clave, del mismo usuario, para el mismo tipo de asiento. Si la clave ya fue usada por otro usuario o para otro tipo, se rechaza con conflicto (409) en lugar de devolver una compra ajena.
- Las claves viajan en el estado del vuelo y quedan en el histórico al cerrar, así que el reintento de una compra confirmada sigue devolviendo la compra original aunque el vuelo ya se haya agotado o vencido.
- Con réplicas (decisión 16), el servidor también reintenta por su cuenta: si la líder cae mientras un pedido espera, le pide la compra a la nueva líder con la misma clave del cliente, así que ese reintento interno tampoco compra dos veces.
- La clave es obligatoria porque el servidor no puede inventar una segura. Antes, sin clave del cliente, generaba `compra_<vuelo>_<n>` con `System.unique_integer/1`, un contador local de cada nodo que se repite entre Pods y vuelve a empezar al reiniciar uno. Dos compras distintas del mismo vuelo recibidas en Pods diferentes podían terminar con la misma clave: la segunda se rechazaba con `409 idempotency_key_en_conflicto` (otro usuario) o se tomaba por un reintento de la primera (mismo usuario y tipo), y no compraba. Además, esa clave no protegía los reintentos del cliente, que es para lo que existe la idempotencia.

**Publicación.** La publicación también se puede reintentar sin dejar dos vuelos a la venta, pero sin clave aparte: la clave es el vuelo mismo.

- Un vuelo se identifica por aerolínea, número de vuelo y fecha y hora de salida (`aerolinea`, `numero_vuelo` y `fecha_hora`, obligatorios al publicar). Aerolínea y número no distinguen mayúsculas ni espacios en los extremos. Su formato no se valida (el enunciado no lo pide): la unicidad depende de que la aerolínea mande siempre el mismo código, por ejemplo `AR` + `1234`; `AR` + `AR1234` sería otro vuelo.
- El `id` es interno: se deriva de esos tres datos (`VUE-` más 16 caracteres de su SHA-256, `Vuelo.id_para/3`). Si el pedido trae un `id`, se ignora. El mismo vuelo da el mismo `id` en cualquier nodo, así que un reintento choca con la verificación de existencia, contra los vuelos activos y el histórico.
- Si el vuelo ya existe con los mismos datos (origen, destino, tipo de avión, tiempo de oferta y asientos con que se publicó), se responde 200 con el vuelo existente, sin crear réplicas ni volver a notificar. Se comparan los asientos iniciales (`asientos_iniciales`) y no los disponibles, que bajan con las compras.
- Si existe con otros datos, se rechaza con conflicto (409, `vuelo_ya_existe`). Si está activo pero sin líder que responda, no se puede comparar y se responde 503 para que reintente.
- Como el `id` lo asigna el sistema, el cliente lo toma de la respuesta de `POST /vuelos`, o busca el vuelo con `GET /vuelos?aerolinea=...&numero_vuelo=...`.
- Límite conocido: dos publicaciones del mismo vuelo que llegan al mismo tiempo a nodos distintos pueden pasar las dos la verificación antes de que existan las réplicas de la otra. Es un caso muy de borde y no se coordina.

## 8. Alertas guardadas, por ruta y rango de fechas

**Decisión.** Una alerta se crea con `POST /alertas` y guarda usuario, origen, destino, fecha de inicio y fecha de fin. Un vuelo coincide con una alerta si la ruta es la misma y su fecha cae dentro del rango.

**Motivo.** El enunciado pide alertas por "fecha y/o mes" de interés. Un rango cubre los dos casos con una sola regla: un día es un rango de un día y un mes es un rango de un mes. Se descartó la alternativa de que la alerta existiera solo mientras dura una conexión, porque el usuario dejaría de recibir avisos al desconectarse.

**Consecuencias.** El rango es obligatorio: no se puede crear una alerta solo por ruta. Solo se notifican vuelos publicados después de creada la alerta.

**Vencimiento de alertas.** El usuario no puede borrar una alerta, pero las alertas vencen solas: cuando su rango de fechas ya terminó, ningún vuelo futuro puede coincidir con ella, y el proceso de limpieza la elimina (con un día de margen, porque las fechas de los vuelos no llevan zona horaria). Igual que con las notificaciones, la regla depende solo de un dato de la propia alerta (`fecha_fin`), así que cada réplica puede aplicarla por su cuenta y todas llegan al mismo resultado.

## 9. Notificaciones por Server-Sent Events con entrega diferida

**Decisión.** El usuario recibe notificaciones por un stream SSE (`GET /notificaciones/stream`). Cada notificación se guarda antes de enviarse; si el usuario no está conectado, la recibe al reconectarse. Se notifica la publicación y el cierre de un vuelo a quienes tienen una alerta que coincide.

**Motivo.** La comunicación es en un solo sentido (del servidor al cliente), que es el caso de uso de SSE; no hace falta el canal bidireccional de WebSockets y cualquier cliente HTTP puede consumirlo. Guardar antes de enviar evita perder avisos por una desconexión.

**Aviso de cierre.** El enunciado pide notificar el cierre a quienes reservaron el vuelo, para avisarles que su reserva sin concretar se canceló. Como reserva y compra son un solo paso (decisión 3), no existen reservas sin concretar: quien compró ya tiene sus asientos confirmados y no necesita ese aviso. Por eso el cierre se notifica solo a los suscriptores de la ruta, que son quienes todavía podrían querer comprar.

**Limpieza de notificaciones (Garbage Collection).** Sin limpieza, las notificaciones recibidas y sus marcas de leída se acumularían en memoria indefinidamente. En un conjunto de dos fases (2P-Set) las marcas de eliminación no se pueden borrar sin más: si se borra la marca de "leída" y después vuelve a llegar la notificación original (por ejemplo, desde una réplica atrasada), esa notificación reaparece como pendiente. En este dominio hay un criterio seguro, porque las notificaciones pierden sentido cuando termina la oferta del vuelo:

- Cada notificación lleva su instante de vencimiento (`expira_en`). El aviso de publicación vence al terminar la oferta más un margen de retención; el de cierre, pasado ese margen desde el cierre. El margen existe para que quien se reconecta poco después todavía reciba el aviso.
- La marca de leída hereda el vencimiento de su notificación.
- Una entrada vencida se ignora al calcular las pendientes, se haya borrado o no. Por eso borrar la marca de leída no puede revivir la notificación.
- Un proceso (`GarbageCollector`) elimina periódicamente las entradas vencidas de las dos tablas.

Como la regla depende solo de un dato que viaja con la notificación, cada réplica puede aplicarla por su cuenta y todas llegan al mismo resultado sin coordinarse, lo que la hace compatible con la replicación de la decisión 11. La retención (10 minutos) y el intervalo de limpieza (1 minuto) son configurables.

**Consecuencias.** Quien se conecta después de vencido un aviso no lo recibe. El mismo proceso limpia las alertas vencidas (decisión 8); el histórico de vuelos se conserva (decisión 6).

## 10. Todo el estado en memoria

**Decisión.** Los vuelos activos viven en la memoria de sus réplicas (el log de Raft y el `Core`). El histórico, las alertas y las notificaciones viven en tablas ETS. Nada se escribe a disco, tampoco el log de Raft.

**Motivo.** Es un requerimiento explícito del enunciado, por desempeño y por privacidad de los datos.

**Consecuencias.** La durabilidad depende exclusivamente de replicar el estado entre nodos (ver decisiones 15 y 16). Un vuelo se pierde si se pierde la memoria de la mayoría de sus réplicas a la vez.

## 11. Consistencia por tipo de dato (CAP)

**Decisión.** Tratar distinto a los datos según lo que toleran:

- **Compras y cupo de un vuelo:** consistencia fuerte (CP). Vender dos veces el mismo asiento no es aceptable, así que ante una partición se prefiere rechazar compras antes que arriesgar una sobreventa.
- **Alertas, notificaciones e histórico de vuelos:** consistencia eventual (AP). Toleran estar desactualizados un instante, y conviene que sigan disponibles en cualquier nodo con lectura y escritura local inmediata (R=1, W=1).

**Estado.** Implementada.
- **Fase 2 (AP):** decisión 15, un almacén *leaderless* basado en semilattices CvRDT (G-Set, LWW por versión y 2P-Set con extensión de TTL), difusión rápida de deltas por `:pg` y reconciliación Anti-Entropy Gossip (periódica con jitter y reactiva vía `:pg.monitor`).
- **Fase 3 (CP):** decisión 16, consenso Raft propio y 100% en memoria para las compras y el cupo de los vuelos activos. Una compra se confirma recién cuando la tiene la mayoría de las réplicas; sin mayoría, el vuelo rechaza compras (503) antes que arriesgar una sobreventa.

**Consecuencias.** La única operación con consistencia fuerte es la compra. Las consultas de un vuelo activo (`GET /vuelos`, `GET /vuelos/:id`) se responden con el estado de la líder si se la puede ubicar, o con el de la réplica consultada, que puede estar unos milisegundos atrasado.

## 12. API REST como única interfaz

**Decisión.** Las aerolíneas y los usuarios operan por una API HTTP con JSON (Plug + Bandit). No hay interfaz gráfica.

**Motivo.** El enunciado indica que la interfaz no es un requerimiento y que una API REST alcanza. Los clientes de prueba son el script de humo, la colección de Postman y el archivo `requests.http`.

**Consecuencias.** No hay autenticación: el `usuario_id` viaja como dato. El enunciado excluye las consideraciones de seguridad.

## 13. Localización de procesos con `:pg` y malla con `libcluster`

**Decisión.** Cada vuelo se registra en grupos de `:pg` al arrancar, y quien necesita hablarle lo busca ahí por identificador. Los eventos de publicación y cierre se difunden por otro grupo de `:pg`. Los nodos se conectan entre sí con `libcluster`.

**Motivo.** `:pg` viene con Erlang/OTP, funciona entre nodos conectados y da de baja solo a los procesos que mueren. Permite llegar al proceso de un vuelo sin saber en qué nodo está.

**Grupos de cada réplica.** Cada réplica se une a tres grupos: `:vuelos_activos` (todas las réplicas de todos los vuelos, para listar), `{:vuelo, id}` (las réplicas de un vuelo, para encontrar alguna) y `{:vuelo, id, réplica}` (una réplica puntual, para mandarle mensajes de Raft o seguir una redirección a la líder).

**Consecuencias.** `:pg` no garantiza unicidad. Por eso cada réplica se registra además en un `Registry` de claves únicas (`VuelosRegistry`) con la clave `{id, réplica}`: una segunda réplica con el mismo identificador no llega a arrancar, y una publicación concurrente del mismo vuelo en el mismo nodo falla con "el vuelo ya existe". Ese registro es local a cada nodo: si dos nodos publican a la vez un vuelo con el mismo `id` (solo posible si el cliente manda el `id`, porque los que genera el servidor son aleatorios), se crean dos grupos. Esa unicidad entre nodos sigue pendiente.

## 14. Respaldo del estado para reinicios del proceso

**Estado.** Reemplazada por la decisión 16. La tabla `VuelosRespaldo` se eliminó.

**Decisión original.** Después de cada cambio, el proceso del vuelo copiaba su estado y el instante de vencimiento a una tabla ETS (`VuelosRespaldo`). Si el proceso fallaba y el supervisor lo reiniciaba, retomaba desde esa copia. En la Fase 2 la tabla además se replicaba entre nodos.

**Motivo original.** Sin esto, un reinicio volvía al estado de publicación: se recuperaba todo el cupo, se perdían las compras y la oferta empezaba de nuevo, lo que permitía vender dos veces el mismo asiento.

**Por qué se reemplazó.**

- No cubría la caída del nodo: la copia replicada existía en otros nodos, pero nadie volvía a levantar el vuelo.
- La replicación era asíncrona: una compra confirmada justo antes de caer el nodo podía no estar en ninguna otra copia.
- Con varias réplicas por vuelo, todas escribían la misma clave (el `id` del vuelo) y la replicación pisaba la copia de una con la de otra.

Con Raft, el estado de un vuelo vive en el log de sus réplicas y una compra se confirma recién cuando la tiene la mayoría. Una réplica que se reinicia arranca vacía y se pone al día con la líder (decisión 16), así que la copia ya no hace falta.

## 15. Data Store AP Leaderless (CvRDTs + Anti-Entropy Gossip)

**Decisión.** Se implementó un almacén de datos distribuido AP (Availability + Partition Tolerance) sin líder para las tablas de lectura y estado eventual:
1. **W=1, R=1:** Todas las operaciones de lectura y escritura se atienden localmente contra las tablas ETS de cada nodo (`LocalStore`), sin bloqueos por quórum ni hashing consistente.
2. **Difusión rápida de deltas:** Cada mutación local genera un mensaje fire-and-forget al grupo `:pg` (`:store_reconcilers`), con guardias anti-looping para que ningún nodo re-difunda deltas recibidos por replicación.
3. **Reconciliación Anti-Entropy (Push-Pull):**
   - **Handshake Reactivo:** Implementado con `:pg.monitor(:pg, :store_reconcilers)`. Cada vez que un nuevo nodo levanta o se cura una partición de red (*netsplit*), los nodos intercambian snapshots completos de inmediato con el nuevo par confirmado vivo.
   - **Tick Periódico Gossip:** Cada 5 segundos con jitter aleatorio de ±20%, cada nodo selecciona un peer remoto al azar y realiza un intercambio push-pull de snapshots para sanar cualquier delta perdido.
4. **Semilattices CvRDT convergentes y conmutativas:**
   - `Suscripciones`: G-Set (Grow-only Set) con expiración basada en fecha_fin.
   - `VuelosHistoricos`: LWW (Last-Write-Wins) gobernado estrictamente por `version` monótona del vuelo. Cuando un histórico llega a un nodo, se avisa a las réplicas de ese vuelo que sigan vivas allí para que terminen (decisión 6).
   - `Notificaciones`: 2P-Set con extensión bidireccional de TTL entre notificaciones recibidas y marcas de leída (*tombstones*), garantizando que las marcas nunca venzan antes que las notificaciones aún ante llegadas desordenadas por la red.
5. **Cero Disco:** La dependencia externa `:ra` fue removida, manteniendo el 100% del estado en RAM con arranque instantáneo y aislamiento total del blast radius.

Los vuelos activos no viajan por este almacén: su estado vive en las réplicas Raft (decisión 16).

## 16. Consenso Raft propio, en memoria, para los vuelos activos

**Decisión.** Las compras y el cupo de cada vuelo activo se replican con una implementación propia de Raft, sin disco. Se separa en dos piezas:

- `LevantarVuelo.Raft`: el protocolo, en funciones puras. Recibe el estado y un evento (un mensaje de otra réplica, un timer que venció, una propuesta) y devuelve el estado nuevo y una lista de efectos. No manda mensajes, no mira el reloj y no sabe nada de vuelos.
- `LevantarVuelo.Vuelo`: el proceso de cada réplica. Ejecuta los efectos (timers, mensajes a las otras réplicas con `GenServer.cast/2`), aplica las entradas confirmadas sobre su `Core` y responde a quien compró.

**Motivo.** El enunciado exige no perder reservas si se cae un nodo. Con replicación asíncrona (Fase 2), una compra confirmada podía perderse si el nodo moría antes de replicarla, y el vuelo no se volvía a levantar en otro nodo. Raft resuelve las dos cosas: solo se confirma lo que tiene la mayoría y, si cae la líder, otra réplica asume. Se descartó `:ra` porque escribe su log en disco, lo que contradice la decisión 10. Separar el protocolo en un módulo puro permite testear elecciones, replicación y conflictos simulando la red en memoria, sin procesos.

**Cómo funciona.**

1. **Publicación.** `publicar/1` elige un nodo distinto para cada réplica, empezando por el propio. Si no hay tantos nodos conectados como réplicas, no crea nada y responde 503. Crea todas las réplicas, les manda `:arranque_inicial` y responde recién cuando hay líder y la mayoría confirmó su primera entrada. Si no lo logra en un segundo, detiene las réplicas y responde 503.
2. **Compra.** La fachada le pide la compra a cualquier réplica. Si es seguidora, responde con quién es la líder y la fachada le repite el pedido; si hay una elección en curso, reintenta con espera creciente. La líder valida la forma del pedido antes de anotarlo en el log (lo que entra al log lo aplican todas las réplicas, así que nunca puede ser algo que haga fallar a `Core`), lo replica y responde cuando la mayoría lo tiene. El cupo, la idempotencia y el vencimiento se deciden al aplicar la entrada, igual en todas las réplicas.
3. **Elección.** Cada réplica tiene un timer de elección al azar (150 a 300 ms). Si no tiene noticias de la líder, se postula; gana con la mayoría de los votos. La nueva líder anota una entrada vacía (`:no_op`) para confirmar lo que dejó pendiente la anterior.
4. **Líder aislada.** Si en una ventana no le responde la mayoría, deja de ser líder y responde 503 a quienes esperaban, en lugar de dejarlos colgados.
5. **Réplica reiniciada.** El supervisor la reinicia con los mismos datos. Nace vacía y en `recovering`: no vota ni se postula hasta que la líder le manda todo el log y queda al día. Solo las réplicas recién creadas al publicar reciben `:arranque_inicial` y pueden votar desde el principio; una réplica reiniciada nunca lo recibe, porque ese aviso no viaja en sus datos.
6. **Nodo que vuelve.** Si la réplica de un nodo conectado falta hace más de un segundo (el nodo se cayó y volvió vacío), la líder la vuelve a crear allí, en `recovering`.

**Configuración.** `RAFT_CLUSTER_SIZE` (réplicas por vuelo: 3, o 1 si el nodo corre sin distribución), `RAFT_HEARTBEAT_MS` (50), `RAFT_ELECTION_MIN_MS` (150) y `RAFT_ELECTION_MAX_MS` (300). Kubernetes usa los mismos valores. Cada líder late aunque no haya compras, así que el costo crece con los vuelos vivos: con 150 vuelos y cero tráfico se midió ~1,1 CPU entre 5 Pods con latidos de 50 ms, contra ~0,5 CPU con 150 ms (y elección en 500–1000 ms). Se mantienen 50 ms: el failover de un líder tarda ~0,3 s en lugar de ~1 s, y el reintento interno de una compra (~620 ms en total) alcanza para cubrir una elección. En los tests, las réplicas de un vuelo se crean todas en el mismo nodo para poder probar caídas.

**Consecuencias y límites.**

- **Tolerancia.** Con 3 réplicas, un vuelo sigue vendiendo si cae una; con 5, si caen dos. Si se pierde la mayoría a la vez, el vuelo deja de vender (CP: nunca vende de más) y, como no tiene memoria en disco, sus compras se pierden.
- **Réplica en recovering y caída de la líder.** Si una réplica se reinicia y la líder se cae antes de ponerla al día, quedan dos procesos vivos pero uno solo puede votar: equivale a perder 2 de 3 réplicas. No hay líder, las compras responden 503 y el vuelo **tampoco vence** (el timer de vencimiento solo corre en la líder), así que no escribe el histórico ni avisa el cierre, y no se recupera solo. La ventana es corta (hasta que la líder sincroniza a la réplica); con 5 réplicas hacen falta tres fallas casi simultáneas.
- **Menos nodos que réplicas.** Publicar responde 503: con un nodo caído no se publican vuelos nuevos, aunque los ya publicados siguen vendiendo mientras tengan mayoría. Sin disco, las réplicas en nodos distintos son las que reemplazan al almacenamiento estable de Raft, y el grupo tiene que ser fijo, no armado con los nodos que se ven; un grupo más chico tampoco evitaría que cada lado de una partición publique el mismo vuelo. Sin distribución (`mix run` suelto) cada vuelo tiene una sola réplica y no tolera caídas.
- **Costo de cada compra.** Una compra espera un viaje de ida y vuelta a la mayoría de las réplicas. Las compras rechazadas (sin cupo, clave en conflicto) también pasan por el log.
- **Sin cambio de réplicas en caliente.** No se agregan ni quitan réplicas a un vuelo activo. Para escalar, los vuelos nuevos se reparten entre los nodos disponibles; los vuelos duran minutos.

## Problemas corregidos

Defectos detectados en la revisión del código y ya resueltos, cada uno con su test:

- **Reinicio de un vuelo.** Un vuelo reiniciado perdía las ventas y recuperaba todo el cupo. Primero se resolvió con un respaldo en ETS (decisión 14); ahora la réplica reiniciada se pone al día con la líder (decisión 16).
- **Datos inválidos en la compra.** Un `usuario_id` que no fuera texto hacía fallar al proceso del vuelo. Ahora se rechaza con 400, igual que un tipo de asiento inexistente.
- **Idempotencia.** Se perdía al cerrar el vuelo y no distinguía usuarios (decisión 7).
- **Publicación concurrente con el mismo identificador.** Creaba varios procesos para el mismo vuelo (decisión 13).
- **Validación de asientos al publicar.** Se aceptaban cantidades no enteras, tipos desconocidos y vuelos sin asientos.
- **Pérdida de notificaciones.** Se marcaban como leídas antes de escribirlas en el stream; ahora se marcan después, y lo no enviado queda pendiente.
- **Orden de las notificaciones pendientes.** Se entregaban sin orden; ahora, en el orden en que se generaron.
- **Vuelo que no responde.** Un timeout o la caída del proceso durante una compra terminaba en un error 500; ahora responde 503 y el cliente puede reintentar con la misma clave.
- **Compra durante un reinicio.** En el instante entre la caída del proceso de un vuelo y su reinicio, una compra respondía 404 "vuelo no encontrado", como si el vuelo no existiera. Ahora, mientras el vuelo no tiene líder, la compra se reintenta y, si no aparece una, responde 503 igual que el caso anterior.
- **Réplica que no se reiniciaba.** Al morir una réplica, el supervisor a veces la reiniciaba antes de que el Registry borrara su pid. `start_link` encontraba la clave registrada, devolvía `:ignore` creyendo que la réplica seguía viva, y el supervisor descartaba al hijo en lugar de reiniciarlo (8% de las caídas en una prueba en loop). Ahora `start_link` solo devuelve `:ignore` si la réplica registrada está viva; si el pid está muerto, espera unos milisegundos a que el Registry lo borre.

## 17. Escalado Horizontal Automático (HPA), Monitoreo y Rate Limiting en Kubernetes (Fase 4)

**Decisión.** Para cubrir el monitoreo de picos de demanda, el escalado automático de nodos y la protección perimetral manteniendo la restricción de **100% en memoria**, el sistema se despliega sobre **Kubernetes (`kind`)** con los siguientes principios y mecanismos coordinados:

1. **Descubrimiento elástico por DNS Headless (`Cluster.Strategy.Kubernetes.DNS`):** El servicio `levantar-vuelo-headless` (`clusterIP: None`, `publishNotReadyAddresses: true`) expone los registros A de todos los Pods del Deployment. `libcluster` consulta ese DNS cada 1 segundo y enlaza automáticamente cualquier Pod nuevo que cree el HPA.
2. **Separación de `livenessProbe` (`/health`) y `readinessProbe` (`/health/ready`):** Un Pod recién creado por el HPA levanta el servidor HTTP en milisegundos, antes de que `libcluster` lo una a la malla Erlang. Si recibiera tráfico en ese instante, un `POST /vuelos` fallaría con `503` por falta de peers conectados. Por eso `GET /health/ready` devuelve `503` hasta que `length(Node.list()) >= min_peers` (2 en un clúster de 3+ Pods), asegurando que el Ingress solo enrute tráfico a Pods ya integrados al clúster.
3. **Multi-Raft y Sharding: tamaño fijo de grupo (3 réplicas) sobre N Pods:** En nuestra arquitectura, cada vuelo conforma un grupo de consenso Raft independiente cuyo tamaño está fijado en `@config_raft_por_defecto: [cluster_size: 3]` (`lib/levantar_vuelo/vuelo.ex`). Aunque el HPA escale el total de Pods de 3 a 5 (o más), cada vuelo sigue manteniendo exactamente 3 réplicas. El beneficio del escalado horizontal no es agrandar el grupo de consenso (lo cual aumentaría la latencia de red al requerir más votos para la mayoría), sino **repartir los vuelos entre los nodos** (*sharding*):
   - Al publicar un vuelo, `VuelosSupervisor.elegir_nodos/1` selecciona el nodo local y 2 nodos al azar entre los pares conectados.
   - En un clúster de 5 Pods, diferentes vuelos residen en diferentes tríos de Pods (ej. Pods 1-2-3, Pods 2-4-5, Pods 1-3-5), paralelizando el uso de CPU y memoria sin alterar el quórum mínimo de 2/3.
4. **Reubicación de réplicas ante Scale-Down o reemplazo de Pod (`nodo_destino_recreacion/2`):** En nuestra implementación de Raft, cada réplica se identifica con una tupla opaca `peer = {nodo_original, numero}` y todos los mensajes del protocolo se envían a través del grupo `:pg` `{:vuelo, id, peer}` (no al nombre físico del nodo). Si el HPA apaga el `Pod 5` (o Kubernetes reemplaza un Pod caído por otro con nueva IP), `nodo_original` desaparece de `Node.list()`. Cuando la líder detecta que `peer` falta hace más de un segundo y su `nodo_original` ya no está conectado, elige otro Pod activo que aún no aloje ninguna réplica de ese vuelo y levanta allí la réplica `peer` en estado `recovering: true`. La réplica se pone al día por `AppendEntries` y el vuelo mantiene sus $3/3$ réplicas en 3 Pods físicos distintos sin necesidad de reconfigurar la membresía Raft (*Joint Consensus*).
5. **Mecánica temporal del Scale-Down (~2 minutos) y protección del quórum:** Para evitar que el HPA mate dos Pods al mismo tiempo y destruya el quórum de un vuelo mientras reubica réplicas, la política `behavior.scaleDown` del HPA restringe la baja a **1 Pod cada 25 segundos**, precedido por una ventana de enfriamiento de **45 segundos** (`stabilizationWindowSeconds: 45`).
   - Al finalizar un pico de carga, el tiempo de retorno a 3 Pods insume entre 90 y 120 segundos ($\approx 20\text{s}$ de cálculo de métricas en `metrics-server` + $45\text{s}$ de estabilización sin carga + $25\text{s}$ por cada Pod desescalado).
   - Esta espera previene el efecto serrucho (*flapping*) y otorga una ventana holgada para que la líder complete la sincronización de logs antes de que Kubernetes retire el siguiente nodo.
6. **Coexistencia de Servidor Web: Bandit en el runtime y NGINX en el perímetro:**
   - El servidor HTTP/SSE interno de la aplicación en todos los modos (local, Docker Compose y Kubernetes) es **Bandit** (`lib/levantar_vuelo/web_supervisor.ex`), escuchando en el puerto interno `4000`.
   - En Kubernetes, **NGINX Ingress Controller** se incorpora exclusivamente en el perímetro exterior (puerto `8080` del host) como *Reverse Proxy* / *API Gateway* de capa 7 para proveer Rate Limiting centralizado (`150 req/s`, código `429`), balanceo de carga entre los Pods en estado `Ready` y streaming SSE sin buffering (`proxy-buffering: "off"` + header `X-Accel-Buffering: no`).
7. **Afinación de la BEAM para contenedores y monitoreo en memoria:**
   - En contenedores Linux (`containerd`/`kind`), el límite `ulimit -n` por defecto ($10^9$ descriptores) hace que Erlang OTP 27 reserve 1.6 GB de RAM para su `port_table` al arrancar. Se fija `ERL_MAX_PORTS=65536` y `ERL_FLAGS="+S 2:2 +sbwt none +sbwtdcpu none +sbwtdio none"`, reduciendo la huella de memoria de cada Pod a ~58 MB y eliminando el *busy-wait* de los schedulers para que `metrics-server` mida el uso real de CPU.
   - El monitoreo en tiempo real se realiza 100% en memoria con `metrics-server` (`--metric-resolution=15s`), `k9s` y el endpoint `GET /health` (telemetría de memoria, procesos, schedulers y nodos conectados).
8. **Estrategia de Pruebas Automáticas de Carga y Caos:**
   - **Estrés y volumen con `k6` (`scripts/k6_hpa.js`):** Valida la elasticidad del clúster ante un ciclo completo de saturación ($3 \to 5 \to 3$ Pods) con tráfico heterogéneo sobre un grupo fijo de vuelos (20% compras con consenso Raft, 45% lecturas de catálogo, 35% telemetría), así como la efectividad del escudo perimetral de Rate Limiting.
   - **Ingeniería del caos con `kubectl` (`scripts/k8s_resiliencia.sh`):** Inyecta particiones de red, caídas abruptas de Pods (`kubectl delete pod --force`) y valida en caliente la reelección de líder, la tolerancia a fallos sin ventas perdidas y el auto-healing de Kubernetes y Raft.
