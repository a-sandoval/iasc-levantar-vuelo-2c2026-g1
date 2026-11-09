# Plan Definitivo (v3) — Fase 3: Consenso Multi-Raft 100% en Memoria para Actores de Vuelos

## Cambios respecto de v2

- `:cluster_nuevo` se reemplaza por `:arranque_inicial`, que `publicar/1` manda a las $N$ réplicas que acaba de crear (sección 2, punto 4).
- `publicar/1` responde `201` recién cuando hay líder y la mayoría confirmó su `:no_op`; si no, detiene las réplicas y responde `503` (sección 2, punto 5).
- Nueva regla de seguridad: una réplica sale de `recovering` solo por `:arranque_inicial` o por un `AppendEntries` de una líder que la deja al día (sección 2).
- Se corrige el límite por pérdida de quórum: el vuelo no solo responde `503`, tampoco vence y no se recupera solo (sección 2).
- Reglas nuevas en la sección 3: validación antes de anotar en el log (7), recreación de réplicas faltantes del plan v1 (8), `listar/1` sin duplicados del plan v1 (9) y réplicas de un vuelo en nodos distintos (10).
- Se recuperan del plan v1 tres puntos que se habían perdido en v2: el vencimiento manejado por la líder con reprogramación al cambiar de líder (regla 4), la guardia anti-zombies al cerrar (regla 5) y la redirección a la líder con reintentos (regla 11).
- Los RPC entre réplicas se homogeneizan como el efecto `{:cast, peer, rpc}`, ejecutado con `GenServer.cast/2`.
- Regla 10: publicar exige `RAFT_CLUSTER_SIZE` nodos conectados; si no los hay, responde `503` en lugar de crear el vuelo con menos réplicas. Sin distribución, `RAFT_CLUSTER_SIZE` vale 1 por defecto.

## Objetivo

Distribuir los gestores de estado de vuelos activos ([`LevantarVuelo.Vuelo`](../lib/levantar_vuelo/vuelo.ex)) mediante una implementación propia de **Raft 100% en memoria RAM**, manteniendo consistencia fuerte (CP) sobre las compras de asientos y el cierre de cada oferta, **conservando `restart: :transient` en `VuelosSupervisor`**, **sin tablas ETS para vuelos activos (`VuelosRespaldo` eliminado)**, con **Handshake de Startup** al iniciar cada proceso y tamaño de grupo Raft configurable ($N$ impar para HPA).

La arquitectura mantiene intacto a [`LevantarVuelo.Vuelo.Core`](../lib/levantar_vuelo/vuelo/core.ex) como núcleo funcional de negocio y separa limpiamente en **un único proceso `GenServer` por réplica**:
1. **`LevantarVuelo.Raft` (`lib/levantar_vuelo/raft.ex`) [NUEVO]:** Módulo funcional puro (struct `%LevantarVuelo.Raft{}` + funciones puras sin `GenServer`, sin envíos de red y sin reloj) que implementa la máquina de estados Raft (`:follower` $\leftrightarrow$ `:candidate` $\leftrightarrow$ `:leader`), heartbeats, votación y replicación de log devolviendo `{nuevo_raft, efectos}`.
2. **`LevantarVuelo.Vuelo` (`lib/levantar_vuelo/vuelo.ex`) [MODIFICAR]:** El único proceso `GenServer` (`restart: :transient`) de la réplica, que custodia en su `state` tanto `%Raft{}` como `%Core{}`, ejecuta los timers de Erlang, envía/recibe los mensajes entre réplicas vía `GenServer.cast/2`, aplica las entradas comprometidas sobre `Vuelo.Core`, persiste el cierre en `VuelosHistoricos` y emite eventos SSE.

---

## 1. Separación de Responsabilidades dentro del Proceso `Vuelo`

| Aspecto | `LevantarVuelo.Raft` (`lib/levantar_vuelo/raft.ex`) | `LevantarVuelo.Vuelo` (`lib/levantar_vuelo/vuelo.ex`) |
| :--- | :--- | :--- |
| **Naturaleza** | Módulo funcional puro (struct `%Raft{}`, cero procesos extra). | El único `GenServer` (`restart: :transient`) por réplica + Fachada pública (`publicar/1`, `comprar/4`, `obtener/1`, `listar/1`). |
| **Qué estado guarda** | `%Raft{}`: `me`, `peers`, `role` (`:follower \| :candidate \| :leader`), `leader_id`, `current_term`, `voted_for`, `votes_received`, `recovering`, `active_peers`, `log`, `commit_index`, `last_applied`, `next_index`, `match_index`. | `%{raft: %Raft{}, core: %Core{}, pending_clients: %{index => from}, election_timer: ref, heartbeat_timer: ref, expiracion_timer: ref, vence_en: ms, attrs_iniciales: map}`. |
| **Qué decide** | Transiciones de rol de Raft, validación de términos, otorgamiento de votos, entrada `:no_op` al asumir liderazgo, step-down por pérdida de quórum, armado de `AppendEntries` y avance del `commit_index`. | Handshake de startup al iniciar, vencimiento de la oferta (`:timeout_expiracion`), ejecución de entradas comprometidas en `Vuelo.Core`, respuestas `GenServer.reply/2`, volcado a `VuelosHistoricos` y cierre `:normal`. |
| **Cómo se conectan** | Cada función de `Raft` recibe `(raft, evento)` y retorna `{nuevo_raft, efectos}` (`{:cast, peer, rpc}`, `:reset_election_timer`, `:start_heartbeat_timer`, `:stop_heartbeat_timer`, `{:committed, entries}`, `:lost_leadership`). | En `handle_call/3`, `handle_cast/2` y `handle_info/2`, `Vuelo` invoca a `Raft.*`, actualiza `state.raft` y ejecuta `ejecutar_efectos_raft(state, efectos)`. |

---

## 2. Ciclo de Vida con `restart: :transient`, Handshake de Startup y Cero ETS

> [!IMPORTANT]
> **1. Todo el estado activo vive en el `GenServer` de `Vuelo` (Eliminación de `VuelosRespaldo` y Cero ETS para Vuelos Activos):**
> - Se elimina por completo `lib/levantar_vuelo/store/vuelos_respaldo.ex` y su tabla en `LocalStore`. No se agrega ninguna otra tabla ETS para vuelos activos.
> - Se mantiene **`use GenServer, restart: :transient`** en `LevantarVuelo.Vuelo`:
>   - Cuando el vuelo cierra por agotamiento o expiración, todas las réplicas terminan con `{:stop, :normal, state}` y `VuelosSupervisor` no las reinicia.
>   - Cuando una réplica sufre un crash inesperado (`kill`), su `VuelosSupervisor` local la reinicia automáticamente con sus `attrs` originales.

> [!IMPORTANT]
> **2. Arranque como `:follower` en `recovering` + `:arranque_inicial` desde `publicar/1` + Handshake de Startup:**
> Para que un reinicio de `DynamicSupervisor` (`:transient`) jamás pueda hacer que una réplica se autoproclame líder en el término 1 con el log vacío:
> - **En `attrs` todas las réplicas nacen como `:follower` en `current_term = 0, log = [], recovering: true`**. Ninguna réplica tiene `leader?: true` fijo en sus `attrs`.
> - **Al iniciar en `init/1` (Handshake de Startup estilo Data Store):**
>   1. Verifica `VuelosHistoricos.obtener(id)`: si el vuelo ya cerró, retorna `{:stop, :normal}`.
>   2. Envía por `GenServer.cast/2` un **`{:raft_rpc, {:startup_handshake, me, self()}}`** a todos los demás `peers` del vuelo.
>   3. **Si es un reinicio tras caída y ya existe un Líder activo:** el Líder recibe `{:startup_handshake, peer, pid}`, retrocede `next_index[peer] = 1` y le envía inmediatamente un `AppendEntries` con el `current_term`, el `leader_id`, todo el `log` desde `index = 1` y el `leader_commit`. La réplica reiniciada aplica todas las entradas sobre su `Core` inicial, queda sincronizada al 100% y pasa a `recovering: false`.
>   4. **Si es la publicación original del vuelo (`Vuelo.publicar/1`):** luego de levantar las $N$ réplicas, `publicar/1` le envía por `GenServer.cast/2` el mensaje **`:arranque_inicial`** a **cada uno de los $N$ pids** que acaba de crear, y a la réplica local además `{:arranque_inicial, postularse: true}`. Las $N$ réplicas salen de `recovering` (pueden votar) y la local dispara la primera elección en $\sim 10\text{ ms}$.
>      - **Por qué es seguro:** esas réplicas son nuevas de verdad (nunca votaron ni tuvieron log), así que no hay nada que se puedan haber olvidado. Quien decide que son nuevas es `publicar/1`, el único que lo sabe con certeza porque las acaba de crear.
>      - **Por qué no lo recibe una réplica reiniciada:** `:arranque_inicial` viaja como mensaje, por fuera de `attrs`. El supervisor (`:transient`) reinicia una réplica llamando a `start_link(attrs)` con los mismos `attrs`, nunca reenvía ese mensaje; por lo tanto una réplica reiniciada **siempre** nace en `recovering: true` y se sincroniza de la líder por el Handshake de Startup.
>      - **No se infiere de las otras réplicas:** una réplica no decide que el vuelo es nuevo porque sus pares estén en `current_term = 0`. Una réplica reiniciada también está en el término 0, así que ese dato no distingue "nueva" de "perdió la memoria".
>   5. **`publicar/1` no responde hasta que el vuelo tiene líder:** después de mandar `:arranque_inicial`, espera (con un timeout de ~1 s) a que la réplica local le avise que ganó la elección **y que la mayoría confirmó su `:no_op`**. Recién ahí responde `201` y emite `:vuelo_publicado`. Si vence el timeout (por ejemplo, porque no arrancó una mayoría de réplicas), detiene las réplicas que levantó y responde `503`. Así nunca se publica un vuelo que no puede vender.
> - **Reglas de seguridad de voto:**
>   1. Mientras `recovering: true`, la réplica **no otorga votos en `RequestVote` ni inicia elecciones**.
>   2. Una réplica que ya conoce al líder del término actual (`leader_id != nil` en `current_term`) o que ya votó (`voted_for != nil`) **no otorga su voto a ningún otro candidato en ese mismo término**.
>   3. Una réplica sale de `recovering` solo de dos formas: por `:arranque_inicial` (únicamente en la publicación) o al recibir un `AppendEntries` de una líder con `term >= 1` que la deja al día hasta el `leader_commit`. Ninguna otra respuesta de sus pares la saca de `recovering`.
> - **Límite documentado en `decisiones-de-diseno.md` (pérdida de quórum por una réplica en `recovering`):** sin disco ni ETS local, una réplica reiniciada no vota hasta ponerse al día. Si en un grupo de $N=3$ una réplica está en `recovering` y la líder se cae antes de sincronizarla, quedan dos procesos vivos pero solo uno puede votar: equivale a perder 2 de 3 réplicas.
>   - **No hay líder:** las compras responden `503`. El vuelo prioriza consistencia fuerte (CP): nunca sobrevende.
>   - **El vuelo tampoco vence:** el timer de vencimiento solo corre en la líder, así que no se propone `{:expirar, ...}`, no se escribe el histórico, no se emite el aviso de cierre y el vuelo sigue figurando como activo.
>   - **No se recupera solo:** la réplica en `recovering` solo sale de ese estado con un `AppendEntries` de una líder, y ninguna réplica puede ganar una elección. Tampoco hay líder que recree réplicas faltantes (regla 8).
>   - **Ventana:** desde que la réplica se reinicia hasta que recibe el log de la líder. Normalmente es un viaje de ida y vuelta; si coincide con una elección, dura hasta que termina. Con `RAFT_CLUSTER_SIZE = 5` hacen falta tres fallas casi simultáneas en lugar de dos.

---

## 3. Reglas de Corrección y Comportamiento de Raft Incorporadas

1. **Entrada `:no_op` al asumir un nuevo Líder (§5.4.2 de Raft):**
   - En `Raft.become_leader/1`, el nuevo líder anexa inmediatamente en su log una entrada `{:no_op}` con su `current_term` actual y la envía en su primera ronda de `AppendEntries`.
   - Así, apenas la mayoría confirma ese `:no_op`, quedan comprometidas de inmediato todas las entradas de términos anteriores que hubieran quedado pendientes del líder previo, sin esperar a que entre una nueva compra.
2. **Step-down de Líder aislado en una partición (Check Quorum):**
   - El Líder registra en `active_peers` qué seguidores respondieron `AppendEntriesReply` recientemente.
   - Si en un clúster con `length(peers) > 1` transcurre una ventana de `election_timeout` sin haber recibido respuestas de una mayoría (`MapSet.size(active_peers) + 1 < quorum_size(peers)`), el Líder aislado ejecuta `become_follower(raft, raft.current_term, nil)` (deja de creerse líder) y libera a los clientes pendientes con `503` (`{:error, :no_disponible}`).
3. **Liberación inmediata de `pending_clients` al perder el liderazgo + Idempotencia en reintentos internos:**
   - Cuando una réplica que era `:leader` pasa a `:follower` (porque vio un `term` mayor o perdió quórum), emite el efecto `:lost_leadership`. `Vuelo` recorre todos los `from` de `state.pending_clients`, les responde de inmediato `GenServer.reply(from, {:error, :no_disponible})` (`503`) y limpia el mapa para que ningún cliente quede colgado 5 segundos.
   - En `Vuelo.comprar/4`, si el cliente HTTP no envió `idempotency_key`, se utiliza `metadata.compra_id` como clave de idempotencia efectiva durante los reintentos internos de esa llamada (`reservar`), impidiendo comprar dos veces si el líder cayó justo después de replicar.
4. **Vencimiento de la oferta manejado por la líder (como en el plan v1) y rechazo de compras posteriores a `vence_en`:**
   - **Datos fijados una sola vez, en la frontera:** `publicar/1` calcula `publicado_en = System.system_time(:millisecond)` y `vence_en = publicado_en + tiempo_oferta_ms` y los pasa en los `attrs` a las $N$ réplicas. Así, una réplica reiniciada por el supervisor recibe el mismo `vence_en` y no vuelve a empezar la oferta. De la misma forma, `Vuelo.comprar/4` fija `metadata.timestamp` y `metadata.compra_id` antes de proponer `{:reservar, usuario_id, seleccion, idempotency_key, metadata}`.
   - **Solo la líder tiene el timer de vencimiento:** cuando suena `:timeout_expiracion`, propone `{:expirar, cerrado_en}` en el log. Las seguidoras nunca expiran por su reloj local: solo cuando aplican esa entrada comprometida.
   - **Cambio de líder:** al asumir, la nueva líder calcula `vence_en - ahora`. Si es $> 0$, programa su timer por el tiempo restante; si es $\le 0$ (la líder anterior cayó justo antes de expirar), propone `{:expirar, ahora}` de inmediato. Al perder el liderazgo, cancela su timer.
   - Al aplicar una entrada `{:reservar, usuario_id, seleccion, key, metadata}` en `aplicar_entradas_comprometidas/2`, si `state.vence_en != nil and metadata.timestamp >= state.vence_en`, la compra no descuenta asientos y responde `{:error, :vuelo_expirado}`, cubriendo el intervalo entre el reloj de vencimiento y la confirmación de `{:expirar, cerrado_en}`.
5. **Aviso de cierre determinista desde todas las réplicas:**
   - Al comprometerse el cierre (`:agotado` con `cerrado_en = metadata.timestamp` de la última compra, o `:expirado` con `cerrado_en` de `{:expirar, cerrado_en}`), cada réplica que aplica el cierre guarda en `VuelosHistoricos` y emite el evento con ese `cerrado_en` canónico. Como `Notificaciones` (Fase 2) genera un ID determinista y deduplica en su 2P-Set (despachando a SSE solo si es `:nueva`), aunque el Líder muera justo al cerrar, los Followers garantizan que la notificación nunca se pierda y nunca se duplique.
   - Antes de terminar, la líder manda un último `AppendEntries` con el `leader_commit` final, para que las seguidoras apliquen el cierre en ese mismo instante sin esperar un `election_timeout`.
   - **Guardia anti-zombies (como en el plan v1):** si una seguidora estuvo desconectada durante el cierre, cuando le vence `:election_timeout` y antes de llamar a `Raft.handle_election_timeout/1`, verifica `VuelosHistoricos.obtener(id)`. Si el vuelo ya está en históricos (porque le llegó por el `Reconciler` de la Fase 2), termina con `{:stop, :normal, state}` en lugar de postularse. Además, `VuelosHistoricos` le avisa a las réplicas locales con `:vuelo_cerrado_en_historico` apenas guarda o recibe el histórico.
6. **Clave `{id, me}` en `VuelosRegistry` y Alcance Limpio (Sin `agregar_nodo`/`quitar_nodo`):**
   - No incluimos `agregar_nodo/2` ni `quitar_nodo/2` (el escalado horizontal con HPA se resuelve seleccionando hasta `RAFT_CLUSTER_SIZE` nodos distintos entre los disponibles para cada vuelo nuevo, ver regla 10).
   - En `LevantarVuelo.VuelosRegistry`, cada réplica se registra con la clave `{to_string(id), me}`, permitiendo correr tanto 1 réplica por nodo en Docker como $N=3$ réplicas en un mismo nodo durante `mix test`.
7. **Validación de la compra antes de anotarla en el log:**
   - Anotar una entrada en el log es irreversible: una vez comprometida, **todas** las réplicas la van a aplicar, en el mismo orden, con el mismo código. Si aplicarla hiciera fallar a `Vuelo.Core`, fallarían las $N$ réplicas a la vez y el vuelo perdería la mayoría de golpe.
   - Por eso se separan dos validaciones:
     - **Forma (antes del log):** `Vuelo.comprar/4` ya valida `vuelo_id`, `usuario_id` e `idempotency_key`; además, la líder valida la selección con `Core.normalizar_seleccion/1` antes de llamar a `Raft.propose/2`. Si algo es inválido, responde `{:error, :parametros_invalidos}` (`400`) sin anotar nada.
     - **Cupo, idempotencia y vencimiento (al aplicar):** dependen del orden de las compras, así que se deciden al aplicar la entrada comprometida, igual en todas las réplicas. Una compra rechazada por falta de cupo **sí** queda en el log, como entrada rechazada.
8. **Recreación de réplicas faltantes (como en el plan v1):**
   - Si la líder no encuentra en `:pg` la réplica de un `peer` cuyo nodo está conectado (por ejemplo, porque el nodo se cayó y volvió a arrancar vacío), `enviar_a_replica/3` la vuelve a crear en ese nodo con `VuelosSupervisor`, con los `attrs` originales y **sin** `:arranque_inicial`. La réplica recreada nace en `recovering: true` y se pone al día con el próximo `AppendEntries`, igual que una réplica reiniciada por el supervisor.
   - Si la réplica ya existe, el registro único `{id, me}` en `VuelosRegistry` hace que el segundo arranque falle con `:already_started`, sin efectos.
9. **`listar/1` sin duplicados (como en el plan v1):**
   - Como las $N$ réplicas de un vuelo están en `:pg.get_members(:pg, :vuelos_activos)`, `Vuelo.listar/1` agrupa los estados por `vuelo.id` y se queda con el de mayor `version` (la réplica más al día), y descarta cualquier `id` que ya esté en `VuelosHistoricos`.
10. **Réplicas de un mismo vuelo en nodos distintos:**
    - `publicar/1` elige los nodos con `[node() | Enum.take_random(Node.list(), n - 1)]`, como en el plan v1. `Node.list/0` no incluye al nodo local ni repite nodos, así que las réplicas quedan siempre en nodos distintos, y la réplica local es la que se postula primero.
    - Dos réplicas del mismo vuelo en un mismo nodo no suman tolerancia a fallos: si ese nodo se cae, se pierden las dos a la vez.
    - Si hay menos nodos conectados que `RAFT_CLUSTER_SIZE`, `publicar/1` no crea ninguna réplica y responde `{:error, :no_disponible}` (`503`). Motivos:
      - **Sin disco, las réplicas reemplazan al almacenamiento estable.** Raft asume que `current_term`, `voted_for` y el log se guardan en disco antes de responder un RPC. Nosotros no tenemos disco: lo que garantiza que una compra confirmada no se pierda es que esté en la memoria de una mayoría de réplicas en nodos distintos, con el supuesto de que nunca pierde la memoria más de una minoría a la vez (el mismo de *Viewstamped Replication*). Un grupo más chico no cumple ese supuesto: con 1 réplica, la única copia de las compras está en un proceso, y si se cae, el supervisor la reinicia en `recovering` sin líder que la ponga al día.
      - **El grupo tiene que ser el mismo para todos.** En Raft la lista de réplicas es fija y conocida; no sale de quién está conectado. Si cada lado de una partición armara el grupo con los nodos que ve, podrían quedar dos grupos para el mismo vuelo (con el mismo `id`, que sale de aerolínea, número y fecha y hora), cada uno con su líder y su cupo. Exigiendo los $N$ nodos, el lado aislado no puede publicar.
      - El costo: con un nodo caído no se pueden publicar vuelos nuevos (los ya publicados siguen vendiendo mientras tengan mayoría). Es coherente con tratar el cupo como CP.
    - Sin distribución (`mix run` suelto, sin `CLUSTER_NODES` ni `--sname`), `RAFT_CLUSTER_SIZE` vale 1 por defecto: no puede haber otro nodo, y así se puede seguir usando la aplicación en un solo nodo, sabiendo que ahí cada vuelo tiene una sola réplica y no tolera caídas. Con distribución, el valor por defecto sigue siendo 3.
    - Excepción para `mix test` (un solo nodo): una opción de configuración permite crear las $N$ réplicas en el mismo nodo, identificadas como `{node(), número_de_réplica}`, para poder probar caídas de réplicas.
11. **Redirección a la líder con reintentos (como en el plan v1):**
    - Cada réplica se une en `:pg` al grupo del vuelo (`{:vuelo, id}`, con las $N$ réplicas) y a uno propio (`{:vuelo, id, me}`), para que la fachada y la líder puedan encontrar a una réplica puntual.
    - `Vuelo.comprar/4` le pide la compra a cualquier réplica del vuelo (preferentemente la local). Si es seguidora, responde `{:redirect, leader_id}` y la fachada reintenta contra la réplica `leader_id`; si la seguidora no conoce líder (`leader_id: nil`, hay una elección en curso), la fachada espera un poco y reintenta.
    - Los reintentos son pocos y con espera creciente (por ejemplo, 20, 40, 80 y 160 ms), siempre con la misma `metadata` y la misma clave de idempotencia (regla 3). Si se agotan sin encontrar una líder que confirme, responde `{:error, :no_disponible}` (`503`).
    - La redirección es interna: el cliente HTTP solo ve la respuesta final de la compra.

---

## 4. Diagrama de Flujo Completo (Handshake, Elección, Compra CP y Cierre)

```mermaid
sequenceDiagram
    autonumber
    actor Cliente as Cliente HTTP
    participant Pub as publicar/1
    participant R1 as Réplica 1 (Nodo 1)
    participant R2 as Réplica 2 (Nodo 2)
    participant R3 as Réplica 3 (Nodo 3)
    participant ETS as VuelosHistoricos (ETS)

    Note over R1, R3: 1. Publicación: las 3 nacen como Follower (term=0, recovering: true)
    Pub->>R1: GenServer.cast {:arranque_inicial, postularse: true}
    Pub->>R2: GenServer.cast :arranque_inicial
    Pub->>R3: GenServer.cast :arranque_inicial
    Note over R1, R3: Las 3 salen de recovering (son nuevas, pueden votar)
    R1->>R1: Candidate en ~10 ms (term=1, vota por R1)
    R1->>R2: GenServer.cast {:raft_rpc, RequestVote(term=1, cand=R1)}
    R1->>R3: GenServer.cast {:raft_rpc, RequestVote(term=1, cand=R1)}
    R2-->>R1: GenServer.cast {:raft_rpc, RequestVoteReply(term=1, granted=true)}
    Note over R1: Mayoría alcanzada (2/3) -> Leader (term=1) + propone :no_op (idx=1)
    R1->>R2: GenServer.cast {:raft_rpc, AppendEntries(term=1, leader=R1, entries=[idx=1 :no_op])}
    R1->>R3: GenServer.cast {:raft_rpc, AppendEntries(term=1, leader=R1, entries=[idx=1 :no_op])}
    R2-->>R1: GenServer.cast {:raft_rpc, AppendEntriesReply(success=true, match_idx=1)}
    R1-->>Pub: Líder elegida y :no_op confirmado
    Pub-->>Cliente: 201 + evento :vuelo_publicado

    Note over Cliente, R3: 2. Compra en Follower R2 -> Redirección a Líder R1
    Cliente->>R2: POST /reservas
    R2-->>Cliente: {:redirect, R1} -> reenvía internamente con idempotency_key = compra_id
    Cliente->>R1: GenServer.call {:reservar, usr, asientos, key, meta}
    R1->>R2: GenServer.cast {:raft_rpc, AppendEntries(idx=2 {:reservar, ...})}
    R1->>R3: GenServer.cast {:raft_rpc, AppendEntries(idx=2 {:reservar, ...})}
    R2-->>R1: GenServer.cast {:raft_rpc, AppendEntriesReply(success=true, match_idx=2)}
    Note over R1: Commit idx=2 -> Core.comprar_asientos -> GenServer.reply {:ok, compra}

    Note over R1, R3: 3. Si R2 sufre un crash (:transient la reinicia en recovering: true)
    R2->>R1: GenServer.cast {:raft_rpc, {:startup_handshake, R2, PID_R2}}
    R1->>R2: GenServer.cast {:raft_rpc, AppendEntries(term=1, entries=[1..2], commit=2)}
    Note over R2: Aplica [1..2] sobre Core virgen -> recovering: false (100% al día)
```

---

## 5. Cambios Propuestos por Archivo

### Componente 1: Eliminación de `VuelosRespaldo`
#### [DELETE] [vuelos_respaldo.ex](../lib/levantar_vuelo/store/vuelos_respaldo.ex)
#### [MODIFY] [local_store.ex](../lib/levantar_vuelo/store/local_store.ex)
#### [MODIFY] [reconciler.ex](../lib/levantar_vuelo/store/reconciler.ex)
#### [MODIFY] [vuelos_historicos.ex](../lib/levantar_vuelo/store/vuelos_historicos.ex)
- Quitar `VuelosRespaldo` de todos los módulos. En `VuelosHistoricos`, al guardar o hacer merge de un histórico, enviar `:vuelo_cerrado_en_historico` a las réplicas locales en `:pg.get_local_members(:pg, {:vuelo, id})`.

---

### Componente 2: Motor de Consenso Puro (`LevantarVuelo.Raft`)
#### [NEW] `lib/levantar_vuelo/raft.ex`
- Struct `%LevantarVuelo.Raft{}` y `%LevantarVuelo.Raft.LogEntry{index, term, command}`.
- Funciones puras que retornan `{%Raft{}, [efecto]}`:
  - `new(me, peers, opts \\ [])`
  - `become_follower(raft, term, leader_id \\ nil)` (emite `:lost_leadership` si antes era `:leader`).
  - `become_candidate(raft)` (ignorado si `recovering: true`).
  - `become_leader(raft)` (anexa entrada `{:no_op}` en el término actual y emite los primeros `AppendEntries`).
  - `handle_arranque_inicial(raft, postularse?)` (solo la invoca `publicar/1` en la creación del vuelo: pasa a `recovering: false`; si `postularse?` es `true`, emite un timer de elección corto de ~10 ms).
  - `handle_startup_handshake(raft, peer)` (si es `:leader`, resetea `next_index[peer] = 1` y le envía `AppendEntries` inmediato con todo el log; si no es líder, lo ignora: la réplica reiniciada espera el próximo heartbeat de la líder).
  - `handle_election_timeout(raft)` (si es `:follower` o `:candidate` con `recovering: false`, inicia elección; si es `:leader`, verifica `active_peers` para step-down si perdió mayoría).
  - `handle_request_vote(raft, rpc)` (rechaza si `recovering: true`, si `term < current_term`, si en el mismo término ya tiene `leader_id != nil` o `voted_for` distinto, o si el log del candidato no está al día).
  - `handle_request_vote_reply(raft, rpc)`
  - `handle_heartbeat_timeout(raft)`
  - `propose(raft, command)`
  - `handle_append_entries(raft, rpc)` (actualiza `leader_id`, reconcilia log y avanza `commit_index`; pasa a `recovering: false` solo si el mensaje viene de una líder con `term >= 1` y el log quedó al día hasta `leader_commit`).
  - `handle_append_entries_reply(raft, rpc)` (registra `from` en `active_peers`, actualiza `match_index`/`next_index` y avanza `commit_index`).

---

### Componente 3: Actor de Vuelo (`LevantarVuelo.Vuelo` y `VuelosSupervisor`)
#### [MODIFY] [runtime.exs](../config/runtime.exs)
- Añadir `RAFT_CLUSTER_SIZE` (default `3` con distribución, `1` sin distribución; regla 10), `RAFT_HEARTBEAT_MS` (`50`), `RAFT_ELECTION_MIN_MS` (`150`) y `RAFT_ELECTION_MAX_MS` (`300`).
#### [MODIFY] [vuelos_supervisor.ex](../lib/levantar_vuelo/vuelos_supervisor.ex)
- `iniciar_vuelo_en_cluster(peers, attrs)`: si no hay `RAFT_CLUSTER_SIZE` nodos conectados, responde `{:error, :no_disponible}` sin crear nada (regla 10). Si los hay, levanta las $N$ réplicas en `peers` (todas en `recovering: true`), y recién cuando están todas creadas envía `:arranque_inicial` a cada pid, con `postularse: true` para la réplica local, que gana la elección inicial en $\sim 10\text{ ms}$. Devuelve los pids para que `publicar/1` espere la confirmación del `:no_op` (o detenga las réplicas y responda `503` si vence el timeout).
#### [MODIFY] [vuelo.ex](../lib/levantar_vuelo/vuelo.ex)
- Mantener `use GenServer, restart: :transient`.
- Registro en `VuelosRegistry` con clave `{to_string(id), me}`.
- Comunicación entre réplicas Raft mediante `GenServer.cast/2` y `handle_cast({:raft_rpc, rpc}, state)`.
- `enviar_a_replica/3` con recreación de la réplica faltante en nodos conectados (regla 8).
- Validación de forma de la compra en la líder antes de `Raft.propose/2` (regla 7).
- `listar/1` agrupando por `vuelo.id` con la mayor `version` y filtrando históricos (regla 9).
- `publicar/1` eligiendo un nodo distinto para cada réplica, con la excepción configurable para `mix test`, y respondiendo `503` si no hay nodos suficientes (regla 10).
- `publicar/1` fijando `publicado_en` y `vence_en` en los `attrs`; timer de vencimiento solo en la líder, reprogramado al asumir y cancelado al perder el liderazgo (regla 4).
- Guardia anti-zombies en `:election_timeout` contra `VuelosHistoricos` y manejo de `:vuelo_cerrado_en_historico` (regla 5).
- `comprar/4` siguiendo `{:redirect, leader_id}` con reintentos de espera creciente y `503` al agotarlos; grupos `:pg` `{:vuelo, id}` y `{:vuelo, id, me}` (regla 11).
- Aplicación de `{:committed, entries}` sobre `Vuelo.Core` verificando `metadata.timestamp < vence_en`, respondiendo a `pending_clients`, enviando el último `AppendEntries` con `leader_commit` al cerrar y deteniendo todas las réplicas con `{:stop, :normal, state}`.

---

### Componente 4: Tests y Documentación
#### [NEW] `test/levantar_vuelo/raft_test.exs`
- Pruebas unitarias puras de `LevantarVuelo.Raft` (elección, split vote, resolución de conflictos en el log, avance de `commit_index` para $N = 1, 3, 5$ (como en el plan v1), `:no_op` al asumir, bloqueo de voto con `recovering: true` o `leader_id` conocido, step-down de líder aislado, replicación `AppendEntries`, reconstrucción desde `term: 0, log: []`, salida de `recovering` solo por `:arranque_inicial` o por `AppendEntries` de una líder, y que una réplica en `recovering` no sale de ese estado por respuestas de pares en el término 0).
#### [MODIFY] [vuelo_test.exs](../test/levantar_vuelo/vuelo_test.exs) y [reconciler_test.exs](../test/levantar_vuelo/store/reconciler_test.exs)
- Quitar referencias a `VuelosRespaldo` y sumar pruebas de integración Multi-Raft (redirección Follower $\to$ Líder, caída del Líder y nueva elección con `:no_op`, Handshake de Startup tras reinicio `:transient`, `publicar/1` que responde recién con líder y `:no_op` confirmado (o `503` si no arranca una mayoría), rechazo `503` en líder aislado, cierre coordinado, compra con selección inválida rechazada con `400` sin anotarse en el log, `listar/1` con un solo registro por vuelo, recreación de una réplica faltante en `recovering`, vencimiento del vuelo aunque la líder se caiga antes de expirar, réplica desconectada que termina al encontrar el vuelo en históricos, compra que llega a una seguidora y se confirma en la líder, y `publicar/1` que responde `503` sin crear réplicas si faltan nodos (regla 10)).
#### [MODIFY] [decisiones-de-diseno.md](decisiones-de-diseno.md) y [DIAGRAMAS.md](../diagramas/DIAGRAMAS.md)

---

## Plan de Verificación
1. **Suite ExUnit:** `mix test` (100% en verde).
2. **Clúster Docker (3 nodos):** `./scripts/cluster_test.sh`, `./scripts/caida.sh` y `./scripts/cluster_resiliencia.sh` (que también verifica que, con un nodo caído, publicar responde `503`).
