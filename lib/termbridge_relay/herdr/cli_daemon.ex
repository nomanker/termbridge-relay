defmodule TermbridgeRelay.Herdr.CliDaemon do
  @moduledoc """
  Local Unix-socket daemon hosted inside the already-running `tb-host` BEAM VM
  (`~/.config/termbridge-relay/cli.sock`, mode `0600`).

  Maintains:
  1. One lightweight observer `RelayClient` tracking online hosts in real time.
  2. A warm `RelayClient` session per active phone reverse host (`diag-*`),
     multiplexing concurrent `phone-use` and `diag` streams over the existing
     encrypted WebSocket so `tb phone ...` and `tb diag` execute with zero
     BEAM startup and zero TLS/WS handshake overhead (~50-120ms total).
  """

  use GenServer
  require Logger

  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Redaction
  alias TermbridgeRelay.Settings
  alias TermbridgeRelay.Transport.RelayClient

  @default_call_timeout_ms 15_000
  @push_apk_timeout_ms 180_000
  @max_push_apk_bytes 150 * 1024 * 1024
  @push_apk_chunk_bytes 32 * 1024
  @max_socket_line_bytes 262_144

  def default_socket_path do
    case System.get_env("TB_CLI_SOCKET") do
      nil ->
        Path.join([System.user_home!(), ".config", "termbridge-relay", "cli.sock"])

      "" ->
        ""

      "off" ->
        ""

      custom ->
        Path.expand(custom)
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    socket_path = Keyword.get_lazy(opts, :socket_path, &default_socket_path/0)

    if socket_path == "" do
      :ignore
    else
      conn = %{
        relay_url: Settings.resolve_relay_url(opts),
        discovery_url: Settings.resolve_discovery_url(opts),
        discovery_token: Settings.resolve_discovery_token(opts),
        secret: Settings.resolve_secret(opts),
        tls_pin: Settings.resolve_tls_pin(opts)
      }

      reconnect? = Keyword.get(opts, :reconnect, true)

      with :ok <- prepare_socket_dir(socket_path),
           {:ok, listen_sock} <- listen_unix(socket_path),
           {:ok, observer_pid} <- start_observer_client(conn, reconnect?) do
        daemon = self()
        acceptor = spawn_link(fn -> accept_loop(listen_sock, daemon) end)
        Logger.info("[cli-daemon] listening on #{socket_path}")

        {:ok,
         %{
           socket_path: socket_path,
           listen_sock: listen_sock,
           acceptor: acceptor,
           conn: conn,
           observer_pid: observer_pid,
           hosts: [],
           sessions: %{},
           pid_to_host: %{}
         }}
      else
        {:error, reason} ->
          Logger.warning("[cli-daemon] disabled (#{inspect(reason)})")
          :ignore
      end
    end
  end

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, &Redaction.redact_state/1)
  end

  @impl true
  def terminate(_reason, state) do
    if state[:listen_sock], do: :gen_tcp.close(state.listen_sock)
    if state[:socket_path], do: File.rm(state.socket_path)
    if state[:observer_pid], do: RelayClient.close(state.observer_pid)

    Enum.each(state[:sessions] || %{}, fn {_host_id, sess} ->
      RelayClient.close(sess.pid)
    end)

    :ok
  end

  # --- Local CLI RPC API ---

  @impl true
  def handle_call({:rpc, %{"cmd" => "ping"}}, _from, state) do
    phone_host = first_phone_host(state.hosts)

    {:reply,
     %{
       "ok" => true,
       "hosts" => state.hosts,
       "phone_host" => phone_host,
       "warm_hosts" => Map.keys(state.sessions)
     }, state}
  end

  def handle_call({:rpc, %{"cmd" => "hosts"}}, _from, state) do
    {:reply, %{"ok" => true, "hosts" => state.hosts}, state}
  end

  def handle_call({:rpc, %{"cmd" => "diag"} = msg}, from, state) do
    requested_host = msg["host_id"] || ""
    enqueue_stream_call(requested_host, "diag", nil, from, state)
  end

  def handle_call({:rpc, %{"cmd" => "phone"} = msg}, from, state) do
    requested_host = msg["host_id"] || ""
    req = msg["req"]

    if is_map(req) do
      enqueue_stream_call(requested_host, "phone-use", Jason.encode!(req) <> "\n", from, state)
    else
      {:reply, %{"ok" => false, "error" => "missing req object for phone command"}, state}
    end
  end

  def handle_call({:rpc, %{"cmd" => "push_apk"} = msg}, from, state) do
    requested_host = msg["host_id"] || ""
    raw_path = msg["path"] || ""

    case prepare_apk_file(raw_path) do
      {:ok, meta} ->
        enqueue_stream_call(
          requested_host,
          "push-apk",
          {:file_stream, meta},
          from,
          state,
          @push_apk_timeout_ms
        )

      {:error, reason} ->
        {:reply, %{"ok" => false, "error" => reason}, state}
    end
  end

  def handle_call({:rpc, _other}, _from, state) do
    {:reply, %{"ok" => false, "error" => "unknown cli-daemon command"}, state}
  end

  # --- Relay Events ---

  @impl true
  def handle_info({:relay_resolved, _pid, _resolved_url}, state) do
    # Keep state.conn.relay_url as the original template so future reconnects
    # always re-query discovery rather than pinning a stale IP.
    {:noreply, state}
  end

  def handle_info({:relay_connected, pid}, %{observer_pid: pid} = state) do
    {:noreply, state}
  end

  def handle_info({:relay_disconnected, pid, _reason}, %{observer_pid: pid} = state) do
    {:noreply, state}
  end

  def handle_info({:relay_frame, pid, raw}, %{observer_pid: pid} = state) do
    case Frame.decode_frame(raw) do
      {:ok, {:control, %{"t" => "host_list_result", "hosts" => hosts}}} when is_list(hosts) ->
        state = %{state | hosts: hosts}
        state = maybe_prewarm_phone_host(state)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:relay_connected, pid}, state) do
    case Map.get(state.pid_to_host, pid) do
      nil ->
        {:noreply, state}

      host_id ->
        {:noreply, state} = mark_session_connected(host_id, state)
        {:noreply, state}
    end
  end

  def handle_info({:relay_disconnected, pid, reason}, state) do
    case Map.pop(state.pid_to_host, pid) do
      {nil, _} ->
        {:noreply, state}

      {host_id, pid_to_host} ->
        {sess, sessions} = Map.pop(state.sessions, host_id)

        if sess do
          fail_all_session_waiters(sess, "phone host disconnected: #{inspect(reason)}")
        end

        {:noreply, %{state | sessions: sessions, pid_to_host: pid_to_host}}
    end
  end

  def handle_info({:relay_frame, pid, raw}, state) do
    case Map.get(state.pid_to_host, pid) do
      nil ->
        {:noreply, state}

      host_id ->
        case Frame.decode_frame(raw) do
          {:ok, {:control, %{"t" => "host_list_result", "hosts" => hosts}}} when is_list(hosts) ->
            state = %{state | hosts: hosts}
            state = mark_session_ready(host_id, state)
            {:noreply, state}

          {:ok, {:control, %{"t" => "error", "message" => msg}}} ->
            {:noreply, fail_host_session(host_id, msg, state)}

          {:ok, {:stream_open_ok, stream_id}} ->
            {:noreply, handle_stream_open_ok(host_id, stream_id, state)}

          {:ok, {:stream_data, stream_id, chunk}} ->
            {:noreply, handle_stream_data(host_id, stream_id, chunk, state)}

          {:ok, {:stream_half_close, stream_id}} ->
            {:noreply, finish_stream(host_id, stream_id, state)}

          {:ok, {:stream_close, stream_id}} ->
            {:noreply, finish_stream(host_id, stream_id, state)}

          {:ok, {:stream_error, stream_id, reason}} ->
            {:noreply, fail_stream(host_id, stream_id, reason, state)}

          _ ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:call_timeout, host_id, stream_id}, state) do
    {:noreply, fail_stream(host_id, stream_id, "timed out waiting for phone response", state)}
  end

  def handle_info({:pending_timeout, host_id, ref}, state) do
    case Map.get(state.sessions, host_id) do
      nil ->
        {:noreply, state}

      sess ->
        {timed_out, remaining} = Enum.split_with(sess.pending, &(&1.ref == ref))

        Enum.each(timed_out, fn item ->
          GenServer.reply(item.from, %{"ok" => false, "error" => "timed out connecting to #{host_id}"})
        end)

        {:noreply, put_in(state.sessions[host_id], %{sess | pending: remaining})}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # --- Stream Lifecycle Helpers ---

  defp enqueue_stream_call(requested_host, target, payload, from, state, timeout_ms \\ @default_call_timeout_ms) do
    host_id =
      if is_binary(requested_host) and requested_host != "" do
        requested_host
      else
        first_phone_host(state.hosts)
      end

    if is_nil(host_id) do
      {:reply,
       %{
         "ok" => false,
         "error" => "no online phone node (diag-*) found in this room"
       }, state}
    else
      case ensure_host_session(host_id, state) do
        {:ok, state} ->
          sess = Map.fetch!(state.sessions, host_id)

          if sess.ready do
            state = dispatch_stream(host_id, target, payload, from, state, timeout_ms)
            {:noreply, state}
          else
            ref = make_ref()
            timer = Process.send_after(self(), {:pending_timeout, host_id, ref}, @default_call_timeout_ms)
            item = %{ref: ref, target: target, payload: payload, from: from, timer: timer, timeout_ms: timeout_ms}
            updated = %{sess | pending: sess.pending ++ [item]}
            {:noreply, put_in(state.sessions[host_id], updated)}
          end

        {:error, reason} ->
          {:reply, %{"ok" => false, "error" => "failed to connect to #{host_id}: #{inspect(reason)}"}, state}
      end
    end
  end

  defp maybe_prewarm_phone_host(state) do
    case first_phone_host(state.hosts) do
      nil ->
        state

      host_id ->
        if Map.has_key?(state.sessions, host_id) do
          state
        else
          case ensure_host_session(host_id, state) do
            {:ok, next_state} -> next_state
            {:error, _} -> state
          end
        end
    end
  end

  defp ensure_host_session(host_id, state) do
    if Map.has_key?(state.sessions, host_id) do
      {:ok, state}
    else
      case RelayClient.start_link(
             owner: self(),
             relay_url: state.conn.relay_url,
             discovery_url: state.conn.discovery_url,
             discovery_token: state.conn.discovery_token,
             secret: state.conn.secret,
             tls_pin: state.conn.tls_pin,
             hello: %{
               "t" => "hello",
               "role" => "client",
               "hostId" => host_id,
               "name" => "TermBridge CLI Daemon",
               "wantsHosts" => true,
               "wantsTopology" => false,
               "clientInstanceId" => Auth.random_uuid()
             },
             reconnect: false
           ) do
        {:ok, pid} ->
          sess = %{
            pid: pid,
            connected: false,
            ready: false,
            next_stream_id: 1,
            pending: [],
            streams: %{}
          }

          {:ok,
           %{
             state
             | sessions: Map.put(state.sessions, host_id, sess),
               pid_to_host: Map.put(state.pid_to_host, pid, host_id)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp mark_session_connected(host_id, state) do
    case Map.get(state.sessions, host_id) do
      nil -> {:noreply, state}
      sess -> {:noreply, put_in(state.sessions[host_id], %{sess | connected: true})}
    end
  end

  defp mark_session_ready(host_id, state) do
    case Map.get(state.sessions, host_id) do
      nil ->
        state

      %{ready: true} ->
        state

      sess ->
        pending = sess.pending
        state = put_in(state.sessions[host_id], %{sess | connected: true, ready: true, pending: []})

        Enum.reduce(pending, state, fn item, acc ->
          Process.cancel_timer(item.timer)
          dispatch_stream(
            host_id,
            item.target,
            item.payload,
            item.from,
            acc,
            Map.get(item, :timeout_ms, @default_call_timeout_ms)
          )
        end)
    end
  end

  defp dispatch_stream(host_id, target, payload, from, state, timeout_ms) do
    sess = Map.fetch!(state.sessions, host_id)
    stream_id = sess.next_stream_id
    timer = Process.send_after(self(), {:call_timeout, host_id, stream_id}, timeout_ms)

    entry = %{
      target: target,
      payload: payload,
      from: from,
      timer: timer,
      acc: <<>>
    }

    updated = %{
      sess
      | next_stream_id: stream_id + 1,
        streams: Map.put(sess.streams, stream_id, entry)
    }

    _ = RelayClient.send_binary(sess.pid, Frame.encode_stream_open(stream_id, target))
    put_in(state.sessions[host_id], updated)
  end

  defp handle_stream_open_ok(host_id, stream_id, state) do
    with sess when not is_nil(sess) <- Map.get(state.sessions, host_id),
         entry when not is_nil(entry) <- Map.get(sess.streams, stream_id) do
      case entry.payload do
        bin when is_binary(bin) ->
          _ = RelayClient.send_binary(sess.pid, Frame.encode_stream_data(stream_id, bin))
          _ = RelayClient.send_binary(sess.pid, Frame.encode_stream_half_close(stream_id))

        {:file_stream, meta} ->
          relay_pid = sess.pid

          Task.start(fn ->
            stream_apk_file(relay_pid, stream_id, meta)
          end)

        _ ->
          :ok
      end

      state
    else
      _ -> state
    end
  end

  defp prepare_apk_file(raw_path) when is_binary(raw_path) do
    trimmed = String.trim(raw_path)

    if trimmed == "" do
      {:error, "missing APK file path"}
    else
      expanded = Path.expand(trimmed)

      with {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(expanded),
           true <- size > 4 and size <= @max_push_apk_bytes,
           {:ok, head} <- read_first_bytes(expanded, 4),
           true <- head == <<"PK", 3, 4>> do
        sha256 = compute_file_sha256(expanded)
        {:ok, %{path: expanded, name: Path.basename(expanded), size: size, sha256: sha256}}
      else
        {:error, reason} -> {:error, "cannot read APK file #{expanded}: #{inspect(reason)}"}
        false -> {:error, "file is not a valid APK/ZIP or exceeds 150 MB limit: #{expanded}"}
        _ -> {:error, "invalid APK file: #{expanded}"}
      end
    end
  end

  defp read_first_bytes(path, count) do
    File.open(path, [:read, :binary], fn io ->
      IO.binread(io, count)
    end)
    |> case do
      {:ok, bin} when is_binary(bin) -> {:ok, bin}
      {:ok, _} -> {:error, :eof}
      {:error, reason} -> {:error, reason}
    end
  end

  defp compute_file_sha256(path) do
    path
    |> File.stream!(@push_apk_chunk_bytes, [:raw, :binary])
    |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, acc ->
      :crypto.hash_update(acc, chunk)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp stream_apk_file(relay_pid, stream_id, %{path: path, name: name, size: size, sha256: sha256}) do
    header = Jason.encode!(%{"name" => name, "size" => size, "sha256" => sha256}) <> "\n"
    _ = RelayClient.send_binary(relay_pid, Frame.encode_stream_data(stream_id, header))

    path
    |> File.stream!(@push_apk_chunk_bytes, [:raw, :binary])
    |> Enum.with_index(1)
    |> Enum.each(fn {chunk, idx} ->
      _ = RelayClient.send_binary(relay_pid, Frame.encode_stream_data(stream_id, chunk))
      if rem(idx, 8) == 0, do: Process.sleep(2)
    end)

    _ = RelayClient.send_binary(relay_pid, Frame.encode_stream_half_close(stream_id))
  rescue
    e ->
      Logger.warning("[cli-daemon] push-apk stream failed: #{Exception.message(e)}")
      _ = RelayClient.send_binary(relay_pid, Frame.encode_stream_close(stream_id))
  end

  defp handle_stream_data(host_id, stream_id, chunk, state) do
    with sess when not is_nil(sess) <- Map.get(state.sessions, host_id),
         entry when not is_nil(entry) <- Map.get(sess.streams, stream_id) do
      next = entry.acc <> chunk

      case :binary.split(next, "\n") do
        [line, _rest] when byte_size(line) > 0 ->
          reply_stream_line(host_id, stream_id, String.trim(line), state)

        _ ->
          updated_entry = %{entry | acc: next}
          updated_sess = %{sess | streams: Map.put(sess.streams, stream_id, updated_entry)}
          put_in(state.sessions[host_id], updated_sess)
      end
    else
      _ -> state
    end
  end

  defp finish_stream(host_id, stream_id, state) do
    with sess when not is_nil(sess) <- Map.get(state.sessions, host_id),
         entry when not is_nil(entry) <- Map.get(sess.streams, stream_id) do
      trimmed = String.trim(entry.acc)

      if trimmed != "" do
        reply_stream_line(host_id, stream_id, trimmed, state)
      else
        fail_stream(host_id, stream_id, "empty response from phone", state)
      end
    else
      _ -> state
    end
  end

  defp reply_stream_line(host_id, stream_id, line, state) do
    sess = Map.fetch!(state.sessions, host_id)
    {entry, remaining_streams} = Map.pop(sess.streams, stream_id)

    if entry do
      Process.cancel_timer(entry.timer)

      reply =
        case Jason.decode(line) do
          {:ok, map} when is_map(map) -> Map.put(map, "_host_id", host_id)
          _ -> %{"ok" => false, "error" => "invalid JSON response from phone"}
        end

      GenServer.reply(entry.from, reply)
    end

    put_in(state.sessions[host_id], %{sess | streams: remaining_streams})
  end

  defp fail_stream(host_id, stream_id, reason, state) do
    case Map.get(state.sessions, host_id) do
      nil ->
        state

      sess ->
        {entry, remaining_streams} = Map.pop(sess.streams, stream_id)

        if entry do
          Process.cancel_timer(entry.timer)
          GenServer.reply(entry.from, %{"ok" => false, "error" => reason})
        end

        put_in(state.sessions[host_id], %{sess | streams: remaining_streams})
    end
  end

  defp fail_host_session(host_id, msg, state) do
    {sess, sessions} = Map.pop(state.sessions, host_id)

    if sess do
      fail_all_session_waiters(sess, msg)
      RelayClient.close(sess.pid)
      %{state | sessions: sessions, pid_to_host: Map.delete(state.pid_to_host, sess.pid)}
    else
      state
    end
  end

  defp fail_all_session_waiters(sess, msg) do
    Enum.each(sess.pending, fn item ->
      Process.cancel_timer(item.timer)
      GenServer.reply(item.from, %{"ok" => false, "error" => msg})
    end)

    Enum.each(sess.streams, fn {_id, entry} ->
      Process.cancel_timer(entry.timer)
      GenServer.reply(entry.from, %{"ok" => false, "error" => msg})
    end)
  end

  defp first_phone_host(hosts) do
    case Enum.find(hosts, fn h -> String.starts_with?(h["hostId"] || "", "diag-") end) do
      %{"hostId" => id} -> id
      _ -> nil
    end
  end

  # --- Unix Socket Plumbing ---

  defp prepare_socket_dir(socket_path) do
    dir = Path.dirname(socket_path)

    with :ok <- File.mkdir_p(dir) do
      _ = File.chmod(dir, 0o700)
      _ = File.rm(socket_path)
      :ok
    end
  end

  defp listen_unix(socket_path) do
    opts = [
      :binary,
      {:ifaddr, {:local, String.to_charlist(socket_path)}},
      {:active, false},
      {:packet, :line},
      {:packet_size, @max_socket_line_bytes},
      {:buffer, @max_socket_line_bytes},
      {:reuseaddr, true}
    ]

    with {:ok, sock} <- :gen_tcp.listen(0, opts) do
      _ = File.chmod(socket_path, 0o600)
      {:ok, sock}
    end
  end

  defp start_observer_client(conn, reconnect?) do
    RelayClient.start_link(
      owner: self(),
      relay_url: conn.relay_url,
      discovery_url: conn.discovery_url,
      discovery_token: conn.discovery_token,
      secret: conn.secret,
      tls_pin: conn.tls_pin,
      hello: %{
        "t" => "hello",
        "role" => "client",
        "hostId" => "",
        "name" => "TermBridge CLI Observer",
        "wantsHosts" => true,
        "wantsTopology" => false,
        "clientInstanceId" => Auth.random_uuid()
      },
      reconnect: reconnect?
    )
  end

  defp accept_loop(listen_sock, daemon) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, client_sock} ->
        spawn(fn -> handle_client_socket(client_sock, daemon) end)
        accept_loop(listen_sock, daemon)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        Process.sleep(50)
        accept_loop(listen_sock, daemon)
    end
  end

  defp handle_client_socket(sock, daemon) do
    reply =
      with {:ok, line} <- :gen_tcp.recv(sock, 0, 5_000),
           {:ok, req} when is_map(req) <- Jason.decode(String.trim(line)) do
        try do
          call_timeout =
            if req["cmd"] == "push_apk" do
              @push_apk_timeout_ms + 5_000
            else
              @default_call_timeout_ms + 2_000
            end

          GenServer.call(daemon, {:rpc, req}, call_timeout)
        catch
          :exit, reason -> %{"ok" => false, "error" => "cli daemon call failed: #{inspect(reason)}"}
        end
      else
        {:error, reason} -> %{"ok" => false, "error" => "bad request: #{inspect(reason)}"}
        _ -> %{"ok" => false, "error" => "invalid JSON object"}
      end

    _ = :gen_tcp.send(sock, Jason.encode!(reply) <> "\n")
    :gen_tcp.close(sock)
  end
end
