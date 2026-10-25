# Decisiones de diseño

Registro de las decisiones tomadas en la solución y de las que siguen abiertas. Cada una indica qué se decidió, por qué y qué consecuencias tiene. El enunciado de referencia está en [enunciado.md](./enunciado.md).

Estado posible de cada decisión: **Implementada**, **Parcial** o **Abierta**.

## Resumen

| # | Decisión | Estado |
| :-- | :--- | :--- |
| 1 | Un proceso (actor) por vuelo activo | Implementada |
| 2 | Núcleo funcional puro separado del proceso | Implementada |
| 3 | Reserva y compra en un solo paso, de uno o varios asientos | Implementada (simplificación) |
| 4 | Asientos como cupos por tipo, no como asientos individuales | Implementada |
| 5 | Vencimiento de la oferta con temporizador activo | Implementada |
| 6 | Al cerrar, el vuelo pasa a un histórico y su proceso termina | Implementada |
| 7 | Reintentos seguros con clave de idempotencia | Implementada |
| 8 | Alertas guardadas, por ruta y rango de fechas | Implementada |
| 9 | Notificaciones por Server-Sent Events con entrega diferida | Implementada |
| 10 | Todo el estado en memoria | Implementada |
| 11 | Consistencia fuerte para compras, eventual para alertas y notificaciones | Parcial |
| 12 | API REST como única interfaz | Implementada |
| 13 | Localización de procesos con `:pg` y malla con `libcluster` | Parcial |
| 14 | Respaldo del estado del vuelo para reinicios del proceso | Implementada |
| 15 | Data Store AP Leaderless (CvRDTs + Anti-Entropy Gossip) | Implementada |

## 1. Un proceso por vuelo activo

**Decisión.** Cada vuelo publicado es un `GenServer` propio (`LevantarVuelo.Vuelo`), creado bajo un `DynamicSupervisor`.

**Motivo.** El recurso disputado es el cupo de un vuelo. Al procesar los mensajes de a uno, el proceso serializa las compras de ese vuelo sin locks, y dos compradores no pueden quedarse con el mismo asiento. Vuelos distintos no compiten entre sí, así que la carga se reparte entre procesos.

**Consecuencias.** Un vuelo muy demandado tiene un único punto de entrada: su throughput es el de un proceso. Listar todos los vuelos activos implica consultar a cada proceso.

## 2. Núcleo funcional puro separado del proceso

**Decisión.** Las reglas del vuelo viven en `LevantarVuelo.Vuelo.Core`, un módulo de funciones puras sobre un struct. El `GenServer` solo guarda ese struct, maneja el temporizador y produce los efectos (guardar el histórico, emitir eventos). Los datos no deterministas (identificadores, marcas de tiempo) se generan fuera del núcleo y se le pasan como parámetro.

**Motivo.** Las reglas se testean sin levantar procesos. Además, una máquina de estados determinista se puede replicar entre nodos aplicando las mismas operaciones en el mismo orden.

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

**Decisión.** Al publicarse, el proceso del vuelo programa un mensaje a sí mismo con `Process.send_after/3` por el tiempo de oferta. Cuando llega, el vuelo se cierra como expirado.

**Motivo.** El cierre tiene que notificarse en el momento en que ocurre. Con un vencimiento perezoso (calculado recién cuando alguien consulta), un vuelo vencido sin tráfico no avisaría a nadie. El diseño inicial del grupo contemplaba la variante perezosa; se cambió por esta razón.

**Consecuencias.** El temporizador vive en el proceso. Para que un reinicio no vuelva a empezar la oferta, el instante de vencimiento se guarda junto con el respaldo del estado (decisión 14).

## 6. Vuelos cerrados: histórico y fin del proceso

**Decisión.** Un vuelo cierra por agotamiento o por vencimiento. En ambos casos guarda una copia final de su estado en el histórico (`VuelosHistoricos`), emite un evento de cierre y el proceso termina normalmente. Las consultas y las compras buscan primero el proceso vivo y, si no existe, el histórico.

**Motivo.** Un vuelo cerrado ya no cambia, así que no necesita un proceso. Terminarlo libera recursos, y el histórico permite responder "el vuelo cerró" (410) en lugar de "no existe" (404).

**Consecuencias.** El histórico no se limpia, a propósito: es el registro de lo vendido en cada vuelo y lo que permite responder consultas y reintentos sobre vuelos ya cerrados. Crece con la cantidad de vuelos publicados, no con el tráfico.

## 7. Reintentos seguros con clave de idempotencia

**Decisión.** La compra acepta una `idempotency_key` opcional. Si llega una compra con una clave ya procesada en ese vuelo, se devuelve la compra original sin descontar otro asiento.

**Motivo.** Ante un corte de red, el cliente no sabe si su compra entró. Con la clave puede reintentar sin riesgo de comprar dos veces.

**Reglas.**

- Un reintento es la misma clave, del mismo usuario, para el mismo tipo de asiento. Si la clave ya fue usada por otro usuario o para otro tipo, se rechaza con conflicto (409) en lugar de devolver una compra ajena.
- Las claves viajan en el estado del vuelo y quedan en el histórico al cerrar, así que el reintento de una compra confirmada sigue devolviendo la compra original aunque el vuelo ya se haya agotado o vencido.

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

**Decisión.** Los vuelos activos viven en la memoria de sus procesos. El histórico, las alertas y las notificaciones viven en tablas ETS. Nada se escribe a disco.

**Motivo.** Es un requerimiento explícito del enunciado, por desempeño y por privacidad de los datos.

**Consecuencias.** La durabilidad depende exclusivamente de replicar el estado entre nodos (ver decisiones 11 y 15).

## 11. Consistencia por tipo de dato (CAP)

**Decisión.** Tratar distinto a los datos según lo que toleran:

- **Compras y cupo de un vuelo:** consistencia fuerte (CP). Vender dos veces el mismo asiento no es aceptable, así que ante una partición se prefiere rechazar compras antes que arriesgar una sobreventa.
- **Alertas, notificaciones, histórico y respaldo de vuelos:** consistencia eventual (AP). Toleran estar desactualizados un instante, y conviene que sigan disponibles en cualquier nodo con lectura y escritura local inmediata (R=1, W=1).

**Estado.** Parcial.
- **Fase 2 (AP - Implementada):** Resuelta completamente en la **Decisión 15** mediante un almacén *leaderless* basado en semilattices CvRDT (G-Set, LWW por versión y 2P-Set con extensión de TTL), difusión rápida de deltas por `:pg` y reconciliación Anti-Entropy Gossip (periódica con jitter y reactiva vía `:pg.monitor`).
- **Fase 3 (CP - Abierta):** Pendiente la replicación de compras y cupos de vuelos activos mediante consenso Raft 100% en memoria (sin persistencia en disco, cumpliendo la Decisión 10).

## 12. API REST como única interfaz

**Decisión.** Las aerolíneas y los usuarios operan por una API HTTP con JSON (Plug + Bandit). No hay interfaz gráfica.

**Motivo.** El enunciado indica que la interfaz no es un requerimiento y que una API REST alcanza. Los clientes de prueba son el script de humo, la colección de Postman y el archivo `requests.http`.

**Consecuencias.** No hay autenticación: el `usuario_id` viaja como dato. El enunciado excluye las consideraciones de seguridad.

## 13. Localización de procesos con `:pg` y malla con `libcluster`

**Decisión.** Cada vuelo se registra en grupos de `:pg` al arrancar, y quien necesita hablarle lo busca ahí por identificador. Los eventos de publicación y cierre se difunden por otro grupo de `:pg`. Los nodos se conectan entre sí con `libcluster`.

**Motivo.** `:pg` viene con Erlang/OTP, funciona entre nodos conectados y da de baja solo a los procesos que mueren. Permite llegar al proceso de un vuelo sin saber en qué nodo está.

**Consecuencias.** `:pg` no garantiza unicidad. Por eso cada vuelo se registra además con su identificador en un `Registry` de claves únicas (`VuelosRegistry`): un segundo proceso para el mismo vuelo no llega a arrancar. Ese registro es local a cada nodo, así que la unicidad entre nodos sigue pendiente (ver decisión 11).

## 14. Respaldo del estado para reinicios del proceso

**Decisión.** Después de cada cambio, el proceso del vuelo copia su estado y el instante de vencimiento a una tabla ETS (`VuelosRespaldo`). Si el proceso falla y el supervisor lo reinicia, retoma desde esa copia. Al cerrar el vuelo, la copia se borra.

**Motivo.** Sin esto, un reinicio volvía al estado de publicación: se recuperaba todo el cupo, se perdían las compras y la oferta empezaba de nuevo, lo que permitía vender dos veces el mismo asiento.

**Consecuencias.** Cubre la falla de un proceso, no la caída del nodo: la tabla vive en la memoria del mismo nodo. La replicación entre nodos (decisión 11 y 15) es la que cubre la resiliencia en el clúster.

## 15. Data Store AP Leaderless (CvRDTs + Anti-Entropy Gossip)

**Decisión.** Se implementó un almacén de datos distribuido AP (Availability + Partition Tolerance) sin líder para las tablas de lectura y estado eventual:
1. **W=1, R=1:** Todas las operaciones de lectura y escritura se atienden localmente contra las tablas ETS de cada nodo (`LocalStore`), sin bloqueos por quórum ni hashing consistente.
2. **Difusión rápida de deltas:** Cada mutación local genera un mensaje fire-and-forget al grupo `:pg` (`:store_reconcilers`), con guardias anti-looping para que ningún nodo re-difunda deltas recibidos por replicación.
3. **Reconciliación Anti-Entropy (Push-Pull):**
   - **Handshake Reactivo:** Implementado con `:pg.monitor(:pg, :store_reconcilers)`. Cada vez que un nuevo nodo levanta o se cura una partición de red (*netsplit*), los nodos intercambian snapshots completos de inmediato con el nuevo par confirmado vivo.
   - **Tick Periódico Gossip:** Cada 5 segundos con jitter aleatorio de ±20%, cada nodo selecciona un peer remoto al azar y realiza un intercambio push-pull de snapshots para sanar cualquier delta perdido.
4. **Semilattices CvRDT convergentes y conmutativas:**
   - `Suscripciones`: G-Set (Grow-only Set) con expiración basada en fecha_fin.
   - `VuelosHistoricos`: LWW (Last-Write-Wins) gobernado estrictamente por `version` monótona del vuelo.
   - `VuelosRespaldo`: LWW por versión; al consolidarse el histórico de un vuelo, su respaldo se elimina y se descartan respaldos de vuelos ya cerrados.
   - `Notificaciones`: 2P-Set con extensión bidireccional de TTL entre notificaciones recibidas y marcas de leída (*tombstones*), garantizando que las marcas nunca venzan antes que las notificaciones aún ante llegadas desordenadas por la red.
5. **Cero Disco:** La dependencia externa `:ra` fue removida, manteniendo el 100% del estado en RAM con arranque instantáneo y aislamiento total del blast radius.

## Problemas corregidos

Defectos detectados en la revisión del código y ya resueltos, cada uno con su test:

- **Reinicio de un vuelo.** Un vuelo reiniciado perdía las ventas y recuperaba todo el cupo. Ahora retoma su último estado (decisión 14).
- **Datos inválidos en la compra.** Un `usuario_id` que no fuera texto hacía fallar al proceso del vuelo. Ahora se rechaza con 400, igual que un tipo de asiento inexistente.
- **Idempotencia.** Se perdía al cerrar el vuelo y no distinguía usuarios (decisión 7).
- **Publicación concurrente con el mismo identificador.** Creaba varios procesos para el mismo vuelo (decisión 13).
- **Validación de asientos al publicar.** Se aceptaban cantidades no enteras, tipos desconocidos y vuelos sin asientos.
- **Pérdida de notificaciones.** Se marcaban como leídas antes de escribirlas en el stream; ahora se marcan después, y lo no enviado queda pendiente.
- **Orden de las notificaciones pendientes.** Se entregaban sin orden; ahora, en el orden en que se generaron.
- **Vuelo que no responde.** Un timeout o la caída del proceso durante una compra terminaba en un error 500; ahora responde 503 y el cliente puede reintentar con la misma clave.
- **Compra durante un reinicio.** En el instante entre la caída del proceso de un vuelo y su reinicio, una compra respondía 404 "vuelo no encontrado", como si el vuelo no existiera. Ahora, si el vuelo tiene estado respaldado, responde 503 igual que el caso anterior.

## Requerimientos del enunciado todavía sin decisión

- **Monitoreo** para detectar picos de demanda.
- **Escalado:** cómo se agregan y quitan nodos, y qué pasa con los vuelos de un nodo que se retira.
- **Tolerancia a fallos:** recuperación de un nodo caído a partir de los restantes sin perder reservas (depende de la decisión 11).
