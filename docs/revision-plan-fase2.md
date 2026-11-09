# Revisión del plan de la Fase 2 (data store distribuido AP)

Revisión del plan "Data Store Distribuido AP (Broadcast + Anti-Entropy)" contra el código actual de `master` (`fb25ff7`). Primero se listan los problemas concretos y después se propone cómo implementarlo con una garantía de entrega **at-least-once**.

## Resumen

| # | Problema | Dónde | Gravedad |
| :-- | :--- | :--- | :--- |
| 1 | La entrega al cliente SSE es at-most-once | `sse_controller.ex` | Alta |
| 2 | Los deltas son fire-and-forget (at-most-once) | `Reconciler.difundir/1` del plan | Media (el plan lo compensa) |
| 3 | Las notificaciones tienen campos no deterministas | `sse_dispatcher.ex`, `notificaciones.ex` | Alta |
| 4 | Históricos: el merge con `insert_new` no es un join | `vuelos_historicos.ex` del plan | Media |
| 5 | Un tombstone puede vencer antes que su notificación | `notificaciones.ex` | Media |
| 6 | Despacho SSE desde la replicación | `Reconciler` del plan | Baja (aclaración) |
| 7 | `VuelosRespaldo` no se replica y usa tiempo monotónico | `vuelos_respaldo.ex`, `vuelo.ex` | Alta |
| 8 | El hot path no tiene failover entre nodos | `vuelos_supervisor.ex` | Alta (fuera del alcance del plan) |
| 9 | Borrar `:ra` contradice la Fase 3 documentada (Raft) | `mix.exs`, `vuelo/core.ex`, `diagramas/DIAGRAMAS.md` | Media |

## Problemas

### 1. La entrega al cliente SSE es at-most-once

`SseController.enviar/3` marca la notificación como leída apenas `chunk/2` devuelve `{:ok, _}` (`sse_controller.ex:57-58`). Ese `:ok` solo significa que los bytes entraron al buffer del socket, no que el cliente los recibió. Si la conexión se corta justo después, la notificación ya quedó con su tombstone en el Remove-set y no se vuelve a enviar.

Hoy eso afecta a un solo nodo. Con el plan, además, **el tombstone se replica**, así que la pérdida pasa a ser global: ningún nodo la va a volver a ofrecer.

Además, el frame SSE no lleva campo `id:` (`"data: " <> json`), así que el cliente no tiene con qué deduplicar.

### 2. Los deltas son fire-and-forget

`difundir/1` hace `send/2` a los PIDs remotos. En Erlang, un `send` a un nodo desconectado se descarta en silencio: es **at-most-once**. El plan lo compensa con anti-entropy periódico. El diseño es correcto, pero hay que asumirlo explícitamente: **la garantía la da anti-entropy y los deltas son solo una optimización de latencia**. Esto obliga a que todo merge sea idempotente, porque el mismo dato va a llegar varias veces: por delta, por handshake y en cada ronda de gossip. Los problemas 3, 4 y 5 vienen de ahí.

Hay un detalle adicional: en el caso feliz, el delta de `recibidas` es redundante, porque cada nodo ya genera las mismas notificaciones a partir de `:cluster_eventos`. Bajo fallas no lo es: un nodo que no recibió el evento las obtiene por anti-entropy. Conviene mantenerlas en el snapshot y no hace falta mandarlas como delta.

### 3. Las notificaciones tienen campos no deterministas

Cada nodo genera la "misma" notificación (mismo `id`), pero con datos propios:

- `timestamp` y `expira_en` salen de `System.system_time` local (`sse_dispatcher.ex:45-48`, `96-99`).
- `orden` es `System.unique_integer([:monotonic])` local (`notificaciones.ex:36`).

Consecuencias:

- Con `:ets.insert_new`, cada réplica se queda con la primera versión que le llega, que puede ser distinta en cada nodo. No converge.
- El orden de `obtener_pendientes` depende de `orden`, que es local. El plan propone ordenar por `{timestamp, orden, id}`, que sigue sin ser igual en todos los nodos.
- Cada copia vence en un momento distinto. Un nodo puede limpiar la suya y después recibir por anti-entropy la de otro nodo con `expira_en` posterior. La notificación revive hasta ese nuevo vencimiento.

### 4. Históricos: el merge con `insert_new` no es un join

El plan hace `merge_registros/1` con `insert_new`, que se queda con el primero que llega. Hoy funciona porque un solo actor escribe el histórico de cada vuelo. Pero si en algún momento se relanza un vuelo en otro nodo (problema 8), puede haber dos snapshots finales del mismo `id`, y cada nodo se quedaría con uno distinto. Para que sea un CRDT, el merge necesita una regla determinista, por ejemplo la versión más alta.

Los históricos también guardan las `idempotencias` (`vuelo.ex:427`), así que un nodo con un histórico desactualizado puede responder mal a un reintento de compra.

### 5. Un tombstone puede vencer antes que su notificación

`marcar_leida/2` copia el `expira_en` de la recibida si la encuentra localmente. Si no la encuentra, usa `ahora + retención` (`notificaciones.ex:52-56`). Con replicación, el tombstone puede llegar a un nodo antes que la notificación, o la notificación puede tener un `expira_en` mayor en otra réplica (problema 3). Cuando el tombstone vence primero, el GC lo borra y la notificación vuelve a aparecer como pendiente.

Bajo at-least-once, esto es un **duplicado**, no una pérdida, así que es tolerable. Igual conviene evitarlo: cada reenvío innecesario es ruido para el usuario.

### 6. Despacho SSE desde la replicación

En la revisión anterior se dijo que despachar desde el `Reconciler` generaba duplicados. Corrección: dentro de una misma conexión, el controller ya deduplica por `id` con el `MapSet` `enviados` (`sse_controller.ex:66`), así que el segundo envío se descarta.

Bajo at-least-once, despachar al recibir la replicación **es deseable**: si el dispatcher local no recibió el evento, la replicación es la segunda oportunidad. Lo único a cuidar es despachar solo cuando `insert_new` devuelve `true` y la notificación no tiene tombstone, para no hacer trabajo de más.

### 7. `VuelosRespaldo` no se replica y usa tiempo monotónico

El plan replica alertas, notificaciones e históricos, pero no `:vuelos_respaldo`. Si se cae un nodo:

- Desde los otros nodos, `fallback_historico` no encuentra histórico ni respaldo y responde `:vuelo_no_encontrado` (`vuelo.ex:439-441`), como si el vuelo nunca hubiera existido.
- Las compras confirmadas de ese vuelo no quedan registradas en ningún lado.
- Los suscriptores nunca reciben el aviso de cierre.

Además, `vence_en` es un instante monotónico (`vuelo.ex:332`), que no se puede comparar entre nodos. Para replicarlo hay que guardarlo en tiempo de sistema.

### 8. El hot path no tiene failover entre nodos

Los actores `Vuelo` usan un `Registry` y un `DynamicSupervisor` **locales**. `:pg` sirve para encontrarlos, pero no los reinicia en otro nodo. El plan no menciona Horde ni ningún mecanismo de takeover. No es un error del plan, que se limita al cold path: según `diagramas/DIAGRAMAS.md` (sección 5), el hot path se va a resolver en la Fase 3 con Raft (`:ra`). Igual hay que documentar que, hasta entonces, un vuelo activo muere con su nodo.

### 9. Contradicción con `:ra` / Raft

El plan elimina `RA_DATA_DIR` y la configuración de `:ra` "para cumplir el mandato de cero persistencia en disco". Pero en `master` el camino documentado para la Fase 3 es justamente Raft:

- `diagramas/DIAGRAMAS.md`, sección 5: hot path con `:ra` Multi-Raft y un "WAL Log en Disco / Quórum RAM".
- `vuelo/core.ex:5`: "Consenso Raft (:ra en Fase 3)".
- `{:ra, "~> 2.15"}` sigue en `mix.exs`.
- La decisión 11 de [decisiones-de-diseno.md](./decisiones-de-diseno.md) ("Consistencia fuerte para compras") sigue abierta.

Si la restricción es no usar disco, `:ra` tiene que correr con el log solo en memoria o se cae el plan de la Fase 3. Hay que decidirlo antes de borrar la configuración, y actualizar el diagrama según lo que se decida.

## Implementación recomendada: at-least-once

### Qué exige at-least-once

Ningún dato se pierde: llega **al menos una vez** a cada réplica y al cliente, aunque puede llegar más de una. Para lograrlo hacen falta dos cosas, y faltando cualquiera de ellas la garantía no se cumple:

1. **Retransmisión hasta confirmación.** Quien emite reenvía mientras no tenga un ack.
2. **Receptores idempotentes.** Recibir un dato dos veces tiene el mismo efecto que recibirlo una. Esto se logra con identificadores deterministas y merges que sean un join: idempotentes, conmutativos y asociativos.

Se elige at-least-once en lugar de exactly-once porque exactly-once entre nodos que pueden particionarse no se puede garantizar sin coordinación (consenso), y eso contradice el modelo AP del cold path. Lo que sí se consigue es at-least-once más idempotencia, que hacia afuera se comporta como "efectivamente una vez".

Así queda cada capa:

### Capa 1: réplicas del store

| Rol | Mecanismo |
| :--- | :--- |
| Retransmisión | Anti-entropy push-pull periódico, más el handshake al hacer `:join`. Reenvía el estado completo hasta que las réplicas convergen. |
| Optimización | Deltas fire-and-forget. Si se pierden, no pasa nada: el próximo gossip los cubre. |
| Idempotencia | Merge por tabla definido como join, sobre tuplas deterministas. |

Merge por tabla:

| Tabla | Clave | Join |
| :--- | :--- | :--- |
| `suscripciones_alertas` | tupla completa (`:bag`) | Unión de conjuntos. `:ets.insert` ya es idempotente. |
| `notificaciones_recibidas` | `id` | Contenido determinista (ver abajo). Si aun así difiere, gana el mayor `expira_en`. |
| `notificaciones_leidas` | `id` | Gana el mayor `expira_en`. Al hacer merge de una recibida que ya tiene tombstone, se extiende el tombstone hasta el `expira_en` de la recibida. |
| `vuelos_historicos` | `id` | Gana la mayor `version` del `Core`. |
| `vuelos_respaldo` (nueva en la replicación) | `id` | Gana la mayor `version`. Se borra solo cuando existe histórico del mismo `id`. |

Para que las tuplas sean deterministas:

- `timestamp` y `expira_en` de cada notificación se derivan **del evento**, no del reloj del nodo que la procesa. El actor `Vuelo` estampa `publicado_en` / `cerrado_en` al emitir el evento. Por la decisión 2, el dato no determinista se genera fuera del `Core` y viaja con el evento.
- Se elimina `orden` y las pendientes se ordenan por `{timestamp, id}`.
- El `Core` lleva un contador `version` que el actor incrementa en cada compra. Sirve para el join de respaldos e históricos.
- `vence_en` del respaldo se guarda en tiempo de sistema (milisegundos).

Este punto es el que más importa: **si el merge no es un join, at-least-once produce divergencia en lugar de convergencia**, porque cada retransmisión puede pisar un valor con otro.

### Capa 2: generación de notificaciones

Hoy cada nodo genera las notificaciones de **todos** los suscriptores a partir del evento en `:cluster_eventos`. Bajo at-least-once, esa redundancia es buena: hay N generadores independientes y basta con que uno vea el evento. La deduplicación la resuelve el `id` determinista (`notif_pub_<vuelo>_<usuario>`, `notif_cierre_<vuelo>_<motivo>_<usuario>`).

Cambio: `registrar_recibida` pasa a `insert_new`, y `despachar_a_registry` se llama solo si la inserción fue nueva y no hay tombstone. Esta misma regla se aplica cuando la notificación llega por replicación (problema 6).

### Capa 3: entrega al cliente (el cambio principal)

Hoy el "ack" es que `chunk/2` haya escrito en el socket, lo cual es at-most-once (problema 1). Opciones:

| Opción | Garantía | Contras |
| :--- | :--- | :--- |
| A. Marcar leída al escribir el chunk (actual) | At-most-once | Pierde la notificación si se corta la conexión. Con replicación, la pérdida es global. |
| B. `Last-Event-ID` del estándar SSE | At-least-once | Necesita un orden total por usuario consistente entre nodos. Si el cliente reconecta a otro nodo, ese orden no está garantizado. |
| **C. Ack explícito del cliente** | **At-least-once** | Necesita un endpoint nuevo y que el cliente deduplique. |

**Recomendación: opción C.**

1. Cada frame SSE lleva `id: <notif.id>` además de `data:`.
2. El servidor **no** marca leída al escribir. Las pendientes se reenvían en cada reconexión (fase PULL actual) hasta que llega el ack.
3. Endpoint nuevo `POST /notificaciones/:id/leida?usuario_id=...`. Inserta el tombstone, que se replica como delta y por anti-entropy. Es idempotente: ackear dos veces no cambia nada.
4. El cliente deduplica por `id`. El `MapSet` `enviados` del controller se mantiene para no repetir dentro de la misma conexión.

Es la única opción en la que la confirmación la da quien efectivamente recibió el dato. El 2P-Set ya tiene la forma de una cola con ack: el Add-set son los mensajes pendientes y el Remove-set son los acks. Lo único que falta es que el ack venga del cliente.

### Capa 4: compras (hot path)

Para las compras, at-least-once ya está cubierto del lado del cliente: reintenta con `Idempotency-Key` (decisión 7) y el servidor responde la compra original. Al replicar históricos y respaldos (capa 1), ese reintento funciona **desde cualquier nodo**, incluso si el vuelo ya cerró o su nodo se cayó.

Queda un límite que hay que documentar para la defensa: como la replicación es asíncrona, si un nodo confirma una compra y muere antes de que salga el delta, la compra no existe en ninguna otra réplica. Un reintento del cliente se procesaría como compra nueva. Si en una fase posterior se relanza el vuelo desde el respaldo, ese asiento se puede vender dos veces. Cerrar ese hueco exige confirmar la compra recién después de replicarla de forma síncrona (quórum o Raft con `:ra`). Eso es lo que propone la Fase 3 del diagrama de evolución, y responde la decisión 11. Mientras tanto, conviene dejarlo registrado como trade-off AP de esta fase. Replicar `VuelosRespaldo` (problema 7) es la mitigación provisoria: achica la pérdida a la ventana entre la compra y el próximo delta o gossip, y deja de hacer falta cuando el estado del vuelo viva en Raft.

## Orden sugerido

1. Hacer deterministas las tuplas (`publicado_en` / `cerrado_en` en el evento, `version` en el `Core`, sacar `orden`, `vence_en` en tiempo de sistema).
2. Implementar los joins por tabla y sus tests de idempotencia, conmutatividad y asociatividad: aplicar snapshots en distinto orden y repetidos tiene que dar el mismo resultado.
3. Implementar el `Reconciler` del plan, sumando `vuelos_respaldo` al snapshot.
4. Implementar el ack explícito en SSE (opción C).
5. Documentar el problema 8 y el límite de la capa 4 en `decisiones-de-diseno.md`, y resolver qué pasa con `:ra` (problema 9).
