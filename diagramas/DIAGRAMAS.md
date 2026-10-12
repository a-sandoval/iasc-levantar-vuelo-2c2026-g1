# Diagramas de Arquitectura y Secuencia — Levantar Vuelo

Este documento contiene la especificación formal en formato **Mermaid** de los 5 diagramas del sistema. Podés previsualizarlos en GitHub / VSCode o exportarlos a PNG/SVG usando herramientas como [Mermaid Live Editor](https://mermaid.live).

---

## 1. Árbol de Supervisión OTP (Fase 1: Implementación Vigente)

Muestra la contención de fallas (*Blast Radius*) separando el dominio de negocio (`CoreSupervisor`) de la capa perimetral web (`WebSupervisor`), con el control de PIDs y los workers periódicos de limpieza.

```mermaid
graph TD
    App["LevantarVuelo.Application<br><i>(:one_for_one)</i>"]
    
    ClusterSup["Cluster.Supervisor<br><i>(libcluster mesh)</i>"]
    CoreSup["LevantarVuelo.CoreSupervisor<br><i>(:one_for_one)</i>"]
    WebSup["LevantarVuelo.WebSupervisor<br><i>(:one_for_one)</i>"]
    
    App --> ClusterSup
    App --> CoreSup
    App --> WebSup
    
    %% Core Children
    LocalStore["LevantarVuelo.Store.LocalStore<br><i>(GenServer Owner 5 tablas ETS)</i>"]
    GC["LevantarVuelo.Store.GarbageCollector<br><i>(Worker periódico TTL - 60s)</i>"]
    VuelosReg["LevantarVuelo.VuelosRegistry<br><i>(Registry :unique - 1 actor por vuelo)</i>"]
    VuelosSup["LevantarVuelo.VuelosSupervisor<br><i>(DynamicSupervisor - max_restarts: 100)</i>"]
    
    CoreSup --> LocalStore
    CoreSup --> GC
    CoreSup --> VuelosReg
    CoreSup --> VuelosSup
    
    VueloActor["LevantarVuelo.Vuelo<br><i>(GenServer Actor: restart: :transient)</i>"]
    VuelosSup -.->|Supervisa dinámicamente| VueloActor
    
    %% Tablas ETS custodiadas (Conexión directa a nodos)
    subgraph ETS_Tables ["Memoria RAM (Tablas :ets públicas)"]
        TabHist[":vuelos_historicos<br>(set)"]
        TabAlert[":suscripciones_alertas<br>(bag - G-Set)"]
        TabRecib[":notificaciones_recibidas<br>(set - 2P-Set Add)"]
        TabLeid[":notificaciones_leidas<br>(set - 2P-Set Remove)"]
        TabResp[":vuelos_respaldo<br>(set - Respaldo local)"]
    end
    LocalStore --- TabHist
    LocalStore --- TabAlert
    LocalStore --- TabRecib
    LocalStore --- TabLeid
    LocalStore --- TabResp
    
    %% Web Children
    SseReg["LevantarVuelo.SseRegistry<br><i>(Registry :duplicate - PIDs SSE)</i>"]
    SseDisp["LevantarVuelo.Web.SseDispatcher<br><i>(Consumer distribuido :pg)</i>"]
    Bandit["Bandit HTTP Server<br><i>(Plug Router :4000)</i>"]
    
    WebSup --> SseReg
    WebSup --> SseDisp
    WebSup --> Bandit
```

---

## 2. Diagrama de Secuencia: Publicación de Oferta y Fan-Out SSE

Describe el flujo cuando una aerolínea publica un vuelo, cómo se crea el actor, se notifica al bus `:pg` y se despacha a los clientes conectados filtrando por ruta y fechas.

```mermaid
sequenceDiagram
    autonumber
    actor Aerolinea as Aerolínea / Cliente
    participant Router as Web.Router
    participant VueloMod as LevantarVuelo.Vuelo
    participant VuelosSup as VuelosSupervisor
    participant VueloActor as Vuelo (GenServer)
    participant PG as ":pg (:cluster_eventos)"
    participant Disp as Web.SseDispatcher
    participant Susc as "Store.Suscripciones (ETS)"
    participant Notif as "Store.Notificaciones (ETS)"
    participant SseReg as SseRegistry
    actor ClienteSSE as Usuario (SSE Stream)

    Aerolinea->>Router: POST /vuelos (id, ruta, fechas, cupos, tiempo_oferta)
    Router->>VueloMod: publicar(params)
    VueloMod->>VuelosSup: iniciar_vuelo(attrs)
    VuelosSup->>VueloActor: start_link() e init()
    VueloActor->>VueloActor: Process.send_after(:timeout_expiracion)
    VueloActor->>PG: join(:vuelos_activos) y join({:vuelo, id})
    VueloMod->>PG: send({:evento_cluster, {:vuelo_publicado, core}})
    VueloMod-->>Router: {:ok, estado_vuelo}
    Router-->>Aerolinea: 201 Created

    Note over PG, ClienteSSE: Difusión reactiva desacoplada
    PG->>Disp: {:evento_cluster, {:vuelo_publicado, core}}
    Disp->>Susc: buscar_suscriptores(origen, destino, fecha_hora)
    Susc-->>Disp: [usuario_id_1, usuario_id_2]
    loop Por cada suscriptor coincidente
        Disp->>Notif: registrar_recibida(notificacion)
        Disp->>SseReg: dispatch(usuario_id, {:sse_event, notif})
        SseReg->>ClienteSSE: chunk HTTP (data: notif)
    end
```

---

## 3. Diagrama de Secuencia: Compra Atómica y Two-Step Fallback (Hot Path)

Ilustra la serialización de compras en el mailbox del actor, el descuento atómico de stock, el guardado en ETS y el cierre ordenado (*Graceful Exit*) con fallback hacia históricos.

```mermaid
sequenceDiagram
    autonumber
    actor Cliente as Comprador HTTP
    participant Router as Web.Router
    participant VueloMod as LevantarVuelo.Vuelo
    participant PG as ":pg ({:vuelo, id})"
    participant VueloActor as Vuelo (GenServer)
    participant Core as Vuelo.Core (Puro)
    participant Hist as "Store.VuelosHistoricos (ETS)"

    Cliente->>Router: POST /reservas (vuelo_id, asientos)
    Router->>VueloMod: comprar(vuelo_id, asientos)
    VueloMod->>PG: get_members({:vuelo, vuelo_id})

    alt Hot Path: Proceso en memoria viva
        PG-->>VueloMod: [pid]
        VueloMod->>VueloActor: GenServer.call({:reservar, asientos})
        VueloActor->>Core: comprar_asientos(core, asientos)

        alt Hay cupo disponible
            Core-->>VueloActor: {:ok, compra, nuevo_core}
            opt Último asiento vendido (Agotado)
                VueloActor->>Hist: guardar(nuevo_core)
                VueloActor->>VueloActor: {:stop, :normal} (Graceful Exit)
            end
            VueloActor-->>VueloMod: {:ok, compra}
            VueloMod-->>Router: {:ok, compra}
            Router-->>Cliente: 200 OK (Confirmada)
        else Sin cupo del tipo
            Core-->>VueloActor: {:error, :sin_cupo_del_tipo}
            VueloActor-->>VueloMod: {:error, :sin_cupo_del_tipo}
            VueloMod-->>Router: {:error, :sin_cupo_del_tipo}
            Router-->>Cliente: 409 Conflict
        end

    else Two-Step Fallback: Vuelo finalizado
        PG-->>VueloMod: [] (Proceso ya no existe)
        VueloMod->>Hist: obtener(vuelo_id)
        Hist-->>VueloMod: {:ok, historico}
        VueloMod-->>Router: {:error, :vuelo_finalizado}
        Router-->>Cliente: 410 Gone (Agotado o Expirado)
    end
```

---

## 4. Diagrama de Secuencia: Conexión Reactiva SSE (Push-then-Pull con Deduplicación)

Detalla cómo se conecta un usuario a `GET /notificaciones/stream`, evitando condiciones de carrera suscribiéndose primero al `Registry` (Push) y drenando luego las notificaciones pendientes de ETS (Pull).

```mermaid
sequenceDiagram
    autonumber
    actor Cliente as Navegador / Cliente HTTP
    participant Router as Web.Router
    participant SseCtrl as Web.SseController
    participant SseReg as SseRegistry (Local)
    participant Notif as "Store.Notificaciones (ETS 2P-Set)"
    participant Dispatcher as Web.SseDispatcher

    Cliente->>Router: GET /notificaciones/stream?usuario_id=pedro
    Router->>SseCtrl: stream(conn, "pedro")
    SseCtrl->>Cliente: HTTP 200 Chunked (text/event-stream)

    Note over SseCtrl, SseReg: 1. Fase PUSH: Suscripción previa en RAM
    SseCtrl->>SseReg: register(SseRegistry, "pedro", [])

    Note over SseCtrl, Notif: 2. Fase PULL: Drenaje de pendientes (Catch-up)
    SseCtrl->>Notif: obtener_pendientes("pedro")
    Notif-->>SseCtrl: [notif_1, notif_2]
    loop Por cada notificación pendiente
        SseCtrl->>Cliente: chunk HTTP (data: notif)
        SseCtrl->>Notif: marcar_leida(notif.id, "pedro")
    end

    Note over SseCtrl, Dispatcher: 3. Bucle en vivo: Eventos en tiempo real
    Dispatcher->>SseReg: dispatch("pedro", {:sse_event, notif_3})
    SseReg->>SseCtrl: {:sse_event, notif_3}
    alt notif_3 ya enviada en catch-up (MapSet)
        SseCtrl->>SseCtrl: Descartar evento duplicado
    else notif_3 es nueva
        SseCtrl->>Cliente: chunk HTTP (data: notif_3)
        SseCtrl->>Notif: marcar_leida(notif_3.id, "pedro")
    end
```

---

## 5. Diagrama de Evolución Arquitectónica hacia Fase 3 (Raft / Consenso CP)

Diagrama de proyección conceptual para mostrar en la defensa cómo la arquitectura actual se acopla a Raft sin modificar el núcleo funcional `Core`.

```mermaid
graph TD
    Client["Cliente HTTP"] --> Router["Web.Router"]
    Router --> Service["LevantarVuelo.Vuelo (Fachada)"]
    
    subgraph HotPath_Raft ["Hot Path Transaccional (Consenso CP: :ra Multi-Raft)"]
        Service -->|ra:process_command| RaftCluster["Raft Server Group<br>(Quórum N/2 + 1)"]
        RaftCluster --> WAL["WAL Log en Disco / Quórum RAM"]
        RaftCluster --> RSM["Vuelo.Core<br><i>(Replicated State Machine Pura)</i>"]
    end
    
    subgraph ColdPath_CvRDT ["Cold Path Catálogo e Históricos (Consistencia Eventual AP)"]
        Service -.-> Store["LocalStore (ETS)"]
        Store --- CvRDT["Suscripciones (G-Set)<br>Notificaciones (2P-Set con TTL)<br>VuelosHistóricos"]
        CvRDT ---|Anti-Entropy Reconciler| RemoteNodes["Otros Nodos Clúster<br>(Docker / K8s)"]
    end
    
    subgraph Reactive_Bus ["Bus de Streaming y Eventos"]
        RSM -.->|Broadcast| PG[":pg (:cluster_eventos)"]
        PG --> SseDisp["SseDispatcher"]
        SseDisp --> SSE["SseController (HTTP Chunked)"]
    end
```
