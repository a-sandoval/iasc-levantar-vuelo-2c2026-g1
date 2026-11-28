defmodule LevantarVuelo.Raft do
  @moduledoc """
  Protocolo de consenso Raft, en funciones puras.

  No arranca procesos, no manda mensajes y no mira el reloj. Cada función recibe el estado
  `%Raft{}` y un evento (un mensaje de otra réplica, un timer que venció, una propuesta) y
  devuelve `{nuevo_raft, efectos}`. Quien ejecuta los efectos es el proceso `LevantarVuelo.Vuelo`.

  No sabe nada de vuelos ni de asientos: ordena y confirma comandos opacos. Qué significa
  cada comando lo decide quien aplica las entradas confirmadas.

  ## Efectos

    * `{:cast, peer, rpc}`: mandarle `rpc` a la réplica `peer`.
    * `:reset_election_timer`: reiniciar el timer de elección con un valor al azar.
    * `:short_election_timer`: programar el timer de elección con un valor muy corto, para
      que la réplica se postule enseguida (solo al publicar el vuelo).
    * `:start_heartbeat_timer` / `:stop_heartbeat_timer`: programar o cancelar el heartbeat.
    * `{:committed, entries}`: entradas recién confirmadas, en orden, para aplicar.
    * `:became_leader`: la réplica acaba de asumir como líder.
    * `:lost_leadership`: la réplica dejó de ser líder; hay que liberar a quienes esperaban.

  ## Mensajes entre réplicas (`rpc`)

    * `%{type: :request_vote, term, candidate_id, last_log_index, last_log_term}`
    * `%{type: :request_vote_reply, term, from, vote_granted}`
    * `%{type: :append_entries, term, leader_id, prev_log_index, prev_log_term, entries, leader_commit}`
    * `%{type: :append_entries_reply, term, from, success, match_index, last_log_index}`
    * `%{type: :startup_handshake, from}`

  ## Réplicas en `recovering`

  Una réplica nace en `recovering: true`: no vota ni se postula, porque puede haber perdido la
  memoria en una caída. Sale de ese estado solo de dos formas:

    * `handle_arranque_inicial/2`, que se invoca únicamente al publicar el vuelo, cuando la
      réplica es nueva de verdad.
    * Un `AppendEntries` de una líder (término 1 o más) que la deja al día hasta lo confirmado.

  ## Control de flujo de `AppendEntries`

  El paper (figura 2) define qué lleva un `AppendEntries` (las entradas desde `nextIndex`) y que
  la líder lo reintenta hasta que la seguidora responde. No obliga a mandar uno por cada
  propuesta ni a mandar todo lo pendiente en cada mensaje. Esta implementación:

    * Tiene como máximo un `AppendEntries` sin respuesta por seguidora (`inflight`). Una propuesta
      que llega mientras una seguidora no respondió no le manda nada: la entrada sale en el
      próximo mensaje, junto con las que se acumulen (batching, §10.2 de la tesis de Ongaro).
    * Manda como máximo `max_entries` entradas por mensaje (por defecto 64). Al recibir la
      respuesta, si la seguidora sigue atrasada, le manda el tramo siguiente.
    * El heartbeat manda siempre, aunque haya un mensaje sin respuesta: es el reintento si un
      mensaje se perdió.

  Es lo mismo que hacen implementaciones de producción: `MaxInflightMsgs` y `MaxSizePerMsg` en
  etcd/raft, `MaxAppendEntries` (64) en hashicorp/raft. La seguridad de Raft no cambia: depende
  solo de la verificación de `prev_log_index`/`prev_log_term` en la seguidora y de la regla de
  confirmación por mayoría, que siguen iguales.
  """

  defmodule LogEntry do
    @moduledoc "Entrada del log: posición (`index`), término en que se anotó y comando."
    @enforce_keys [:index, :term, :command]
    defstruct [:index, :term, :command]

    @type t :: %__MODULE__{index: pos_integer(), term: non_neg_integer(), command: term()}
  end

  alias __MODULE__.LogEntry

  defstruct me: nil,
            peers: [],
            role: :follower,
            leader_id: nil,
            current_term: 0,
            voted_for: nil,
            votes_received: MapSet.new(),
            recovering: true,
            active_peers: MapSet.new(),
            log: [],
            commit_index: 0,
            last_applied: 0,
            next_index: %{},
            match_index: %{},
            # Seguidoras con un AppendEntries sin respuesta (solo en la líder)
            inflight: MapSet.new(),
            # Máximo de entradas por AppendEntries
            max_entries: 64

  @type peer :: term()
  @type efecto ::
          {:cast, peer(), map()}
          | :reset_election_timer
          | :short_election_timer
          | :start_heartbeat_timer
          | :stop_heartbeat_timer
          | {:committed, [LogEntry.t()]}
          | :became_leader
          | :lost_leadership
  @type t :: %__MODULE__{}

  # ============================================================================
  # Creación y arranque
  # ============================================================================

  @doc """
  Crea el estado de la réplica `me` dentro del grupo `peers`.

  Nace como seguidora, en el término 0 y en `recovering`. Opciones:

    * `max_entries`: máximo de entradas por `AppendEntries` (por defecto 64).
    * `recovering: false`: solo para tests.
  """
  @spec new(peer(), [peer()], keyword()) :: {t(), [efecto()]}
  def new(me, peers, opts \\ []) do
    raft = %__MODULE__{
      me: me,
      peers: Enum.uniq([me | peers]),
      recovering: Keyword.get(opts, :recovering, true),
      max_entries: Keyword.get(opts, :max_entries, 64)
    }

    {raft, [:reset_election_timer]}
  end

  @doc """
  Marca la réplica como nueva: sale de `recovering` y puede votar.

  Solo la invoca `publicar/1`, una vez, sobre réplicas recién creadas. Con `postularse?` en
  `true`, además pide un timer de elección corto para ganar la primera elección.
  """
  @spec handle_arranque_inicial(t(), boolean()) :: {t(), [efecto()]}
  def handle_arranque_inicial(%__MODULE__{} = raft, postularse?) do
    efectos = if postularse?, do: [:short_election_timer], else: []
    {%{raft | recovering: false}, efectos}
  end

  # ============================================================================
  # Transiciones de rol
  # ============================================================================

  @doc """
  Pasa la réplica a seguidora en el término `term`, reconociendo a `leader_id` (o a nadie).

  Si el término es mayor que el actual, se olvida el voto anterior. Si era líder, emite
  `:lost_leadership` y detiene el heartbeat.
  """
  @spec become_follower(t(), non_neg_integer(), peer() | nil) :: {t(), [efecto()]}
  def become_follower(%__MODULE__{} = raft, term, leader_id \\ nil) do
    era_lider? = raft.role == :leader

    raft =
      if term > raft.current_term,
        do: %{raft | current_term: term, voted_for: nil},
        else: raft

    raft = %{
      raft
      | role: :follower,
        leader_id: leader_id,
        votes_received: MapSet.new(),
        active_peers: MapSet.new(),
        inflight: MapSet.new()
    }

    efectos =
      if era_lider?,
        do: [:lost_leadership, :stop_heartbeat_timer, :reset_election_timer],
        else: [:reset_election_timer]

    {raft, efectos}
  end

  @doc """
  Inicia una elección: sube de término, se vota a sí misma y pide votos.

  En `recovering` no se postula. En un grupo de una sola réplica gana de inmediato.
  """
  @spec become_candidate(t()) :: {t(), [efecto()]}
  def become_candidate(%__MODULE__{recovering: true} = raft), do: {raft, [:reset_election_timer]}

  def become_candidate(%__MODULE__{} = raft) do
    term = raft.current_term + 1

    raft = %{
      raft
      | role: :candidate,
        current_term: term,
        voted_for: raft.me,
        leader_id: nil,
        votes_received: MapSet.new([raft.me])
    }

    if MapSet.size(raft.votes_received) >= quorum_size(raft) do
      become_leader(raft)
    else
      rpc = %{
        type: :request_vote,
        term: term,
        candidate_id: raft.me,
        last_log_index: last_log_index(raft),
        last_log_term: last_log_term(raft)
      }

      {raft, [:reset_election_timer | Enum.map(others(raft), &{:cast, &1, rpc})]}
    end
  end

  @doc """
  Asume como líder: anota una entrada `:no_op` en su término y la manda a todas.

  Confirmar ese `:no_op` confirma también todo lo que la líder anterior dejó pendiente.
  El timer de elección sigue corriendo: la líder lo usa para verificar que todavía la
  escucha una mayoría (check quorum).
  """
  @spec become_leader(t()) :: {t(), [efecto()]}
  def become_leader(%__MODULE__{} = raft) do
    siguiente = last_log_index(raft) + 1
    otros = others(raft)

    raft = %{
      raft
      | role: :leader,
        leader_id: raft.me,
        votes_received: MapSet.new(),
        active_peers: MapSet.new(),
        inflight: MapSet.new(),
        next_index: Map.new(otros, &{&1, siguiente}),
        match_index: Map.new(otros, &{&1, 0})
    }

    raft = append(raft, :no_op)
    {raft, confirmadas} = advance_commit_index(raft)
    {raft, envios} = send_append_entries(raft, otros)

    {raft,
     [:became_leader, :start_heartbeat_timer, :reset_election_timer] ++ confirmadas ++ envios}
  end

  # ============================================================================
  # Timers
  # ============================================================================

  @doc """
  Venció el timer de elección.

    * Líder: si en esta ventana no le respondió una mayoría, deja de ser líder (check quorum).
    * En `recovering`: no hace nada, espera a que una líder la ponga al día.
    * Seguidora o candidata: se postula.
  """
  @spec handle_election_timeout(t()) :: {t(), [efecto()]}
  def handle_election_timeout(%__MODULE__{role: :leader} = raft) do
    if length(raft.peers) > 1 and MapSet.size(raft.active_peers) + 1 < quorum_size(raft) do
      become_follower(raft, raft.current_term, nil)
    else
      {%{raft | active_peers: MapSet.new()}, [:reset_election_timer]}
    end
  end

  def handle_election_timeout(%__MODULE__{} = raft), do: become_candidate(raft)

  @doc """
  Venció el timer de heartbeat: la líder les manda `AppendEntries` a todas, aunque tengan uno
  sin respuesta (si se perdió, este es el reintento). A una seguidora atrasada le manda, en el
  mismo mensaje, hasta `max_entries` de las entradas que le faltan.
  """
  @spec handle_heartbeat_timeout(t()) :: {t(), [efecto()]}
  def handle_heartbeat_timeout(%__MODULE__{role: :leader} = raft) do
    {raft, envios} = send_append_entries(raft, others(raft))
    {raft, [:start_heartbeat_timer | envios]}
  end

  def handle_heartbeat_timeout(%__MODULE__{} = raft), do: {raft, []}

  # ============================================================================
  # Propuestas
  # ============================================================================

  @doc """
  Anota un comando nuevo en el log de la líder y lo manda a las seguidoras que no tienen un
  `AppendEntries` sin respuesta. Las demás lo reciben cuando respondan (o en el heartbeat).

  Devuelve el índice de la entrada, para que quien propuso pueda esperar su confirmación.
  Si la réplica no es líder, devuelve a quién cree que es la líder (o `nil`).
  """
  @spec propose(t(), term()) ::
          {:ok, pos_integer(), t(), [efecto()]} | {:error, {:not_leader, peer() | nil}}
  def propose(%__MODULE__{role: :leader} = raft, command) do
    raft = append(raft, command)
    indice = last_log_index(raft)
    {raft, confirmadas} = advance_commit_index(raft)
    libres = Enum.reject(others(raft), &MapSet.member?(raft.inflight, &1))
    {raft, envios} = send_append_entries(raft, libres)
    {:ok, indice, raft, confirmadas ++ envios}
  end

  def propose(%__MODULE__{} = raft, _command), do: {:error, {:not_leader, raft.leader_id}}

  # ============================================================================
  # Mensajes entre réplicas
  # ============================================================================

  @doc "Despacha un mensaje de otra réplica a su manejador."
  @spec handle_rpc(t(), map()) :: {t(), [efecto()]}
  def handle_rpc(raft, %{type: :request_vote} = rpc), do: handle_request_vote(raft, rpc)

  def handle_rpc(raft, %{type: :request_vote_reply} = rpc),
    do: handle_request_vote_reply(raft, rpc)

  def handle_rpc(raft, %{type: :append_entries} = rpc), do: handle_append_entries(raft, rpc)

  def handle_rpc(raft, %{type: :append_entries_reply} = rpc),
    do: handle_append_entries_reply(raft, rpc)

  def handle_rpc(raft, %{type: :startup_handshake, from: peer}),
    do: handle_startup_handshake(raft, peer)

  def handle_rpc(raft, _rpc), do: {raft, []}

  @doc """
  Pedido de voto de una candidata. Lo otorga solo si se cumplen todas:

    * la réplica no está en `recovering`;
    * el pedido es del término actual (tras actualizarse si era mayor);
    * no votó a otra en este término;
    * no conoce otra líder en este término;
    * el log de la candidata está al menos tan al día como el propio.
  """
  @spec handle_request_vote(t(), map()) :: {t(), [efecto()]}
  def handle_request_vote(%__MODULE__{} = raft, rpc) do
    {raft, efectos} = actualizar_termino(raft, rpc.term)
    candidata = rpc.candidate_id

    otorga? =
      not raft.recovering and
        rpc.term == raft.current_term and
        raft.voted_for in [nil, candidata] and
        raft.leader_id in [nil, candidata] and
        up_to_date_log?(raft, rpc.last_log_index, rpc.last_log_term)

    raft = if otorga?, do: %{raft | voted_for: candidata}, else: raft

    respuesta = %{
      type: :request_vote_reply,
      term: raft.current_term,
      from: raft.me,
      vote_granted: otorga?
    }

    timer = if otorga?, do: [:reset_election_timer], else: []
    {raft, Enum.uniq(efectos ++ timer) ++ [{:cast, candidata, respuesta}]}
  end

  @doc "Respuesta a un pedido de voto. Con mayoría, la candidata asume como líder."
  @spec handle_request_vote_reply(t(), map()) :: {t(), [efecto()]}
  def handle_request_vote_reply(%__MODULE__{} = raft, rpc) do
    {raft, efectos} = actualizar_termino(raft, rpc.term)

    if raft.role == :candidate and rpc.term == raft.current_term and rpc.vote_granted do
      raft = %{raft | votes_received: MapSet.put(raft.votes_received, rpc.from)}

      if MapSet.size(raft.votes_received) >= quorum_size(raft) do
        {raft, efectos_lider} = become_leader(raft)
        {raft, efectos ++ efectos_lider}
      else
        {raft, efectos}
      end
    else
      {raft, efectos}
    end
  end

  @doc """
  Heartbeat o entradas nuevas de la líder.

    1. Si es de un término viejo, lo rechaza para que esa líder se entere.
    2. Reconoce a la líder y reinicia su timer de elección.
    3. Si su log no coincide en `prev_log_index`, responde que no y la líder retrocede.
    4. Si coincide, anexa las entradas (descartando las que estén en conflicto), avanza lo
       confirmado y devuelve las entradas recién confirmadas para aplicar.

  Si estaba en `recovering` y quedó al día hasta lo confirmado por la líder, sale de ese estado.
  """
  @spec handle_append_entries(t(), map()) :: {t(), [efecto()]}
  def handle_append_entries(%__MODULE__{} = raft, rpc) do
    if rpc.term < raft.current_term do
      {raft, [{:cast, rpc.leader_id, respuesta_append(raft, false, 0)}]}
    else
      {raft, efectos} = reconocer_lider(raft, rpc)

      if match_log_at?(raft.log, rpc.prev_log_index, rpc.prev_log_term) do
        ultimo_nuevo = rpc.prev_log_index + length(rpc.entries)
        commit = max(raft.commit_index, min(rpc.leader_commit, ultimo_nuevo))
        raft = %{raft | log: merge_entries(raft.log, rpc.entries), commit_index: commit}

        raft =
          if raft.recovering and rpc.term >= 1 and ultimo_nuevo >= rpc.leader_commit,
            do: %{raft | recovering: false},
            else: raft

        {raft, confirmadas} = take_newly_committed(raft)

        {raft,
         efectos ++
           confirmadas ++ [{:cast, rpc.leader_id, respuesta_append(raft, true, ultimo_nuevo)}]}
      else
        {raft, efectos ++ [{:cast, rpc.leader_id, respuesta_append(raft, false, 0)}]}
      end
    end
  end

  @doc """
  Respuesta de una seguidora a un `AppendEntries`.

  La seguidora ya no tiene un mensaje sin respuesta. Si fue exitosa, la líder registra hasta
  dónde la tiene, avanza lo confirmado y, si todavía le faltan entradas, le manda el tramo
  siguiente. Si no, retrocede su `next_index` para esa seguidora y le reenvía desde ahí.
  """
  @spec handle_append_entries_reply(t(), map()) :: {t(), [efecto()]}
  def handle_append_entries_reply(%__MODULE__{} = raft, rpc) do
    {raft, efectos} = actualizar_termino(raft, rpc.term)

    if raft.role == :leader and rpc.term == raft.current_term do
      peer = rpc.from

      raft = %{
        raft
        | active_peers: MapSet.put(raft.active_peers, peer),
          inflight: MapSet.delete(raft.inflight, peer)
      }

      if rpc.success do
        match = max(Map.get(raft.match_index, peer, 0), rpc.match_index)

        raft = %{
          raft
          | match_index: Map.put(raft.match_index, peer, match),
            next_index: Map.put(raft.next_index, peer, match + 1)
        }

        {raft, confirmadas} = advance_commit_index(raft)

        atrasada = if match < last_log_index(raft), do: [peer], else: []
        {raft, envios} = send_append_entries(raft, atrasada)
        {raft, efectos ++ confirmadas ++ envios}
      else
        actual = Map.get(raft.next_index, peer, last_log_index(raft) + 1)
        siguiente = max(1, min(actual - 1, rpc.last_log_index + 1))
        raft = %{raft | next_index: Map.put(raft.next_index, peer, siguiente)}
        {raft, envios} = send_append_entries(raft, [peer])
        {raft, efectos ++ envios}
      end
    else
      {raft, efectos}
    end
  end

  @doc """
  Una réplica avisa que volvió a arrancar (vacía). Si esta réplica es la líder, le manda todo el
  log desde la entrada 1. Si no es líder, lo ignora: la réplica reiniciada espera a la líder.
  """
  @spec handle_startup_handshake(t(), peer()) :: {t(), [efecto()]}
  def handle_startup_handshake(%__MODULE__{role: :leader} = raft, peer) do
    if peer in others(raft) do
      raft = %{
        raft
        | next_index: Map.put(raft.next_index, peer, 1),
          match_index: Map.put(raft.match_index, peer, 0)
      }

      send_append_entries(raft, [peer])
    else
      {raft, []}
    end
  end

  def handle_startup_handshake(%__MODULE__{} = raft, _peer), do: {raft, []}

  # ============================================================================
  # Log y quórum
  # ============================================================================

  @doc "Cantidad de réplicas que forman mayoría: `div(N, 2) + 1`."
  @spec quorum_size(t()) :: pos_integer()
  def quorum_size(%__MODULE__{peers: peers}), do: div(length(peers), 2) + 1

  @doc "Indica si la réplica es la líder."
  @spec leader?(t()) :: boolean()
  def leader?(%__MODULE__{role: role}), do: role == :leader

  @doc "Índice de la última entrada del log (0 si está vacío)."
  @spec last_log_index(t()) :: non_neg_integer()
  def last_log_index(%__MODULE__{log: log}), do: length(log)

  @doc "Término de la última entrada del log (0 si está vacío)."
  @spec last_log_term(t()) :: non_neg_integer()
  def last_log_term(%__MODULE__{log: log} = raft), do: term_at(log, last_log_index(raft))

  @doc """
  Arma el `AppendEntries` para `peer`: hasta `max_entries` entradas desde su `next_index`, con el
  índice y término de la entrada anterior para que la seguidora verifique que su log coincide.
  """
  @spec build_append_entries(t(), peer()) :: map()
  def build_append_entries(%__MODULE__{} = raft, peer) do
    siguiente = Map.get(raft.next_index, peer, last_log_index(raft) + 1)
    previo = siguiente - 1

    %{
      type: :append_entries,
      term: raft.current_term,
      leader_id: raft.me,
      prev_log_index: previo,
      prev_log_term: term_at(raft.log, previo),
      entries: Enum.slice(raft.log, previo, raft.max_entries),
      leader_commit: raft.commit_index
    }
  end

  @doc """
  Avanza `commit_index` hasta la entrada más alta que tenga una mayoría y sea del término
  actual. Las entradas de términos anteriores se confirman indirectamente, al confirmarse una
  posterior (§5.4.2 de Raft). Devuelve las entradas recién confirmadas.
  """
  @spec advance_commit_index(t()) :: {t(), [efecto()]}
  def advance_commit_index(%__MODULE__{role: :leader} = raft) do
    ultimo = last_log_index(raft)

    nuevo =
      Enum.find(ultimo..(raft.commit_index + 1)//-1, fn n ->
        term_at(raft.log, n) == raft.current_term and replicas_con(raft, n) >= quorum_size(raft)
      end)

    raft = if nuevo, do: %{raft | commit_index: nuevo}, else: raft
    take_newly_committed(raft)
  end

  def advance_commit_index(%__MODULE__{} = raft), do: {raft, []}

  @doc """
  Toma las entradas confirmadas que todavía no se aplicaron y adelanta `last_applied`.
  """
  @spec take_newly_committed(t()) :: {t(), [efecto()]}
  def take_newly_committed(%__MODULE__{} = raft) do
    if raft.commit_index > raft.last_applied do
      entradas = Enum.slice(raft.log, raft.last_applied, raft.commit_index - raft.last_applied)
      {%{raft | last_applied: raft.commit_index}, [{:committed, entradas}]}
    else
      {raft, []}
    end
  end

  @doc """
  Regla de elección: el log de la candidata está al menos tan al día como el propio si su última
  entrada es de un término mayor o, a igual término, si su log es al menos igual de largo.
  """
  @spec up_to_date_log?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def up_to_date_log?(%__MODULE__{} = raft, indice_candidata, termino_candidata) do
    {termino_candidata, indice_candidata} >= {last_log_term(raft), last_log_index(raft)}
  end

  @doc "Indica si el log tiene en `indice` una entrada del término `termino` (el 0 siempre coincide)."
  @spec match_log_at?([LogEntry.t()], non_neg_integer(), non_neg_integer()) :: boolean()
  def match_log_at?(_log, 0, _termino), do: true
  def match_log_at?(log, indice, termino), do: term_at(log, indice) == termino

  @doc """
  Anexa entradas de la líder. Si en una posición ya hay una entrada de otro término, la descarta
  junto con todas las posteriores (nunca son entradas confirmadas) y sigue desde ahí.
  """
  @spec merge_entries([LogEntry.t()], [LogEntry.t()]) :: [LogEntry.t()]
  def merge_entries(log, entradas) do
    Enum.reduce(entradas, log, fn %LogEntry{index: indice, term: termino} = entrada, acc ->
      case Enum.at(acc, indice - 1) do
        nil -> acc ++ [entrada]
        %LogEntry{term: ^termino} -> acc
        _en_conflicto -> Enum.take(acc, indice - 1) ++ [entrada]
      end
    end)
  end

  # ============================================================================
  # Helpers privados
  # ============================================================================

  defp others(raft), do: List.delete(raft.peers, raft.me)

  defp append(raft, command) do
    entrada = %LogEntry{
      index: last_log_index(raft) + 1,
      term: raft.current_term,
      command: command
    }

    %{raft | log: raft.log ++ [entrada]}
  end

  # Manda un AppendEntries a cada peer y lo marca como sin respuesta
  defp send_append_entries(raft, peers) do
    envios = Enum.map(peers, &{:cast, &1, build_append_entries(raft, &1)})
    {%{raft | inflight: Enum.into(peers, raft.inflight)}, envios}
  end

  defp term_at(_log, 0), do: 0

  defp term_at(log, indice) do
    case Enum.at(log, indice - 1) do
      nil -> nil
      %LogEntry{term: termino} -> termino
    end
  end

  # Cuántas réplicas (contando a la líder) tienen el log al menos hasta `indice`.
  defp replicas_con(raft, indice) do
    1 + Enum.count(raft.match_index, fn {_peer, match} -> match >= indice end)
  end

  # Regla de Raft: quien ve un término mayor se actualiza y pasa a seguidora.
  defp actualizar_termino(raft, termino) when termino > raft.current_term,
    do: become_follower(raft, termino, nil)

  defp actualizar_termino(raft, _termino), do: {raft, []}

  defp reconocer_lider(raft, rpc) do
    {raft, efectos} = actualizar_termino(raft, rpc.term)

    if raft.role == :follower do
      {%{raft | leader_id: rpc.leader_id}, efectos ++ [:reset_election_timer]}
    else
      {raft, efectos_seguidora} = become_follower(raft, rpc.term, rpc.leader_id)
      {raft, efectos ++ efectos_seguidora}
    end
  end

  defp respuesta_append(raft, exito?, match) do
    %{
      type: :append_entries_reply,
      term: raft.current_term,
      from: raft.me,
      success: exito?,
      match_index: match,
      last_log_index: last_log_index(raft)
    }
  end
end
