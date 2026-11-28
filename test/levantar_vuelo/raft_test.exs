defmodule LevantarVuelo.RaftTest do
  use ExUnit.Case, async: true

  alias LevantarVuelo.Raft
  alias LevantarVuelo.Raft.LogEntry

  # ============================================================================
  # Red simulada en memoria
  #
  # Las réplicas son structs %Raft{} en un mapa. Los mensajes `{:cast, peer, rpc}` que devuelve
  # cada función van a una cola y se entregan en orden (FIFO). `descartar` permite perder
  # mensajes, por ejemplo para simular una réplica caída o aislada.
  # ============================================================================

  defp nuevo_cluster(ids) do
    nodos =
      Map.new(ids, fn id ->
        {raft, _efectos} = Raft.new(id, ids)
        {raft, _efectos} = Raft.handle_arranque_inicial(raft, false)
        {id, raft}
      end)

    %{nodos: nodos, aplicadas: Map.new(ids, &{&1, []}), efectos: Map.new(ids, &{&1, []})}
  end

  defp procesar(estado, id, {raft, efectos}) do
    estado = %{
      estado
      | nodos: Map.put(estado.nodos, id, raft),
        efectos: Map.update!(estado.efectos, id, &(&1 ++ efectos))
    }

    Enum.reduce(efectos, {estado, []}, fn
      {:cast, destino, rpc}, {e, cola} ->
        {e, cola ++ [{destino, rpc}]}

      {:committed, entradas}, {e, cola} ->
        comandos = Enum.map(entradas, & &1.command)
        {%{e | aplicadas: Map.update!(e.aplicadas, id, &(&1 ++ comandos))}, cola}

      _otro, acc ->
        acc
    end)
  end

  defp entregar(estado, [], _descartar), do: estado

  defp entregar(estado, [{destino, rpc} | resto], descartar) do
    cond do
      descartar.(destino, rpc) or not Map.has_key?(estado.nodos, destino) ->
        entregar(estado, resto, descartar)

      true ->
        {estado, nuevos} = procesar(estado, destino, Raft.handle_rpc(estado.nodos[destino], rpc))
        entregar(estado, resto ++ nuevos, descartar)
    end
  end

  defp ejecutar(estado, id, resultado, descartar \\ fn _destino, _rpc -> false end) do
    {estado, cola} = procesar(estado, id, resultado)
    entregar(estado, cola, descartar)
  end

  defp timeout(estado, id, descartar \\ fn _d, _r -> false end),
    do: ejecutar(estado, id, Raft.handle_election_timeout(estado.nodos[id]), descartar)

  defp heartbeat(estado, id, descartar \\ fn _d, _r -> false end),
    do: ejecutar(estado, id, Raft.handle_heartbeat_timeout(estado.nodos[id]), descartar)

  defp proponer(estado, id, comando, descartar \\ fn _d, _r -> false end) do
    {:ok, _indice, raft, efectos} = Raft.propose(estado.nodos[id], comando)
    ejecutar(estado, id, {raft, efectos}, descartar)
  end

  defp hacia(ids), do: fn destino, _rpc -> destino in ids end

  defp lideres(estado) do
    for {id, %Raft{role: :leader}} <- estado.nodos, do: id
  end

  defp entrada(indice, termino, comando),
    do: %LogEntry{index: indice, term: termino, command: comando}

  # Devuelve si la respuesta a un pedido de voto lo otorgó.
  defp voto(efectos) do
    Enum.any?(efectos, fn
      {:cast, _, %{type: :request_vote_reply, vote_granted: true}} -> true
      _ -> false
    end)
  end

  # ============================================================================
  # Creación y arranque
  # ============================================================================

  describe "new/3 y handle_arranque_inicial/2" do
    test "una réplica nace seguidora, en el término 0 y en recovering" do
      {raft, efectos} = Raft.new(:a, [:a, :b, :c])

      assert raft.role == :follower
      assert raft.current_term == 0
      assert raft.recovering
      assert raft.log == []
      assert efectos == [:reset_election_timer]
    end

    test "el arranque inicial la saca de recovering y, si se postula, pide un timer corto" do
      {raft, _} = Raft.new(:a, [:a, :b, :c])

      assert {%Raft{recovering: false}, []} = Raft.handle_arranque_inicial(raft, false)

      assert {%Raft{recovering: false}, [:short_election_timer]} =
               Raft.handle_arranque_inicial(raft, true)
    end

    test "en recovering no se postula al vencer el timer de elección" do
      {raft, _} = Raft.new(:a, [:a, :b, :c])
      {raft, efectos} = Raft.handle_election_timeout(raft)

      assert raft.role == :follower
      assert raft.current_term == 0
      assert efectos == [:reset_election_timer]
    end
  end

  # ============================================================================
  # Elección
  # ============================================================================

  describe "elección de líder" do
    test "con 3 réplicas, la primera en postularse gana y su :no_op se aplica en todas" do
      estado = nuevo_cluster([:a, :b, :c]) |> timeout(:a)

      assert lideres(estado) == [:a]
      assert estado.nodos.a.current_term == 1
      assert estado.nodos.b.leader_id == :a
      assert estado.nodos.c.leader_id == :a
      assert :became_leader in estado.efectos.a

      # La líder confirma el :no_op al tener mayoría; las seguidoras lo aplican con el heartbeat.
      assert estado.aplicadas.a == [:no_op]
      estado = heartbeat(estado, :a)
      assert estado.aplicadas == %{a: [:no_op], b: [:no_op], c: [:no_op]}
    end

    test "una réplica sola se elige líder y confirma sus entradas al instante" do
      estado = nuevo_cluster([:a]) |> timeout(:a)
      assert lideres(estado) == [:a]
      assert estado.aplicadas.a == [:no_op]

      estado = proponer(estado, :a, :compra)
      assert estado.aplicadas.a == [:no_op, :compra]
    end

    test "split vote: si nadie junta mayoría no hay líder, y se reintenta en el término siguiente" do
      estado = nuevo_cluster([:a, :b, :c])

      # :a y :b se postulan a la vez en el término 1 y :c no recibe nada: cada una tiene un voto.
      {estado, cola_a} = procesar(estado, :a, Raft.handle_election_timeout(estado.nodos.a))
      {estado, cola_b} = procesar(estado, :b, Raft.handle_election_timeout(estado.nodos.b))
      estado = entregar(estado, cola_a ++ cola_b, hacia([:c]))

      assert lideres(estado) == []
      assert estado.nodos.a.current_term == 1
      assert estado.nodos.b.current_term == 1

      # En el término 2 se postula solo :a y gana.
      estado = timeout(estado, :a)
      assert lideres(estado) == [:a]
      assert estado.nodos.a.current_term == 2
    end
  end

  describe "reglas de voto" do
    setup do
      {raft, _} = Raft.new(:b, [:a, :b, :c], recovering: false)

      pedido = %{
        type: :request_vote,
        term: 1,
        candidate_id: :a,
        last_log_index: 0,
        last_log_term: 0
      }

      %{raft: raft, pedido: pedido}
    end

    test "vota a una candidata válida y anota el voto", %{raft: raft, pedido: pedido} do
      {raft, efectos} = Raft.handle_request_vote(raft, pedido)
      assert voto(efectos)
      assert raft.voted_for == :a
      assert raft.current_term == 1
    end

    test "no vota mientras está en recovering", %{pedido: pedido} do
      {raft, _} = Raft.new(:b, [:a, :b, :c])
      {raft, efectos} = Raft.handle_request_vote(raft, pedido)
      refute voto(efectos)
      assert raft.voted_for == nil
    end

    test "no vota a una candidata de un término menor", %{raft: raft, pedido: pedido} do
      raft = %{raft | current_term: 3}
      {_raft, efectos} = Raft.handle_request_vote(raft, pedido)
      refute voto(efectos)
    end

    test "no vota dos veces en el mismo término", %{raft: raft, pedido: pedido} do
      {raft, _} = Raft.handle_request_vote(raft, pedido)
      {raft, efectos} = Raft.handle_request_vote(raft, %{pedido | candidate_id: :c})
      refute voto(efectos)
      assert raft.voted_for == :a
    end

    test "no vota si ya conoce a la líder de ese término", %{raft: raft, pedido: pedido} do
      raft = %{raft | current_term: 1, leader_id: :c}
      {_raft, efectos} = Raft.handle_request_vote(raft, pedido)
      refute voto(efectos)
    end

    test "no vota a una candidata con el log atrasado", %{raft: raft, pedido: pedido} do
      raft = %{raft | log: [entrada(1, 1, :no_op)], current_term: 1}
      {_raft, efectos} = Raft.handle_request_vote(raft, %{pedido | term: 2})
      refute voto(efectos)
    end
  end

  # ============================================================================
  # Replicación y confirmación
  # ============================================================================

  describe "replicación" do
    test "una entrada se confirma con la mayoría aunque una réplica no responda" do
      estado =
        nuevo_cluster([:a, :b, :c])
        |> timeout(:a)
        |> proponer(:a, :compra, hacia([:c]))

      assert estado.aplicadas.a == [:no_op, :compra]

      estado = heartbeat(estado, :a, hacia([:c]))
      assert estado.aplicadas.b == [:no_op, :compra]
      assert estado.aplicadas.c == []

      # Cuando :c vuelve a recibir mensajes, el heartbeat le manda lo que le falta.
      estado = heartbeat(estado, :a) |> heartbeat(:a)
      assert estado.aplicadas.c == [:no_op, :compra]
    end

    test "sin mayoría, la entrada no se confirma" do
      estado =
        nuevo_cluster([:a, :b, :c])
        |> timeout(:a)
        |> proponer(:a, :compra, hacia([:b, :c]))

      assert estado.aplicadas.a == [:no_op]
      assert estado.nodos.a.commit_index == 1
    end

    test "propose en una seguidora devuelve quién es la líder" do
      estado = nuevo_cluster([:a, :b, :c]) |> timeout(:a)
      assert Raft.propose(estado.nodos.b, :compra) == {:error, {:not_leader, :a}}
    end

    for n <- [1, 3, 5] do
      test "con #{n} réplicas, una entrada se confirma con #{div(n, 2) + 1} y no con menos" do
        n = unquote(n)
        ids = Enum.map(1..n, &:"r#{&1}")
        [lider | seguidoras] = ids
        mayoria = div(n, 2) + 1

        estado = nuevo_cluster(ids) |> timeout(lider)

        # Responden justo las necesarias para llegar a la mayoría (contando a la líder).
        sin_respuesta = Enum.drop(seguidoras, mayoria - 1)
        con_mayoria = proponer(estado, lider, :compra, hacia(sin_respuesta))
        assert con_mayoria.aplicadas[lider] == [:no_op, :compra]

        if n > 1 do
          # Una seguidora menos y ya no alcanza.
          sin_respuesta = Enum.drop(seguidoras, mayoria - 2)
          sin_mayoria = proponer(estado, lider, :compra, hacia(sin_respuesta))
          assert sin_mayoria.aplicadas[lider] == [:no_op]
        end
      end
    end

    test "la líder no confirma por conteo una entrada de un término anterior" do
      lider = %Raft{
        me: :a,
        peers: [:a, :b, :c],
        role: :leader,
        current_term: 2,
        recovering: false,
        log: [entrada(1, 1, :compra)],
        match_index: %{b: 1, c: 0},
        next_index: %{b: 2, c: 1}
      }

      # La entrada 1 está en la mayoría (:a y :b) pero es del término 1: no se confirma sola.
      {lider, efectos} = Raft.advance_commit_index(lider)
      assert lider.commit_index == 0
      assert efectos == []

      # Al confirmarse una entrada del término 2, se confirma también la anterior.
      lider = %{lider | log: lider.log ++ [entrada(2, 2, :no_op)], match_index: %{b: 2, c: 0}}
      {lider, efectos} = Raft.advance_commit_index(lider)
      assert lider.commit_index == 2
      assert [{:committed, [%LogEntry{command: :compra}, %LogEntry{command: :no_op}]}] = efectos
    end

    test "una seguidora descarta entradas en conflicto que no estaban confirmadas" do
      {seguidora, _} = Raft.new(:b, [:a, :b, :c], recovering: false)
      seguidora = %{seguidora | current_term: 1, log: [entrada(1, 1, :no_op), entrada(2, 1, :x)]}

      mensaje = %{
        type: :append_entries,
        term: 2,
        leader_id: :a,
        prev_log_index: 1,
        prev_log_term: 1,
        entries: [entrada(2, 2, :y)],
        leader_commit: 0
      }

      {seguidora, _} = Raft.handle_append_entries(seguidora, mensaje)
      assert Enum.map(seguidora.log, &{&1.term, &1.command}) == [{1, :no_op}, {2, :y}]
    end

    test "rechaza un AppendEntries de un término viejo" do
      {seguidora, _} = Raft.new(:b, [:a, :b, :c], recovering: false)
      seguidora = %{seguidora | current_term: 3}

      mensaje = %{
        type: :append_entries,
        term: 2,
        leader_id: :a,
        prev_log_index: 0,
        prev_log_term: 0,
        entries: [],
        leader_commit: 0
      }

      {seguidora, efectos} = Raft.handle_append_entries(seguidora, mensaje)
      assert seguidora.leader_id == nil

      assert [{:cast, :a, %{type: :append_entries_reply, success: false, term: 3}}] = efectos
    end
  end

  # ============================================================================
  # Control de flujo de AppendEntries
  # ============================================================================

  describe "control de flujo de AppendEntries" do
    defp casts_a(efectos, peer) do
      for {:cast, ^peer, %{type: :append_entries} = rpc} <- efectos, do: rpc
    end

    test "con un AppendEntries sin respuesta, las propuestas se acumulan y salen juntas" do
      estado = nuevo_cluster([:a, :b, :c]) |> timeout(:a)
      lider = estado.nodos.a
      assert MapSet.size(lider.inflight) == 0

      {:ok, 2, lider, efectos} = Raft.propose(lider, :x1)
      assert [%{entries: [%LogEntry{command: :x1}]}] = casts_a(efectos, :b)

      # :b todavía no respondió: x2 y x3 no le generan mensajes
      {:ok, 3, lider, efectos} = Raft.propose(lider, :x2)
      assert casts_a(efectos, :b) == []
      {:ok, 4, lider, efectos} = Raft.propose(lider, :x3)
      assert efectos == []

      # Al responder :b, se confirma x1 y le sale un solo mensaje con x2 y x3
      respuesta = %{
        type: :append_entries_reply,
        term: lider.current_term,
        from: :b,
        success: true,
        match_index: 2,
        last_log_index: 2
      }

      {lider, efectos} = Raft.handle_append_entries_reply(lider, respuesta)
      assert lider.commit_index == 2
      assert Enum.any?(efectos, &match?({:committed, [%LogEntry{command: :x1}]}, &1))
      assert [%{entries: entradas}] = casts_a(efectos, :b)
      assert Enum.map(entradas, & &1.command) == [:x2, :x3]
    end

    test "manda como máximo max_entries por mensaje y pone al día a una atrasada por tramos" do
      estado = nuevo_cluster([:a, :b, :c]) |> timeout(:a)
      estado = put_in(estado.nodos.a.max_entries, 2)

      # :c no recibe nada mientras se proponen 5 comandos: queda atrasada
      estado =
        Enum.reduce(1..5, estado, fn n, e -> proponer(e, :a, :"x#{n}", hacia([:c])) end)

      assert length(estado.nodos.c.log) == 1
      assert MapSet.member?(estado.nodos.a.inflight, :c)

      # El heartbeat le manda aunque tenga un mensaje sin respuesta (reintento) y, con cada
      # respuesta, la líder le manda el tramo siguiente
      estado = %{estado | efectos: Map.put(estado.efectos, :a, [])}
      estado = heartbeat(estado, :a)

      assert estado.nodos.c.log == estado.nodos.a.log
      assert estado.aplicadas.c == [:no_op, :x1, :x2, :x3, :x4, :x5]

      tramos = casts_a(estado.efectos.a, :c)
      assert Enum.all?(tramos, &(length(&1.entries) <= 2))
      assert Enum.map(tramos, &length(&1.entries)) == [2, 2, 1]
    end
  end

  # ============================================================================
  # Pérdida de liderazgo
  # ============================================================================

  describe "pérdida de liderazgo" do
    test "al ver un término mayor, la líder pasa a seguidora y emite :lost_leadership" do
      estado = nuevo_cluster([:a, :b, :c]) |> timeout(:a)

      pedido = %{
        type: :request_vote,
        term: 5,
        candidate_id: :b,
        last_log_index: 1,
        last_log_term: 1
      }

      {raft, efectos} = Raft.handle_request_vote(estado.nodos.a, pedido)

      assert raft.role == :follower
      assert raft.current_term == 5
      assert :lost_leadership in efectos
      assert :stop_heartbeat_timer in efectos
    end

    test "check quorum: la líder que no escucha a la mayoría deja de ser líder" do
      estado = nuevo_cluster([:a, :b, :c]) |> timeout(:a)

      # Primera ventana: las seguidoras respondieron al :no_op, sigue siendo líder.
      {lider, _} = Raft.handle_election_timeout(estado.nodos.a)
      assert lider.role == :leader

      # Segunda ventana sin ninguna respuesta: se baja.
      {lider, efectos} = Raft.handle_election_timeout(lider)
      assert lider.role == :follower
      assert :lost_leadership in efectos
    end
  end

  # ============================================================================
  # Réplica reiniciada (recovering)
  # ============================================================================

  describe "réplica reiniciada" do
    setup do
      estado =
        nuevo_cluster([:a, :b, :c])
        |> timeout(:a)
        |> proponer(:a, :compra)
        |> heartbeat(:a)

      # :c se reinicia: vuelve vacía, en el término 0 y en recovering.
      {nueva_c, _} = Raft.new(:c, [:a, :b, :c])

      estado = %{
        estado
        | nodos: Map.put(estado.nodos, :c, nueva_c),
          aplicadas: Map.put(estado.aplicadas, :c, [])
      }

      %{estado: estado}
    end

    test "con el handshake, la líder le manda todo el log y recién ahí sale de recovering",
         %{estado: estado} do
      assert estado.nodos.c.recovering

      handshake = %{type: :startup_handshake, from: :c}
      estado = ejecutar(estado, :a, Raft.handle_rpc(estado.nodos.a, handshake))

      refute estado.nodos.c.recovering
      assert estado.nodos.c.log == estado.nodos.a.log
      assert estado.aplicadas.c == [:no_op, :compra]
    end

    test "sin handshake, el heartbeat de la líder también la pone al día", %{estado: estado} do
      estado = heartbeat(estado, :a)

      refute estado.nodos.c.recovering
      assert estado.aplicadas.c == [:no_op, :compra]
    end

    test "no sale de recovering por mensajes de réplicas que no son líderes", %{estado: estado} do
      {otra_vacia, _} = Raft.new(:b, [:a, :b, :c])
      handshake = %{type: :startup_handshake, from: :c}
      assert Raft.handle_rpc(otra_vacia, handshake) == {otra_vacia, []}

      falso_lider = %{
        type: :append_entries,
        term: 0,
        leader_id: :b,
        prev_log_index: 0,
        prev_log_term: 0,
        entries: [],
        leader_commit: 0
      }

      {c, _} = Raft.handle_append_entries(estado.nodos.c, falso_lider)
      assert c.recovering
    end

    test "si la líder cae antes de ponerla al día, no se puede elegir otra líder (límite documentado)",
         %{estado: estado} do
      estado = %{estado | nodos: Map.delete(estado.nodos, :a)}
      estado = timeout(estado, :b)

      assert lideres(estado) == []
      assert estado.nodos.c.recovering
      assert estado.nodos.c.voted_for == nil
    end
  end
end
