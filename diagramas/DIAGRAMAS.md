# Diagramas de Arquitectura y Secuencia — Levantar Vuelo

Este documento contiene la especificación formal en formato **Mermaid** de los diagramas de arquitectura y flujos distribuidos del sistema. Se previsualizan de manera nativa e interactiva directamente en GitHub, GitLab o VS Code, y pueden exportarse a PNG o SVG utilizando [Mermaid Live Editor](https://mermaid.live).

---

## 1. Árbol de Supervisión OTP (Fase 3: réplicas Raft + Data Store AP)

Muestra la contención de fallas (*Blast Radius*) separando el dominio de negocio (`CoreSupervisor`), la capa perimetral web (`WebSupervisor`) y la malla de interconexión (`Cluster.Supervisor`).
Incluye el orden estricto de arranque (Web antes de Cluster) para evitar condiciones de carrera durante el descubrimiento, el `Reconciler` de Anti-Entropy y el aislamiento total en memoria RAM (ETS). Cada nodo supervisa las réplicas de los vuelos que le tocaron; cada réplica guarda el protocolo (`%Raft{}`) y el vuelo (`%Core{}`) en su propio estado.

```mermaid
graph TD
    App["LevantarVuelo.Application<br><i>(:one_for_one)</i>"]
    
    CoreSup["LevantarVuelo.CoreSupervisor<br><i>(1. Dominio de Negocio :one_for_one)</i>"]
    WebSup["LevantarVuelo.WebSupervisor<br><i>(2. Capa Web y Streaming :one_for_one)</i>"]
    ClusterSup["Cluster.Supervisor<br><i>(3. libcluster mesh)</i>"]
    
    App --> CoreSup
    App --> WebSup
    App --> ClusterSup
    
    %% Core Children
    LocalStore["LevantarVuelo.Store.LocalStore<br><i>(GenServer Owner 4 tablas ETS)</i>"]
    Reconciler["LevantarVuelo.Store.Reconciler<br><i>(GenServer Anti-Entropy y Deltas)</i>"]
    GC["LevantarVuelo.Store.GarbageCollector<br><i>(Worker periódico TTL - 60s)</i>"]
    VuelosReg["LevantarVuelo.VuelosRegistry<br><i>(Registry :unique - clave {id, réplica})</i>"]
    VuelosSup["LevantarVuelo.VuelosSupervisor<br><i>(DynamicSupervisor - max_restarts: 100)</i>"]
    
    CoreSup --> LocalStore
    CoreSup --> Reconciler
    CoreSup --> GC
    CoreSup --> VuelosReg
    CoreSup --> VuelosSup
    
    VueloActor["LevantarVuelo.Vuelo<br><i>(Réplica Raft: restart: :transient)<br>estado = %Raft{} + %Core{}</i>"]
    VuelosSup -.->|Supervisa dinámicamente| VueloActor
    VueloActor -.->|GenServer.cast RPC Raft| PG_Vuelo[":pg ({:vuelo, id, réplica})"]
    
    %% Tablas ETS custodiadas
    subgraph ETS_Tables ["Memoria RAM (Tablas :ets públicas)"]
        TabHist[":vuelos_historicos<br><i>(set - LWW por versión)</i>"]
        TabAlert[":suscripciones_alertas<br><i>(bag - G-Set)</i>"]
        TabRecib[":notificaciones_recibidas<br><i>(set - 2P-Set Add)</i>"]
        TabLeid[":notificaciones_leidas<br><i>(set - 2P-Set Tombstones)</i>"]
    end
    LocalStore --- TabHist
    LocalStore --- TabAlert
    LocalStore --- TabRecib
    LocalStore --- TabLeid
    
    %% Web Children
    SseReg["LevantarVuelo.SseRegistry<br><i>(Registry :duplicate - PIDs SSE)</i>"]
    SseDisp["LevantarVuelo.Web.SseDispatcher<br><i>(Consumer distribuido :pg)</i>"]
    Bandit["Bandit HTTP Server<br><i>(Plug Router en puertos 4001..4003)</i>"]
    
    WebSup --> SseReg
    WebSup --> SseDisp
    WebSup --> Bandit
    
    Reconciler -.->|difundir delta / join| PG_Rec[":pg (:store_reconcilers)"]
```

Imagen exportada: [`supervision.png`](supervision.png)

---

## 2. Arquitectura del Data Store AP Distribuido (Malla Leaderless Multi-Nodo)

Ilustra la arquitectura sin líder ($W=1, R=1$) de la Fase 2 en un clúster de 3 nodos (Docker o terminales locales):
1. **Acceso local inmediato:** Lecturas y escrituras en RAM sin esperas ni quórum bloqueante.
2. **Canal 1 (Deltas):** Difusión rápida *fire-and-forget* sobre `:pg` para reactividad en milisegundos.
3. **Canal 2 (Anti-Entropy):** Gossip periódico con jitter y handshake reactivo vía `:pg.monitor` para sanar pérdidas de red o caídas de nodos.

```mermaid
graph LR
    subgraph Nodo1 ["Nodo 1 (puerto 4001)"]
        HTTP1["API REST / SSE"]
        ETS1[("ETS Local RAM<br>• Suscripciones (G-Set)<br>• Históricos (LWW)<br>• 2P-Set Notif")]
        Rec1["Reconciler 1"]
        HTTP1 <-->|R=1, W=1| ETS1
        ETS1 <--> Rec1
    end

    subgraph Nodo2 ["Nodo 2 (puerto 4002)"]
        HTTP2["API REST / SSE"]
        ETS2[("ETS Local RAM<br>• Suscripciones (G-Set)<br>• Históricos (LWW)<br>• 2P-Set Notif")]
        Rec2["Reconciler 2"]
        HTTP2 <-->|R=1, W=1| ETS2
        ETS2 <--> Rec2
    end

    subgraph Nodo3 ["Nodo 3 (puerto 4003)"]
        HTTP3["API REST / SSE"]
        ETS3[("ETS Local RAM<br>• Suscripciones (G-Set)<br>• Históricos (LWW)<br>• 2P-Set Notif")]
        Rec3["Reconciler 3"]
        HTTP3 <-->|R=1, W=1| ETS3
        ETS3 <--> Rec3
    end

    %% Malla de replicación
    Rec1 <===>|"Canal 1: Difusión Rápida de Deltas (:pg fire-and-forget)"| Rec2
    Rec2 <===>|"Canal 1: Difusión Rápida de Deltas (:pg fire-and-forget)"| Rec3
    Rec1 <===>|"Canal 1: Difusión Rápida de Deltas (:pg fire-and-forget)"| Rec3

    Rec1 -.->|"Canal 2: Anti-Entropy Push-Pull Gossip (Gossip Tick ±20% Jitter + :pg.monitor Handshake)"| Rec2
    Rec2 -.->|"Canal 2: Anti-Entropy Push-Pull Gossip (Gossip Tick ±20% Jitter + :pg.monitor Handshake)"| Rec3
    Rec1 -.->|"Canal 2: Anti-Entropy Push-Pull Gossip (Gossip Tick ±20% Jitter + :pg.monitor Handshake)"| Rec3
```

Imagen exportada: [`data-store-ap.png`](data-store-ap.png)

---

## 3. Diagrama de Secuencia: Publicación de Oferta y Fan-Out SSE Inter-Nodo

Muestra el flujo cuando una aerolínea publica un vuelo en el `Nodo 1`: se crean las 3 réplicas (todas en `recovering`), se les manda `:arranque_inicial`, la réplica local gana la primera elección y `publicar` responde recién cuando la mayoría confirmó el `:no_op`. Después se notifica al bus `:pg` y se despacha en vivo al cliente SSE conectado al `Nodo 2`.

```mermaid
sequenceDiagram
    autonumber
    actor Aerolinea as Aerolínea / Cliente
    participant Router1 as Nodo 1: Web.Router
    participant VueloMod as Nodo 1: Vuelo.publicar/1
    participant R1 as Nodo 1: Réplica 1
    participant R2 as Nodo 2: Réplica 2
    participant R3 as Nodo 3: Réplica 3
    participant PG_Events as :pg (:cluster_eventos)
    participant Disp2 as Nodo 2: Web.SseDispatcher
    participant Notif2 as Nodo 2: Store.Notificaciones
    participant SseReg2 as Nodo 2: SseRegistry
    actor ClienteSSE as Usuario en Nodo 2 (SSE)

    Aerolinea->>Router1: POST /vuelos (aerolínea, número, ruta, fecha, cupos, tiempo_oferta)
    Router1->>VueloMod: publicar(params)
    VueloMod->>VueloMod: publicado_en y vence_en (una sola vez)
    VueloMod->>R1: VuelosSupervisor: iniciar réplica local (recovering)
    VueloMod->>R2: :erpc iniciar réplica (recovering)
    VueloMod->>R3: :erpc iniciar réplica (recovering)
    VueloMod->>R2: cast :arranque_inicial
    VueloMod->>R3: cast :arranque_inicial
    VueloMod->>R1: cast {:arranque_inicial, postularse: true}
    Note over R1, R3: Las 3 son nuevas: salen de recovering y pueden votar
    R1->>R2: RequestVote (término 1)
    R1->>R3: RequestVote (término 1)
    R2-->>R1: voto otorgado
    Note over R1: Mayoría (2/3): líder, anota :no_op
    R1->>R2: AppendEntries [:no_op]
    R1->>R3: AppendEntries [:no_op]
    R2-->>R1: ok (match 1)
    R1-->>VueloMod: {:vuelo_listo, id} (:no_op confirmado)
    VueloMod->>PG_Events: send({:evento_cluster, {:vuelo_publicado, core_con_timestamp}})
    Router1-->>Aerolinea: 201 Created

    Note over PG_Events, Disp2: Difusión de evento canónico a todos los nodos
    PG_Events->>Disp2: {:evento_cluster, {:vuelo_publicado, core}}
    Disp2->>Disp2: Suscripciones.buscar_suscriptores()
    Disp2->>Notif2: registrar_recibida(notificacion_canonica)
    Notif2-->>Disp2: {:ok, :nueva} (no existía en ETS)
    Disp2->>SseReg2: despachar_a_registry(usuario_id, notificacion)
    SseReg2->>ClienteSSE: chunk HTTP (data: notif_vuelo_publicado)
```

Imagen exportada: [`secuencia-publicacion.png`](secuencia-publicacion.png)

---

## 4. Diagrama de Secuencia: Compra con Raft y Two-Step Fallback (Hot Path)

Ilustra una compra que llega a una seguidora: la fachada sigue la redirección hasta la líder, que valida la forma del pedido, lo anota en el log, lo replica y responde recién cuando la mayoría lo tiene. Todas las réplicas aplican la entrada sobre su `Core`. Si el vuelo ya cerró, la compra se resuelve contra el histórico.

```mermaid
sequenceDiagram
    autonumber
    actor Cliente as Comprador en Nodo 3
    participant Router3 as Nodo 3: Web.Router
    participant VueloMod3 as Nodo 3: Vuelo.comprar/4
    participant PG as :pg ({:vuelo, id})
    participant R3 as Nodo 3: Réplica (seguidora)
    participant R1 as Nodo 1: Réplica (líder)
    participant R2 as Nodo 2: Réplica (seguidora)
    participant Hist3 as Nodo 3: VuelosHistoricos

    Cliente->>Router3: POST /reservas (vuelo_id, usuario_id, asientos, idempotency_key)
    Router3->>VueloMod3: comprar(vuelo_id, usuario_id, asientos, key)
    VueloMod3->>VueloMod3: exige key (400 si falta)<br>compra_id = key, timestamp
    VueloMod3->>PG: get_members({:vuelo, vuelo_id})

    alt Hot Path: el vuelo tiene réplicas vivas
        PG-->>VueloMod3: [pid_r3, ...]
        VueloMod3->>R3: GenServer.call({:reservar, ...})
        R3-->>VueloMod3: {:redirect, id, réplica_1}
        VueloMod3->>R1: GenServer.call({:reservar, ...})
        R1->>R1: valida la forma (Core.normalizar_seleccion)
        R1->>R1: Raft.propose: anota la entrada N y guarda el from
        R1->>R2: cast AppendEntries [N]
        R1->>R3: cast AppendEntries [N]
        R2-->>R1: ok (match N)
        Note over R1: Mayoría (2/3): entrada N confirmada
        R1->>R1: aplica en Core (cupo, idempotencia, vence_en)
        R1-->>VueloMod3: GenServer.reply {:ok, compra}
        VueloMod3-->>Router3: {:ok, compra}
        Router3-->>Cliente: 200 OK (Confirmada)
        R1->>R2: próximo heartbeat (leader_commit = N)
        R1->>R3: próximo heartbeat (leader_commit = N)
        Note over R2, R3: Las seguidoras aplican la entrada N en su Core
        opt Último asiento vendido (Agotado)
            Note over R1, R3: Cada réplica guarda el histórico, emite el evento y termina (:normal)
        end

    else Two-Step Fallback: vuelo ya finalizado en históricos
        PG-->>VueloMod3: [] (no quedan réplicas)
        VueloMod3->>Hist3: obtener(vuelo_id)
        Hist3-->>VueloMod3: {:ok, historico}
        VueloMod3-->>Router3: {:error, :vuelo_finalizado}
        Router3-->>Cliente: 410 Gone (Agotado o Expirado)
    end
```

Imagen exportada: [`secuencia-compra-raft.png`](secuencia-compra-raft.png)

Si mientras tanto hay una elección en curso (la seguidora no conoce líder, o la líder cae y responde `:no_disponible`), la fachada reintenta con espera creciente (20, 40, 80, 160 y 320 ms) y siempre con la misma clave, así que el reintento nunca compra dos veces. Si no aparece una líder, responde 503.

---

## 5. Diagrama de Secuencia: Cierre de Oferta por Expiración

Muestra cómo se cierra un vuelo cuando vence su oferta: el timer vive solo en la líder, el cierre entra al log como un comando más y cada réplica, al aplicarlo, guarda el histórico, emite el evento y termina.

```mermaid
sequenceDiagram
    autonumber
    participant L as Líder (Vuelo)
    participant S as Seguidoras (x2)
    participant H as VuelosHistoricos (ETS + Reconciler)
    participant D as SseDispatcher (cada nodo)
    participant U as Usuarios con alerta que aplica (SSE)

    Note over L: Al asumir: restante = vence_en - ahora<br/>Process.send_after(:expiracion, restante)<br/>(si ya pasó, propone :expirar enseguida)
    L->>L: dispara {:timer, :expiracion}
    L->>L: Raft.propose({:expirar, cerrado_en})
    L->>S: AppendEntries [{:expirar, cerrado_en}]
    S-->>L: ok (mayoría)
    L->>L: commit → aplica en Core: estado expirado
    L->>H: guarda histórico (LWW por versión) + delta a otros nodos
    L->>D: :pg :cluster_eventos {:vuelo_expirado, ...}
    D->>U: notificación de cierre (id determinista, sin duplicados)
    L->>S: último AppendEntries (leader_commit)
    L->>L: termina (:normal, no se reinicia)
    S->>S: aplican el cierre → histórico + evento (deduplicado) → terminan
    Note over S: Una réplica aislada termina al recibir el histórico<br/>por replicación o al vencer su timer y encontrarlo
```

Imagen exportada: [`secuencia-expiracion.png`](secuencia-expiracion.png)

**Aclaraciones:**

- **Solo la líder tiene el timer.** El cierre entra como un comando más del log (`{:expirar, cerrado_en}`), así que las 3 réplicas cierran en el mismo punto del log y con el mismo `cerrado_en`. Ninguna seguidora decide el cierre por su cuenta.
- **El cierre por agotamiento sigue el mismo flujo desde "aplica en Core".** La diferencia es que no lo dispara el timer, sino la compra que deja el cupo en 0 (ver el `opt` del [diagrama 4](#4-diagrama-de-secuencia-compra-con-raft-y-two-step-fallback-hot-path)), y el evento es `{:vuelo_agotado, ...}`.

---

## 6. Diagrama de Secuencia: Anti-Entropy Gossip (Handshake en Startup y Push-Pull)

Muestra cómo el `nodo3` se recupera tras una caída (`docker stop` $\rightarrow$ `docker start`):
1. `:pg.monitor` detecta la unión del proceso `Reconciler` en `nodo3` y dispara un **handshake reactivo de snapshots inmediato**.
2. Paralelamente, el temporizador periódico con jitter aleatorio selecciona un peer al azar para mantener el clúster convergente sin tormentas de broadcast.

```mermaid
sequenceDiagram
    autonumber
    participant Nodo3 as Nodo 3 (Recién iniciado)
    participant PG as :pg (:store_reconcilers)
    participant Nodo1 as Nodo 1 (Activo)
    participant Nodo2 as Nodo 2 (Activo)

    Note over Nodo3: 1. Arranque y Handshake Reactivo
    Nodo3->>PG: :pg.monitor(:pg, :store_reconcilers)
    Nodo3->>PG: :pg.join(:pg, :store_reconcilers, pid3)
    PG-->>Nodo1: {ref, :join, :store_reconcilers, [pid3]}
    PG-->>Nodo2: {ref, :join, :store_reconcilers, [pid3]}

    Nodo1->>Nodo3: {:anti_entropy_request, pid1, snapshot_completo_nodo1}
    Nodo3->>Nodo3: aplicar_snapshot(snapshot1) (Join CvRDT en RAM)
    Nodo3-->>Nodo1: {:anti_entropy_response, snapshot_completo_nodo3}

    Note over Nodo3: En <50ms Nodo 3 recuperó 100% de alertas e históricos

    Note over Nodo1, Nodo3: 2. Anti-Entropy Periódico Gossip con Jitter
    Nodo2->>Nodo2: Tick periódico (5000ms ± 20% jitter)
    Nodo2->>Nodo2: peer = Enum.random([nodo1, nodo3]) -> elige nodo3
    Nodo2->>Nodo3: {:anti_entropy_request, pid2, snapshot_nodo2}
    Nodo3->>Nodo3: aplicar_snapshot(snapshot2)
    Nodo3-->>Nodo2: {:anti_entropy_response, snapshot_nodo3}
    Nodo2->>Nodo2: aplicar_snapshot(snapshot3)
```

Imagen exportada: [`secuencia-anti-entropy.png`](secuencia-anti-entropy.png)

---

## 7. Diagrama de Secuencia: Migración de Sesión SSE entre Nodos (2P-Set Tombstone)

Demuestra cómo se resuelve la migración de un usuario entre nodos sin entrega duplicada:
1. `pedro` recibe su notificación pendiente en el `Nodo 3` (PULL).
2. `SseController` en `Nodo 3` marca la notificación como leída (`marcar_leida`), generando un *tombstone* en `@tab_leidas` y difundiéndolo al grupo `:pg`.
3. El `Nodo 2` inserta el *tombstone* en su `@tab_leidas` local.
4. Cuando `pedro` se reconecta al `Nodo 2`, el 2P-Set calcula $\text{Pendientes} = \text{Recibidas} \setminus \text{Leídas} = \emptyset$ y no duplica la entrega.

```mermaid
sequenceDiagram
    autonumber
    actor Pedro as Usuario "pedro"
    participant Nodo3_Router as Nodo 3: Router / SSE
    participant Nodo3_Notif as Nodo 3: Store.Notificaciones
    participant PG_Rec as :pg (:store_reconcilers)
    participant Nodo2_Notif as Nodo 2: Store.Notificaciones
    participant Nodo2_Router as Nodo 2: Router / SSE

    Note over Pedro, Nodo3_Router: 1. Conexión diferida en Nodo 3 (PULL de pendientes)
    Pedro->>Nodo3_Router: GET /notificaciones/stream?usuario_id=pedro
    Nodo3_Router->>Nodo3_Notif: obtener_pendientes("pedro")
    Nodo3_Notif-->>Nodo3_Router: [notif_pub_1]
    Nodo3_Router->>Pedro: chunk HTTP (data: notif_pub_1)

    Note over Nodo3_Router, PG_Rec: 2. Marca de leída y difusión del Tombstone
    Nodo3_Router->>Nodo3_Notif: marcar_leida("notif_pub_1", "pedro")
    Nodo3_Notif->>Nodo3_Notif: insert(:notificaciones_leidas, tombstone)
    Nodo3_Notif->>PG_Rec: difundir({:notif_leida, tombstone})

    PG_Rec->>Nodo2_Notif: {:replicar_delta, {:notif_leida, tombstone}}
    Nodo2_Notif->>Nodo2_Notif: merge_leidas([tombstone]) con extensión TTL

    Note over Pedro, Nodo2_Router: 3. Migración de sesión a Nodo 2 (Cero duplicación)
    Pedro->>Pedro: Corta socket en Nodo 3
    Pedro->>Nodo2_Router: GET /notificaciones/stream?usuario_id=pedro
    Nodo2_Router->>Nodo2_Notif: obtener_pendientes("pedro")
    Note over Nodo2_Notif: Recibidas \ Leídas = [] (Tombstone presente)
    Nodo2_Notif-->>Nodo2_Router: [] (Sin pendientes)
    Note over Nodo2_Router, Pedro: No se reenvía la notificación ya leída
```

Imagen exportada: [`secuencia-migracion-sse.png`](secuencia-migracion-sse.png)

---

## 8. Arquitectura de la Fase 3 (Raft en Memoria / Consenso CP + Data Store AP)

Vista de conjunto para la defensa: el hot path (compras de vuelos activos) usa consenso Raft propio y 100% en memoria RAM (Zero Disk), y el cold path (alertas, notificaciones e históricos) sigue en el almacén AP de la Fase 2. El núcleo puro (`Core`) es la máquina de estados que replican las réplicas.

```mermaid
graph TD
    Client["Cliente HTTP"] --> Router["Web.Router"]
    Router --> Service["LevantarVuelo.Vuelo (Fachada)"]
    
    subgraph HotPath_Raft ["Hot Path (CP): Raft en RAM"]
        RaftLeader["Réplica líder<br>(Quórum N/2 + 1)"]
        RaftFollowers["Réplicas seguidoras<br>(un nodo distinto cada una)"]
        RSM["Vuelo.Core<br><i>(Replicated State Machine Pura)</i>"]
        RSM2["Vuelo.Core<br><i>(misma secuencia de entradas)</i>"]
        RaftLeader <-->|"Log replicado en RAM<br>(GenServer.cast)"| RaftFollowers
        RaftLeader --> RSM
        RaftFollowers --> RSM2
    end

    Service -->|"Compra (redirección a la líder)"| RaftLeader
    
    subgraph ColdPath_CvRDT ["Cold Path (AP): catálogo e históricos"]
        Store["LocalStore (ETS en RAM)"]
        CvRDT["Suscripciones (G-Set)<br>Notificaciones (2P-Set con TTL)<br>VuelosHistoricos (LWW)"]
        RemoteNodes["Otros Nodos del Clúster<br>(Docker / K8s)"]
        Store --- CvRDT
        CvRDT ---|Anti-Entropy Reconciler| RemoteNodes
    end

    Service -.-> Store
    
    subgraph Reactive_Bus ["Bus de eventos y SSE"]
        PG[":pg (:cluster_eventos)"]
        SseDisp["SseDispatcher"]
        SSE["SseController (HTTP Chunked)"]
        PG --> SseDisp
        SseDisp --> SSE
    end

    RSM -.->|Broadcast| PG

    RSM -.->|"Al cerrar: VuelosHistoricos.guardar"| Store
```

Imagen exportada: [`arquitectura-fase3.png`](arquitectura-fase3.png)

---

## 9. Diagrama de Estados: Ciclo de Vida de una Réplica

Roles de Raft y el estado `recovering`. Solo las réplicas creadas al publicar reciben `:arranque_inicial`; una réplica reiniciada por el supervisor (o recreada por la líder cuando su nodo vuelve) nace en `recovering` y no vota ni se postula hasta que una líder la pone al día.

```mermaid
stateDiagram-v2
    [*] --> Recovering: init (siempre)
    Recovering --> Seguidora: arranque_inicial (solo al publicar)
    Recovering --> Seguidora: AppendEntries de una líder que la deja al día

    Seguidora --> Candidata: vence el timer de elección (150 a 300 ms)
    Candidata --> Candidata: elección sin mayoría (split vote), término + 1
    Candidata --> Lider: mayoría de votos, anota no_op
    Candidata --> Seguidora: AppendEntries o término mayor
    Lider --> Seguidora: término mayor o sin respuesta de la mayoría (check quorum)

    Seguidora --> [*]: aplica el cierre o encuentra el vuelo en el histórico
    Lider --> [*]: aplica el cierre (último heartbeat y termina)
```

Imagen exportada: [`estados-replica.png`](estados-replica.png)

---

## 10. Diagrama de Secuencia: Caída del Nodo Líder y Vuelta del Nodo

El escenario central de la Fase 3, probado en Docker con `docker stop nodo1` y `docker start nodo1`: el vuelo sigue vendiendo con 2 de 3 réplicas y, cuando el nodo vuelve vacío, la líder recrea su réplica, que se pone al día.

```mermaid
sequenceDiagram
    autonumber
    participant R1 as Nodo 1: Réplica (líder)
    participant R2 as Nodo 2: Réplica
    participant R3 as Nodo 3: Réplica
    actor Cliente as Comprador

    Note over R1: docker stop nodo1
    Note over R2, R3: Sin heartbeats: vence el timer de elección
    R2->>R3: RequestVote (término 2)
    R3-->>R2: voto otorgado
    Note over R2: Líder del término 2: anota :no_op y reprograma el vencimiento
    Cliente->>R2: compra (por redirección)
    R2->>R3: AppendEntries
    R3-->>R2: ok
    R2-->>Cliente: 200 OK (2 de 3 alcanzan)

    Note over R1: docker start nodo1 (vuelve sin réplicas)
    R2->>R2: la réplica de nodo1 falta hace más de 1 s
    R2->>R1: :erpc.cast iniciar_replica (sin :arranque_inicial)
    Note over R1: Nueva réplica en recovering: no vota
    R1->>R2: startup_handshake
    R2->>R1: AppendEntries con todo el log
    Note over R1: Aplica el log sobre un Core nuevo y sale de recovering
```

Imagen exportada: [`secuencia-caida-lider.png`](secuencia-caida-lider.png)

---

## 11. Arquitectura de Despliegue Elástico en Kubernetes (Fase 4: HPA + Ingress + Headless DNS)

Muestra la topología de la Fase 4 sobre **`kind`**. El árbol de supervisión OTP interno de cada Pod es idéntico al del Diagrama 1, agregando en la capa perimetral de Kubernetes:
1. **NGINX Ingress Controller (`localhost:8080`):** punto de entrada único con **Rate Limiting** (`150 req/s`, ráfaga `5x`, rechazo con `429 Too Many Requests`) y soporte de streaming SSE sin buffering (`X-Accel-Buffering: no`).
2. **Separación de Services:**
   - `levantar-vuelo` (**ClusterIP**): enruta tráfico HTTP únicamente hacia los Pods que superaron `GET /health/ready` (es decir, que ya se conectaron a la malla Erlang).
   - `levantar-vuelo-headless` (**Headless DNS**, `clusterIP: None`, `publishNotReadyAddresses: true`): publica los registros A de todos los Pods desde su creación para que `libcluster` (`Cluster.Strategy.Kubernetes.DNS`) los descubra y conecte antes de abrir el tráfico HTTP.
3. **Observabilidad y Autoescalado 100% en memoria:** `metrics-server` consulta el uso de CPU/RAM al Kubelet cada 15s y alimenta tanto a **`k9s`** como al **`HorizontalPodAutoscaler`** (`minReplicas: 3`, `maxReplicas: 5`, target `40%` CPU).

```mermaid
graph TD
    Client["Cliente HTTP / k6 / Scripts<br>(http://localhost:8080)"]
    
    subgraph K8s_Cluster ["Clúster Kubernetes (kind — namespace: levantar-vuelo)"]
        Ingress["NGINX Ingress Controller<br>• Rate Limit: 150 rps (429)<br>• SSE proxy-buffering: off"]
        SvcHTTP["Service ClusterIP (levantar-vuelo:4000)<br><i>Solo Pods con Readiness = OK</i>"]
        SvcDNS["Headless Service (levantar-vuelo-headless)<br><i>clusterIP: None (publishNotReadyAddresses: true)</i>"]
        
        subgraph Mesh_BEAM ["Malla Distribuida Erlang / BEAM (:pg + Multi-Raft + CvRDT)"]
            Pod1["Pod 1 (Base)<br>levantar_vuelo@10.244.0.x"]
            Pod2["Pod 2 (Base)<br>levantar_vuelo@10.244.0.y"]
            Pod3["Pod 3 (Base)<br>levantar_vuelo@10.244.0.z"]
            Pod4["Pod 4 (Elástico HPA)<br>levantar_vuelo@10.244.0.w"]
            Pod5["Pod 5 (Elástico HPA)<br>levantar_vuelo@10.244.0.v"]
        end
        
        Metrics["Metrics Server<br><i>(--metric-resolution=15s)</i>"]
        HPA["HorizontalPodAutoscaler<br><i>min: 3 | max: 5 | CPU > 40%</i>"]
    end

    Client -->|"HTTP / SSE"| Ingress
    Ingress -->|"Balanceo L7"| SvcHTTP
    SvcHTTP -->|"Tráfico a Pods Ready"| Mesh_BEAM
    
    SvcDNS -.->|"Descubrimiento DNS (libcluster cada 1s)"| Mesh_BEAM
    
    Metrics -.->|"Recolecta cgroups CPU/RAM"| Mesh_BEAM
    HPA -->|"Lee % CPU"| Metrics
    HPA ==>|"Scale-Up (3 -> 5)<br>Scale-Down (5 -> 3)"| Mesh_BEAM
```

Imagen exportada: [`arquitectura-k8s.png`](arquitectura-k8s.png)

---

## 12. Diagrama de Secuencia: Scale-Up y Scale-Down del HPA sin Pérdida de Quórum Raft

Explica cómo interactúa el autoescalador de Kubernetes con el protocolo Multi-Raft en dos momentos críticos:
1. **En el Scale-Up ($3 \to 5$ Pods):** el `Pod 5` recién creado **no recibe peticiones de `k6`** hasta que `libcluster` lo une a la malla DNS y `GET /health/ready` devuelve `200 OK` (evitando errores `503` por *cold-start*).
2. **En el Scale-Down ($5 \to 3$ Pods):** si un vuelo `VUE-1` fue publicado cuando había 5 Pods y sus 3 réplicas quedaron en `Pod 1` (`{P1, 1}`), `Pod 2` (`{P2, 2}`) y `Pod 5` (`{P5, 3}`), cuando el HPA apaga el `Pod 5` por baja de CPU:
   - El vuelo conserva mayoría ($2/3$) en `Pod 1` y `Pod 2` y sigue vendiendo sin interrupción.
   - La líder en `Pod 1` detecta que `{P5, 3}` desapareció de `:pg` y que el nodo `P5` ya no existe en `Node.list()`.
   - Como en nuestra implementación `peer = {nodo_original, numero}` es un **identificador lógico opaco** y el ruteo real de mensajes Raft va por `:pg` (`{:vuelo, id, peer}`), la función [`nodo_destino_recreacion/2`](../lib/levantar_vuelo/vuelo.ex) elige un Pod vivo que no tenga réplica de ese vuelo (ej. `Pod 3`) y levanta allí la réplica `{P5, 3}` en modo `recovering: true`.
   - La réplica se pone al día por `AppendEntries`, sale de `recovering` y el vuelo **recupera sus 3/3 réplicas en 3 Pods físicos distintos** sin necesidad de reconfigurar la membresía Raft (*Joint Consensus*).

```mermaid
sequenceDiagram
    autonumber
    participant HPA as Kubernetes HPA / Kubelet
    participant P5 as Pod 5 (Elástico)
    participant P1 as Pod 1 (Líder VUE-1: {P1,1})
    participant P2 as Pod 2 (Seguidora VUE-1: {P2,2})
    participant P3 as Pod 3 (Sin réplica de VUE-1)

    Note over HPA, P3: FASE A — Scale-Up bajo pico de CPU (3 -> 5 Pods)
    HPA->>P5: Crea Pod 5 (Container Running)
    HPA->>P5: GET /health/ready
    P5-->>HPA: 503 Not Ready (Node.list() == [])
    Note over P5: Ingress NO le envía tráfico todavía
    P5->>P1: libcluster DNS connect + Handshake Anti-Entropy ETS
    HPA->>P5: GET /health/ready
    P5-->>HPA: 200 OK (nodos_conectados >= 2)
    Note over HPA, P5: Pod 5 entra al Service y aloja<br>réplicas nuevas (ej. {P5, 3} de VUE-1)

    Note over HPA, P3: FASE B — Scale-Down cuando baja la carga (5 -> 3 Pods)
    HPA->>P5: SIGTERM (Terminating Pod 5)
    Note over P5: Muere la réplica {P5, 3} y el nodo P5 sale de Node.list()
    Note over P1, P2: VUE-1 sigue activo y vendiendo con mayoría 2/3 ({P1,1} y {P2,2})

    P1->>P1: Heartbeat: {P5, 3} falta hace >1s y P5 no está en Node.list()
    P1->>P1: nodo_destino_recreacion/2 elige un Pod libre conectado -> Pod 3
    P1->>P3: :erpc.cast iniciar_replica(id: VUE-1, replica: {P5, 3})
    Note over P3: Nace {P5, 3} en Pod 3 con recovering: true (no vota aún)
    P3->>P1: startup_handshake ({:vuelo, VUE-1, {P1, 1}})
    P1->>P3: AppendEntries (envía todo el log histórico de VUE-1)
    Note over P3: Aplica el log en Vuelo.Core y sale de recovering (recovering = false)
    Note over P1, P3: VUE-1 vuelve a tener 3/3 réplicas activas en 3 Pods distintos (P1, P2, P3)
```

Imagen exportada: [`secuencia-hpa-raft.png`](secuencia-hpa-raft.png)

