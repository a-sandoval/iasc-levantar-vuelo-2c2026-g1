# Discusiones pendientes

Temas abiertos después de implementar la Fase 3 (consenso Raft para los vuelos activos), en la rama `feature/raft-impl`. Cada tema indica qué pasa hoy, por qué importa y qué hay que decidir. El detalle del diseño está en [decisiones-de-diseno.md](./decisiones-de-diseno.md).

| # | Tema | Estado |
| :-- | :--- | :--- |
| 1 | Unicidad de un vuelo entre nodos | Decidido: el vuelo se identifica por aerolínea + número + fecha y hora; el `id` es interno y la publicación se puede reintentar |
| 2 | Réplica en `recovering` más caída de la líder | Decidido: coherente con CP, se mantiene como límite documentado |
| 3 | Consultas que pueden estar atrasadas | Decidido: coherente con AP, se mantiene y se documenta |
| 4 | Monitoreo y retiro ordenado de nodos | Siguiente iteración del TP |
| 5 | Entrega de notificaciones SSE | Decidido: se deja como está y se documenta (la consigna lo deja a criterio del grupo) |
| 6 | Pérdida de líder en cascada con muchos compradores | Corrección parcial: control de flujo de AppendEntries. Sin Pods `OOMKilled`, pero sigue habiendo elecciones en plena venta |

## Criterio para decidir: qué prioriza cada dato según CAP

Ante una partición de red (P), un sistema distribuido tiene que elegir entre seguir respondiendo aunque las réplicas no coincidan (A, disponibilidad) o dejar de responder antes que dar un dato inconsistente (C, consistencia). Cuando no hay partición, la elección equivalente es entre responder rápido o esperar a coordinar.

La decisión 11 ya fija el criterio por tipo de dato:

- **Compras y cupo de un vuelo: CP.** Vender dos veces un asiento no es aceptable; ante la duda, se rechaza la compra.
- **Alertas, notificaciones e históricos: AP.** Pueden estar desactualizados un instante, pero tienen que estar siempre disponibles.

Aplicado a cada tema:

| # | Qué dato está en juego | Qué debería priorizar | Qué pasa hoy | ¿Coherente con la decisión 11? |
| :-- | :--- | :--- | :--- | :--- |
| 1 | La existencia de un vuelo (y con ella, su cupo) | **CP**: dos vuelos iguales son dos cupos y una posible sobreventa | El `id` sale de aerolínea + número + fecha y hora, así que un reintento cae sobre el mismo vuelo. Solo dos publicaciones simultáneas en nodos distintos pueden crear dos grupos | **Casi.** Queda ese caso de borde como límite conocido |
| 2 | El log de compras de un vuelo | **CP** | El vuelo queda trabado (503) antes que arriesgar perder una compra confirmada | **Sí.** Se sacrifica disponibilidad, como corresponde a CP |
| 3 | El cupo que se *muestra* en una consulta | **AP**: mostrar un número no compromete nada; la compra se valida en la líder | Responde siempre, y el dato puede estar atrasado unos milisegundos durante una elección | **Sí.** La garantía fuerte está en la compra, no en la consulta |
| 5 | Las notificaciones | **AP** | Disponibles en cualquier nodo, pero una notificación puede perderse si se corta la conexión justo al enviarla | **Sí en CAP**, pero con una garantía de entrega más débil que la que se buscaba en la Fase 2 |

**1. Unicidad (CP).** Se eligió que el `id` lo derive el sistema de aerolínea + número + fecha y hora. No hace falta coordinar nada en el caso común: el reintento de una publicación cae sobre el mismo `id` y se reconoce. Lo que no se cubre es la publicación simultánea del mismo vuelo en dos nodos, que para ser CP necesitaría coordinar (un nodo dueño por hash sobre una lista fija de nodos); se descartó por ser un caso muy de borde. El lock de todo el clúster (`:global.trans`) tampoco lo resolvería con la red partida.

**2. Recovering más caída de la líder (CP).** El diseño ya elige C sobre A: prefiere quedarse sin vender antes que dejar votar a una réplica que pudo perder compras. Las opciones (5 réplicas, o memoria local por réplica) **no cambian esa prioridad**: suman disponibilidad sin ceder consistencia. Una opción AP, como dejar votar a la réplica en `recovering` pasado un tiempo, contradice la decisión 11 y queda descartada. Lo mismo vale para que el vuelo venza sin líder: cerrar sin poder confirmar el estado final arriesgaría un histórico incompleto.

**3. Consultas (AP).** Responder siempre con el mejor dato disponible es coherente: un dato mostrado de más no vende nada, porque la compra vuelve a validar el cupo en la líder. Hacer que las consultas pasen por la líder sería tratarlas como CP: más lentas y con 503 durante las elecciones, sin evitar ninguna sobreventa. Incluso así no serían perfectas: una líder aislada puede responder durante el rato que tarda en darse cuenta (hasta un timeout de elección).

**5. Notificaciones (AP).** CAP no obliga a cambiar nada: las notificaciones ya son AP. Lo que se discute es la **garantía de entrega**, que es otra dimensión: hoy es "como mucho una vez" (puede perderse) y la Fase 2 apuntaba a "al menos una vez" (puede repetirse, nunca perderse). Con un modelo AP, "al menos una vez" se logra sin coordinar nada: confirmación del cliente más deduplicación por `id`. No hace falta consenso.

## 1. Unicidad de un vuelo entre nodos

**Qué pasaba.** Al publicar, la aerolínea podía mandar el `id` del vuelo; si no lo mandaba, el sistema generaba uno al azar. Con un `id` elegido por la aerolínea, dos publicaciones simultáneas en nodos distintos podían crear dos grupos Raft con el mismo `id`. Con uno al azar, un reintento de la publicación creaba un vuelo duplicado.

**Decisión (charlada con el grupo).** Un vuelo se identifica por **aerolínea + número de vuelo + fecha y hora de salida**, y el `id` es interno:

- `aerolinea` y `numero_vuelo` son obligatorios al publicar. El `id` se deriva de esos dos datos y de `fecha_hora`; si el pedido trae un `id`, se ignora.
- El mismo número otro día, o el mismo día a otra hora, es otro vuelo.
- Publicar otra vez el mismo vuelo con los mismos datos devuelve el que ya existe (200). Así la publicación se puede reintentar sin duplicar el vuelo, sin una `idempotency_key` aparte. Con otros datos, 409 (`vuelo_ya_existe`).
- El cliente toma el `id` de la respuesta, o busca el vuelo con `GET /vuelos?aerolinea=...&numero_vuelo=...`. Scripts, tests y `requests.http` ya lo hacen así.

Detalle en la decisión 7.

**Lo que queda.**

- **Formato libre.** `aerolinea` y `numero_vuelo` no se validan, porque el enunciado no lo pide. Si la aerolínea escribe el mismo vuelo de dos formas (`AR` + `1234` y `AR` + `AR1234`), son dos vuelos distintos.
- **Sin autenticación.** Cualquiera puede publicar en nombre de cualquier aerolínea; queda fuera del alcance del TP.
- **Límite conocido.** Dos publicaciones del mismo vuelo que llegan al mismo tiempo a nodos distintos pueden pasar las dos la verificación de existencia. Es un caso muy de borde y no se coordina (descartado el lock de todo el clúster).
- **Nodos para las réplicas (resuelto).** `elegir_nodos` armaba el grupo con los nodos conectados, así que un nodo aislado podía publicar un vuelo con una sola réplica. Ahora publicar exige `RAFT_CLUSTER_SIZE` nodos conectados y, si faltan, responde 503. Detalle en la regla 10 del [plan v3](./implementation_plan_v3.md).

## 2. Réplica en `recovering` más caída de la líder

**Qué pasa hoy.** Una réplica que se reinicia vuelve vacía y en `recovering`: no vota hasta que la líder le manda el log. Si justo en ese rato se cae la líder, la réplica sana que queda necesita el voto de la que está en `recovering` para ganar, y no lo consigue. Nadie llega a ser líder.

**Por qué importa.** El vuelo queda trabado para siempre: no vende (503), no vence (el timer de vencimiento solo corre en la líder), no escribe el histórico ni avisa el cierre, y no se recupera solo. Hacen falta dos fallas casi simultáneas, así que es muy improbable, pero no tiene vuelta atrás.

**Decisión.** Es coherente con CP (se sacrifica disponibilidad antes que arriesgar perder una compra): se mantiene y queda como límite documentado en la decisión 16. Las otras opciones quedan como mejoras posibles si se quiere más disponibilidad.

**Opciones.**

- Dejarlo como límite documentado (ya está en la decisión 16).
- Usar 5 réplicas por vuelo (`RAFT_CLUSTER_SIZE=5`): hacen falta tres fallas casi simultáneas. No cambia el código.
- Guardar término, voto y log en una tabla ETS local por réplica, para que un proceso reiniciado vuelva con su memoria y pueda votar. Se descartó para no tener ETS de vuelos activos.

## 3. Consultas que pueden estar atrasadas

**Qué pasa hoy.** Las compras pasan siempre por la líder y son consistentes. Las consultas (`GET /vuelos` y `GET /vuelos/:id`) no pasan por el log:

- `obtener/1` busca a la líder y devuelve su estado.
- `listar/1` se queda, para cada vuelo, con la réplica de mayor `version`.
- Si en ese momento no hay líder conocida (por ejemplo, durante una elección), se responde con el estado de una seguidora, que puede no tener todavía la última compra.

**Por qué importa.** Alguien puede ver "quedan 3 ventanas" cuando quedan 2. Nunca se vende de más: la compra igual pasa por la líder y se rechaza si no hay cupo.

**Decisión.** Es coherente con AP para las consultas y CP para las compras: se mantiene así y queda documentado (decisión 11).

**Opciones.**

- Documentarlo así (consultas AP, compras CP), que es lo habitual.
- Hacer que las consultas también pasen por la líder: siempre al día, pero más lentas y con 503 durante una elección.

## 4. Monitoreo y retiro ordenado de nodos

**Estado.** Queda para la siguiente iteración del TP; no se discute en esta etapa. Lo que sigue es el punto de partida.

**Qué pasa hoy.** El enunciado pide detectar picos de demanda con algún monitoreo, y poder agregar y quitar nodos (si es automático, suma puntos).

- **Agregar nodos funciona:** los vuelos nuevos se reparten entre los nodos conectados, y si un nodo vuelve, la líder recrea su réplica.
- **No hay monitoreo** de ningún tipo.
- **No hay retiro ordenado:** si se apaga un nodo, sus vuelos siguen con 2 de 3 réplicas hasta cerrar.

**A decidir.**

- Qué medir y cómo exponerlo: por ejemplo, vuelos activos, compras por segundo, latencia de compra y elecciones, con `:telemetry` y un endpoint de métricas.
- Si el escalado es manual (agregar contenedores) o automático.
- Cómo retirar un nodo: dejar de asignarle vuelos nuevos y esperar a que cierren los que tiene.

## 5. Entrega de notificaciones SSE

Revisado contra el código actual ([`sse_controller.ex`](../lib/levantar_vuelo/web/sse_controller.ex), [`sse_dispatcher.ex`](../lib/levantar_vuelo/web/sse_dispatcher.ex) y [`notificaciones.ex`](../lib/levantar_vuelo/store/notificaciones.ex)).

**Qué ya está resuelto.**

- La notificación se marca como leída **después** de escribirla en el stream, no antes. Si la escritura falla, queda pendiente para la próxima conexión.
- Los datos de la notificación son deterministas: el `timestamp` sale del evento (`publicado_en` o `cerrado_en`), no del reloj de cada nodo, así que todos los nodos generan la misma notificación y la deduplican por `id`. Con Raft, todas las réplicas emiten el cierre con el mismo `cerrado_en`, tomado del log.
- El orden de las pendientes es `{timestamp, orden, id}`. `orden` sigue siendo un contador local de cada nodo, pero solo desempata notificaciones del mismo usuario con el mismo milisegundo, así que en la práctica no cambia el orden entre nodos.

**Qué queda.** "Escribir en el stream" significa que `chunk/2` devolvió `{:ok, _}`, o sea que los bytes entraron al buffer del socket del servidor, no que el navegador los recibió. Si la conexión se corta justo en ese momento, la notificación ya quedó marcada como leída (y la marca se replica a todos los nodos), así que nadie se la vuelve a mandar. La ventana es chica, pero la entrega sigue siendo "como mucho una vez".

**Decisión.** Se deja como está y se documenta. La consigna exige notificar, pero deja la forma de las notificaciones a criterio del grupo y no pide ninguna garantía de entrega. El hueco es chico (solo se pierde una notificación si la conexión se corta justo después de escribirla en el socket) y ya está mitigado, porque la marca de leída se pone después de escribir y no antes. La confirmación del cliente ("al menos una vez") queda como mejora posible, no como requisito.

**Opciones.**

- Dejarlo así y documentarlo.
- Que la confirme el cliente: cada frame lleva `id:`, el servidor no marca leída al escribir, y el cliente confirma con `POST /notificaciones/:id/leida`. Mientras no confirme, la notificación se reenvía en cada reconexión (el cliente deduplica por `id`). Es lo que proponía [revision-plan-fase2.md](./revision-plan-fase2.md).

## 6. Pérdida de líder en cascada con muchos compradores

**Estado.** Corrección parcial (ver **Corrección** y **Medición** al final del tema): sigue habiendo elecciones en plena venta. El problema se reproduce con `./scripts/flash_sale_sobrecarga.sh`: 3000 compradores contra un vuelo de 100 asientos (ver [`scripts/README.md`](../scripts/README.md#k6_flash_salejs-muchos-compradores-contra-un-solo-vuelo)).

**Contexto.**

- Cada réplica es un proceso `GenServer`. El proceso tiene un buzón (cola de mensajes) sin límite de tamaño.
- El proceso procesa un mensaje por vez, en orden de llegada.
- La líder envía un heartbeat a las seguidoras cada 50 ms.
- Si una seguidora no recibe mensajes de la líder durante el timeout de elección (150–300 ms), la seguidora inicia una elección.
- Cada Pod tiene un límite de memoria de 300 MiB. Si un Pod supera el límite, Kubernetes termina el Pod (`OOMKilled`).

**Qué pasa hoy.**

La líder programa cada heartbeat con un mensaje a sí misma (`Process.send_after/3` en `programar/3`, [`vuelo.ex`](../lib/levantar_vuelo/vuelo.ex)). Este mensaje entra al mismo buzón que los pedidos de compra. Por eso, el heartbeat espera detrás de todos los pedidos anteriores.

> **Precisión.** El heartbeat atrasado no alcanza para explicar las elecciones: antes de la corrección, `Raft.propose/2` mandaba un AppendEntries a cada seguidora con cada compra, así que con carga las seguidoras recibían más mensajes, no menos. Lo que hace que una seguidora pase 150–300 ms sin procesar nada de la líder es el costo de cada mensaje. Las respuestas de las seguidoras esperan detrás de miles de compras en el buzón de la líder, `next_index` no avanza, y cada AppendEntries reenvía todo lo no confirmado (crecimiento cuadrático, mensajes de 17–70 KB). A eso se suman el límite de CPU del Pod y las pausas de GC de un proceso de más de 100 MB.

```
Sin carga:
  buzón de la líder: [timer de heartbeat]
  → la líder procesa el timer de inmediato → heartbeat cada 50 ms

Con 3000 compradores:
  buzón de la líder: [compra] [compra] ... ~2.000 compras ... [timer de heartbeat]
  → la líder procesa ~2.000 compras antes del timer
  → el heartbeat sale segundos más tarde
  → el timeout de elección de las seguidoras vence → elección
```

Secuencia:

1. Las seguidoras eligen una líder nueva. La líder anterior continúa activa, porque el mensaje con el término nuevo está al final de su buzón.
2. Durante este intervalo, 2 réplicas actúan como líder. La líder anterior no confirma compras, porque no tiene mayoría.
3. La líder anterior procesa el término nuevo y pasa a seguidora. Responde `503 vuelo_no_disponible` a todos los pedidos pendientes (efecto `:lost_leadership`).
4. Todos los pedidos reintentan contra la líder nueva al mismo tiempo. El buzón de la líder nueva pasa de 0 a ~2.300 mensajes en 1 s.
5. El heartbeat de la líder nueva también espera detrás de los pedidos. El timeout de elección vence otra vez.

Valores medidos con un muestreador dentro de cada Pod:

- En una corrida: ~80 elecciones en 20 s (término 1 → 85), 18 s sin compras confirmadas y 10.705 respuestas `503 vuelo_no_disponible`.
- Los procesos de las líderes llegan a 55–146 MB. Sus buzones tienen 1.700–4.000 mensajes, de 17–70 KB en promedio. Un pedido de compra ocupa menos de 1 KB. Los mensajes grandes son AppendEntries: la líder reenvía todas las entradas sin confirmar (`build_append_entries/2`, [`raft.ex`](../lib/levantar_vuelo/raft.ex)).
- Cada Pod tiene además 500–1000 pedidos HTTP en espera, con 30–100 MB.
- Al cerrar el vuelo, cada pedido en espera copia desde ETS el vuelo cerrado completo en `fallback_historico` (85 KB). La memoria del Pod sube ~125 MB en 1 s.
- La memoria no se libera entre corridas. ~1000 conexiones HTTP inactivas por Pod retienen ~120 KB cada una. Un Pod nuevo empieza en ~110 MB. Después de una corrida, empieza en 230–280 MB.

Resultado. Depende del evento que ocurre primero:

| Evento | Resultado |
| :--- | :--- |
| Una líder confirma todos los asientos | El vuelo cierra correctamente. El tiempo máximo de espera de un comprador es 28 s. |
| Kubernetes termina 2 de los 3 Pods del vuelo | Queda 1 réplica. Una réplica sola no tiene mayoría y no puede elegir líder. El vuelo queda sin líder de forma permanente: no vende, no vence y no cierra. Si la réplica que queda está atrasada, el sistema pierde compras confirmadas. |

En 7 corridas con 3000 compradores:

- Kubernetes terminó Pods por memoria en 6 corridas.
- El vuelo quedó sin líder en 3 corridas. En 2, la réplica recreada estaba en `recovering` (tema 2). En 1, la líder anterior y la líder nueva terminaron en el mismo segundo.
- En 1 corrida, el sistema perdió como mínimo 30 compras confirmadas: 89 compras confirmadas al cliente y 59 pedidos en el log de la réplica que quedó.

**Por qué importa.**

- Es el escenario central del enunciado: muchos interesados compran al mismo tiempo los asientos de una oferta.
- El enunciado pide restaurar un nodo caído sin perder información sobre las reservas. Con esta carga, el sistema pierde compras confirmadas.
- El tema 2 considera "muy improbable" la falla de 2 réplicas casi al mismo tiempo. Esta estimación supone fallas independientes. Con esta carga, la misma causa termina los 2 Pods.
- La consistencia se mantiene: el sistema no vende un asiento 2 veces.

**Causa raíz.** El sistema no limita la cantidad de mensajes en el buzón de la líder. Si el heartbeat no sale a tiempo, las seguidoras consideran que la líder falló. La elección envía todos los pedidos pendientes a la líder nueva al mismo tiempo. Esta reacción aumenta la carga y no la reduce.

**Opciones.**

- Enviar el heartbeat desde un proceso separado, para que no espere detrás de los pedidos.
- Limitar la cantidad de entradas en cada AppendEntries.
- En `fallback_historico`, buscar solo la clave de idempotencia y no copiar el vuelo cerrado completo.
- Reducir la memoria que retienen las conexiones HTTP inactivas.
- Aumentar los límites de memoria y CPU de los Pods. Esta opción mueve el límite, pero no cambia el comportamiento.
- Revisar la decisión del tema 2 con estos datos.

**Corrección.** Se aplicó el control de flujo de AppendEntries contra el reenvío cuadrático. No cambia las reglas de Raft.

- **Qué hace** (sección "Control de flujo" de [`raft.ex`](../lib/levantar_vuelo/raft.ex)). La líder tiene como máximo un AppendEntries sin respuesta por seguidora, y cada mensaje lleva como máximo 64 entradas (`RAFT_MAX_ENTRADAS_APPEND`). Las propuestas que llegan mientras tanto salen juntas en el mensaje siguiente. El heartbeat manda siempre: es el reintento si un mensaje se perdió.
- **Por qué no se sale de Raft.** La figura 2 del paper define qué lleva un AppendEntries (entradas desde `nextIndex`) y que la líder lo reintenta hasta que la seguidora responda. No obliga a mandar un mensaje por propuesta ni todo el log pendiente en cada uno. La tesis de Ongaro (§10.2) trata el batching y el pipelining como optimizaciones de implementación, y las implementaciones de producción hacen lo mismo: `MaxInflightMsgs` y `MaxSizePerMsg` en etcd/raft, `MaxAppendEntries = 64` en hashicorp/raft.
- **Por qué la seguridad no cambia.** La seguridad depende de la verificación de `prev_log_index` y `prev_log_term` en la seguidora, de la regla de voto y de la regla de confirmación por mayoría del término actual. Ninguna de las tres se tocó. Lo que cambia es cuándo y con cuántas entradas se manda cada mensaje: solo afecta el rendimiento.

Quedan sin aplicar: el heartbeat en otro proceso (con el riesgo de hacer parecer viva a una líder trabada), la copia del vuelo cerrado en `fallback_historico` y la memoria de las conexiones HTTP inactivas.

**Medición.** 3000 compradores contra 100 asientos, con k6 dentro de la red de kind (`K6_EN_KIND=1`), 3 Pods fijos y límites de 300m de CPU y 300 MiB por Pod. En todas las corridas se vendieron exactamente 100 asientos, sin compras dobles.

| Configuración | Corridas que pasan | Pods `OOMKilled` | Corridas con elecciones en plena venta | Tiempo hasta agotarse | Pico de memoria por Pod |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Sin corrección | 3 de 4 | 1 corrida | 2 de 4 | 1,8 – 40 s | hasta 293 MiB |
| Control de flujo de AppendEntries | 3 de 3 | 0 | 3 de 3 | 3,5 – 23,5 s | hasta 298 MiB |

Con el control de flujo no murió ningún Pod, pero hubo elecciones en plena venta en las 3 corridas. El pico de memoria sigue cerca del límite del Pod: las ~1000 conexiones HTTP abiertas por Pod siguen pendientes.

## Resueltos o descartados

- **Reserva en dos pasos.** No existe el concepto de reserva: una compra se confirma o se rechaza en un solo paso (decisión 3). Se puede quitar de la decisión 3 la línea "Pendiente: validar esta simplificación con el tutor".
- **Frase sobre exactly-once en `revision-plan-fase2.md`.** Es un documento de revisión de la Fase 2 y no afecta al diseño. Corregirla es opcional.
