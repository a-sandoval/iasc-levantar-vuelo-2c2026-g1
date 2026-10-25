# Diagramas de Arquitectura y Secuencia — Levantar Vuelo

Este documento contiene la especificación formal en formato **Mermaid** de los diagramas de arquitectura y flujos distribuidos del sistema. Se previsualizan de manera nativa e interactiva directamente en GitHub, GitLab o VS Code, y pueden exportarse a PNG o SVG utilizando [Mermaid Live Editor](https://mermaid.live).

---

## 1. Árbol de Supervisión OTP (Fase 2: Data Store AP en Clúster)

Muestra la contención de fallas (*Blast Radius*) separando el dominio de negocio (`CoreSupervisor`), la capa perimetral web (`WebSupervisor`) y la malla de interconexión (`Cluster.Supervisor`).
Incluye el orden estricto de arranque (Web antes de Cluster) para evitar condiciones de carrera durante el descubrimiento, el `Reconciler` de Anti-Entropy y el aislamiento total en memoria RAM (ETS).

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
    LocalStore["LevantarVuelo.Store.LocalStore<br><i>(GenServer Owner 5 tablas ETS)</i>"]
    Reconciler["LevantarVuelo.Store.Reconciler<br><i>(GenServer Anti-Entropy y Deltas)</i>"]
    GC["LevantarVuelo.Store.GarbageCollector<br><i>(Worker periódico TTL - 60s)</i>"]
    VuelosReg["LevantarVuelo.VuelosRegistry<br><i>(Registry :unique - 1 actor por vuelo)</i>"]
    VuelosSup["LevantarVuelo.VuelosSupervisor<br><i>(DynamicSupervisor - max_restarts: 100)</i>"]
    
    CoreSup --> LocalStore
    CoreSup --> Reconciler
    CoreSup --> GC
    CoreSup --> VuelosReg
    CoreSup --> VuelosSup
    
    VueloActor["LevantarVuelo.Vuelo<br><i>(GenServer Actor: restart: :transient)</i>"]
    VuelosSup -.->|Supervisa dinámicamente| VueloActor
    
    %% Tablas ETS custodiadas
    subgraph ETS_Tables ["Memoria RAM (Tablas :ets públicas)"]
        TabHist[":vuelos_historicos<br><i>(set - LWW por versión)</i>"]
        TabAlert[":suscripciones_alertas<br><i>(bag - G-Set)</i>"]
        TabRecib[":notificaciones_recibidas<br><i>(set - 2P-Set Add)</i>"]
        TabLeid[":notificaciones_leidas<br><i>(set - 2P-Set Tombstones)</i>"]
        TabResp[":vuelos_respaldo<br><i>(set - LWW Respaldo)</i>"]
    end
    LocalStore --- TabHist
    LocalStore --- TabAlert
    LocalStore --- TabRecib
    LocalStore --- TabLeid
    LocalStore --- TabResp
    
    %% Web Children
    SseReg["LevantarVuelo.SseRegistry<br><i>(Registry :duplicate - PIDs SSE)</i>"]
    SseDisp["LevantarVuelo.Web.SseDispatcher<br><i>(Consumer distribuido :pg)</i>"]
    Bandit["Bandit HTTP Server<br><i>(Plug Router en puertos 4001..4003)</i>"]
    
    WebSup --> SseReg
    WebSup --> SseDisp
    WebSup --> Bandit
    
    Reconciler -.->|difundir delta / join| PG_Rec[":pg (:store_reconcilers)"]
```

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

---

## 3. Diagrama de Secuencia: Publicación de Oferta y Fan-Out SSE Inter-Nodo

Muestra el flujo cuando una aerolínea publica un vuelo en el `Nodo 1`, cómo se genera el actor, se notifica al bus `:pg`, se replica el delta de notificación al `Nodo 2` y se despacha en vivo al cliente SSE conectado al `Nodo 2`.

```mermaid
sequenceDiagram
    autonumber
    actor Aerolinea as Aerolínea / Cliente
    participant Router1 as Nodo 1: Web.Router
    participant VueloMod as Nodo 1: Vuelo (Módulo)
    participant VueloActor as Nodo 1: Vuelo (Actor GenServer)
    participant PG_Events as :pg (:cluster_eventos)
    participant Disp2 as Nodo 2: Web.SseDispatcher
    participant Notif2 as Nodo 2: Store.Notificaciones
    participant SseReg2 as Nodo 2: SseRegistry
    actor ClienteSSE as Usuario en Nodo 2 (SSE)

    Aerolinea->>Router1: POST /vuelos (id, ruta, fechas, cupos, tiempo_oferta)
    Router1->>VueloMod: publicar(params)
    VueloMod->>VueloActor: start_link() e init()
    VueloActor->>VueloActor: Process.send_after(:timeout_expiracion)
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

---

## 4. Diagrama de Secuencia: Compra Atómica y Two-Step Fallback (Hot Path)

Ilustra la serialización de compras en el mailbox del actor (incluso desde nodos remotos vía `:pg`), el descuento atómico de stock, el guardado en ETS y el cierre ordenado (*Graceful Exit*) con fallback hacia históricos.

```mermaid
sequenceDiagram
    autonumber
    actor Cliente as Comprador en Nodo 3
    participant Router3 as Nodo 3: Web.Router
    participant VueloMod3 as Nodo 3: Vuelo (Módulo)
    participant PG as :pg ({:vuelo, id})
    participant Actor1 as Nodo 1: Vuelo (Actor GenServer)
    participant Core as Vuelo.Core (Puro)
    participant Hist1 as Nodo 1: VuelosHistoricos
    participant PG_Rec as :pg (:store_reconcilers)
    participant Hist3 as Nodo 3: VuelosHistoricos

    Cliente->>Router3: POST /reservas (vuelo_id, asientos)
    Router3->>VueloMod3: comprar(vuelo_id, asientos)
    VueloMod3->>PG: get_members({:vuelo, vuelo_id})

    alt Hot Path: Actor vivo en Nodo 1
        PG-->>VueloMod3: [pid_nodo1]
        VueloMod3->>Actor1: GenServer.call(pid_nodo1, {:reservar, asientos})
        Actor1->>Core: comprar_asientos(core, asientos)

        alt Hay cupo disponible
            Core-->>Actor1: {:ok, compra, nuevo_core (version++)}
            opt Último asiento vendido (Agotado)
                Actor1->>Hist1: guardar(nuevo_core)
                Hist1->>PG_Rec: difundir({:historico, {id, nuevo_core}})
                Actor1->>Actor1: {:stop, :normal} (Graceful Exit)
            end
            Actor1-->>VueloMod3: {:ok, compra}
            VueloMod3-->>Router3: {:ok, compra}
            Router3-->>Cliente: 200 OK (Confirmada)
            PG_Rec->>Hist3: {:replicar_delta, {:historico, {id, nuevo_core}}}
            Hist3->>Hist3: merge_registros() (LWW por versión)
        else Sin cupo del tipo
            Core-->>Actor1: {:error, :sin_cupo_del_tipo}
            Actor1-->>VueloMod3: {:error, :sin_cupo_del_tipo}
            VueloMod3-->>Router3: 409 Conflict
        end

    else Two-Step Fallback: Vuelo ya finalizado en históricos
        PG-->>VueloMod3: [] (Proceso ya no existe)
        VueloMod3->>Hist3: obtener(vuelo_id)
        Hist3-->>VueloMod3: {:ok, historico}
        VueloMod3-->>Router3: {:error, :vuelo_finalizado}
        Router3-->>Cliente: 410 Gone (Agotado o Expirado)
    end
```

---

## 5. Diagrama de Secuencia: Anti-Entropy Gossip (Handshake en Startup y Push-Pull)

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

---

## 6. Diagrama de Secuencia: Migración de Sesión SSE entre Nodos (2P-Set Tombstone)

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

---

## 7. Diagrama de Evolución Arquitectónica hacia Fase 3 (Raft en Memoria / Consenso CP)

Diagrama de proyección conceptual para mostrar en la defensa cómo la arquitectura actual desacopla el núcleo puro (`Core`), manteniendo el almacenamiento AP en ETS y sumando consenso Raft 100% en memoria RAM (Zero Disk) para la serialización de compras en vuelos activos.

```mermaid
graph TD
    Client["Cliente HTTP"] --> Router["Web.Router"]
    Router --> Service["LevantarVuelo.Vuelo (Fachada)"]
    
    subgraph HotPath_Raft ["Hot Path Transaccional (Consenso CP: Raft en Memoria RAM)"]
        Service -->|Comando de Reserva| RaftLeader["Raft Leader<br>(Quórum N/2 + 1)"]
        RaftLeader <-->|Log Replicado en RAM| RaftFollowers["Raft Followers<br>(Nodos pares)"]
        RaftLeader --> RSM["Vuelo.Core<br><i>(Replicated State Machine Pura)</i>"]
    end
    
    subgraph ColdPath_CvRDT ["Cold Path Catálogo e Históricos (Consistencia Eventual AP - Fase 2)"]
        Service -.-> Store["LocalStore (ETS en RAM)"]
        Store --- CvRDT["Suscripciones (G-Set)<br>Notificaciones (2P-Set con TTL)<br>VuelosHistoricos (LWW)"]
        CvRDT ---|Anti-Entropy Reconciler| RemoteNodes["Otros Nodos del Clúster<br>(Docker / K8s)"]
    end
    
    subgraph Reactive_Bus ["Bus de Streaming y Eventos"]
        RSM -.->|Broadcast| PG[":pg (:cluster_eventos)"]
        PG --> SseDisp["SseDispatcher"]
        SseDisp --> SSE["SseController (HTTP Chunked)"]
    end
```
