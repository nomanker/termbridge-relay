defmodule TermbridgeRelay.Herdr.HostBridge do
  @moduledoc """
  Elixir Host daemon that connects outbound to a Termbridge Relay and exposes
  the local Herdr Unix Domain Socket (`~/.config/herdr/herdr.sock`) as a raw
  multiplexed byte-stream tunnel.

  Remote computers running `LocalProxy` can point native `herdr` directly at
  the tunneled socket via `HERDR_SOCKET_PATH`, getting the full native Herdr
  TUI across NAT without SSH port forwarding.
  """

  use GenServer
  require Logger

  alias TermbridgeRelay.AgentChat.Stream, as: AgentChatStream
  alias TermbridgeRelay.Herdr.DesktopStream
  alias TermbridgeRelay.Herdr.DownloadStream
  alias TermbridgeRelay.Herdr.FsStream
  alias TermbridgeRelay.Herdr.PaneWidthStream
  alias TermbridgeRelay.Herdr.SmartRpcStream
  alias TermbridgeRelay.Herdr.UnixStream
  alias TermbridgeRelay.Herdr.UploadStream
  alias TermbridgeRelay.Herdr.VncJpegStream
  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Redaction
  alias TermbridgeRelay.Settings
  alias TermbridgeRelay.Transport.RelayClient

  @unix_connect_timeout_ms 5_000
  @vnc_connect_timeout_ms 4_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec status(pid()) :: map()
  def status(pid) when is_pid(pid) do
    GenServer.call(pid, :status)
  end

  @impl true
  def init(opts) do
    PaneWidthStream.ensure_table()
    relay_url = Settings.resolve_relay_url(opts)
    secret = Settings.resolve_secret(opts)
    tls_pin = Settings.resolve_tls_pin(opts)
    discovery_url = Settings.resolve_discovery_url(opts)
    discovery_token = Settings.resolve_discovery_token(opts)
    host_id = Settings.resolve_host_id(opts)
    host_name = Settings.resolve_host_name(opts)
    herdr_socket = Settings.resolve_herdr_socket(opts)
    herdr_client_socket = derive_client_socket(herdr_socket)
    vnc_port = Keyword.get(opts, :vnc_port, 5900)
    ssh_port = Keyword.get(opts, :ssh_port, 22)
    reconnect? = Keyword.get(opts, :reconnect, true)
    notify = Keyword.get(opts, :notify)

    hello = %{
      "t" => "hello",
      "role" => "host",
      "hostId" => host_id,
      "name" => host_name,
      "wantsTopology" => false,
      "replaceExisting" => Keyword.get(opts, :replace_existing, true),
      "hostInstanceId" => Auth.random_uuid()
    }

    {:ok, relay_pid} =
      RelayClient.start_link(
        relay_url: relay_url,
        discovery_url: discovery_url,
        discovery_token: discovery_token,
        secret: secret,
        tls_pin: tls_pin,
        hello: hello,
        owner: self(),
        reconnect: reconnect?
      )

    {:ok,
     %{
       relay_url: relay_url,
       host_id: host_id,
       host_name: host_name,
       herdr_socket: herdr_socket,
       herdr_client_socket: herdr_client_socket,
       vnc_port: vnc_port,
       ssh_port: ssh_port,
       relay_pid: relay_pid,
       connected: false,
       notify: notify,
       streams: %{},
       monitors: %{},
       desktop_stream_key: nil
     }}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       connected: state.connected,
       host_id: state.host_id,
       host_name: state.host_name,
       relay_url: state.relay_url,
       herdr_socket: state.herdr_socket,
       active_streams: map_size(state.streams)
     }, state}
  end

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, &Redaction.redact_state/1)
  end

  @impl true
  def handle_info({:relay_connected, pid}, %{relay_pid: pid} = state) do
    Logger.info(
      "[herdr-host] online as #{state.host_id} (#{state.host_name}) -> #{Redaction.redact_url(state.relay_url)} (socket=#{state.herdr_socket})"
    )

    if state.notify, do: send(state.notify, {:herdr_host_ready, self(), state.host_id})
    {:noreply, %{state | connected: true}}
  end

  def handle_info({:relay_disconnected, pid, reason}, %{relay_pid: pid} = state) do
    Logger.warning("[herdr-host] relay disconnected: #{inspect(reason)}")
    state = close_all_streams(state)
    {:noreply, %{state | connected: false}}
  end

  def handle_info({:relay_frame, pid, envelope}, %{relay_pid: pid} = state) do
    case Frame.decode_envelope(envelope) do
      {:ok, 0, _control_plane} ->
        {:noreply, state}

      {:ok, client_id, raw_frame} ->
        {:noreply, handle_client_frame(client_id, raw_frame, state)}

      {:error, _reason} ->
        {:noreply, state}
    end
  end

  def handle_info({:unix_data, {client_id, stream_id}, data}, state) do
    if Map.has_key?(state.streams, {client_id, stream_id}) do
      frame = Frame.encode_envelope(client_id, Frame.encode_stream_data(stream_id, data))
      RelayClient.send_binary(state.relay_pid, frame)
    end

    {:noreply, state}
  end

  def handle_info({:unix_eof, {client_id, stream_id} = key}, state) do
    if Map.has_key?(state.streams, key) do
      frame = Frame.encode_envelope(client_id, Frame.encode_stream_half_close(stream_id))
      RelayClient.send_binary(state.relay_pid, frame)
    end

    {:noreply, state}
  end

  def handle_info({:unix_closed, {client_id, stream_id} = key, from_pid}, state) do
    case Map.get(state.streams, key) do
      ^from_pid ->
        streams = Map.delete(state.streams, key)
        desktop_key = if state.desktop_stream_key == key, do: nil, else: state.desktop_stream_key
        frame = Frame.encode_envelope(client_id, Frame.encode_stream_close(stream_id))
        RelayClient.send_binary(state.relay_pid, frame)
        {:noreply, %{state | streams: streams, desktop_stream_key: desktop_key}}

      _ ->
        # Stale close notification from a replaced worker; never evict the new live worker!
        {:noreply, state}
    end
  end

  def handle_info({:unix_closed, {client_id, stream_id} = key}, state) do
    case Map.pop(state.streams, key) do
      {nil, _} ->
        {:noreply, state}

      {_worker_pid, streams} ->
        desktop_key = if state.desktop_stream_key == key, do: nil, else: state.desktop_stream_key
        frame = Frame.encode_envelope(client_id, Frame.encode_stream_close(stream_id))
        RelayClient.send_binary(state.relay_pid, frame)
        {:noreply, %{state | streams: streams, desktop_stream_key: desktop_key}}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {{client_id, stream_id} = key, monitors} ->
        state = %{state | monitors: monitors}

        case Map.get(state.streams, key) do
          ^pid ->
            streams = Map.delete(state.streams, key)
            desktop_key = if state.desktop_stream_key == key, do: nil, else: state.desktop_stream_key

            if reason != :normal do
              frame = Frame.encode_envelope(client_id, Frame.encode_stream_close(stream_id))
              RelayClient.send_binary(state.relay_pid, frame)
            end

            {:noreply, %{state | streams: streams, desktop_stream_key: desktop_key}}

          _ ->
            # Old worker exited after key was already replaced by a new worker.
            {:noreply, state}
        end
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = close_all_streams(state)
    if state.relay_pid, do: RelayClient.close(state.relay_pid)
    :ok
  end

  # --- Client Frame Handling ---

  defp handle_client_frame(client_id, raw_frame, state) do
    case Frame.decode_frame(raw_frame) do
      {:ok, {:stream_open, stream_id, "herdr"}} ->
        open_unix_stream(client_id, stream_id, state.herdr_socket, state)

      {:ok, {:stream_open, stream_id, "herdr-smart"}} ->
        open_smart_rpc_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "pane-width"}} ->
        open_pane_width_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "agent-chat"}} ->
        open_agent_chat_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "vnc"}} ->
        open_vnc_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "desktop"}} ->
        open_desktop_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "ssh"}} ->
        open_ssh_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "herdr-client"}} ->
        open_unix_stream(client_id, stream_id, state.herdr_client_socket, state)

      {:ok, {:stream_open, stream_id, "upload"}} ->
        open_upload_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "download"}} ->
        open_download_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "fs"}} ->
        open_fs_stream(client_id, stream_id, state)

      {:ok, {:stream_open, stream_id, "dev:" <> port}} ->
        open_dev_stream(client_id, stream_id, port, {127, 0, 0, 1}, state)

      {:ok, {:stream_open, stream_id, "dev6:" <> port}} ->
        open_dev_stream(client_id, stream_id, port, {0, 0, 0, 0, 0, 0, 0, 1}, state)

      {:ok, {:stream_open, stream_id, other}} ->
        send_stream_error(state, client_id, stream_id, "unsupported tunnel target: #{other}")
        state

      {:ok, {:stream_data, stream_id, data}} ->
        case Map.get(state.streams, {client_id, stream_id}) do
          nil ->
            state

          worker_pid ->
            UnixStream.write(worker_pid, data)
            state
        end

      {:ok, {:stream_half_close, stream_id}} ->
        case Map.get(state.streams, {client_id, stream_id}) do
          nil -> :ok
          worker_pid -> UnixStream.half_close(worker_pid)
        end

        state

      {:ok, {:stream_close, stream_id}} ->
        close_stream(state, {client_id, stream_id})

      {:ok, {:control, %{"t" => "client_disconnect"}}} ->
        close_client_streams(state, client_id)

      {:ok, {:control, %{"t" => "client_connect"}}} ->
        state

      {:ok, {:control, %{"t" => "session_list"}}} ->
        # Graceful no-op response if a standard Termbridge UI client queries sessions.
        reply =
          Frame.encode_envelope(
            client_id,
            Frame.encode_control(%{"t" => "session_list_result", "sessions" => []})
          )

        RelayClient.send_binary(state.relay_pid, reply)
        state

      _ ->
        state
    end
  end

  defp open_unix_stream(client_id, stream_id, target_path, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)
    socket_path = String.to_charlist(target_path)

    case :gen_tcp.connect(
           {:local, socket_path},
           0,
           [:binary, active: false, exit_on_close: false],
           @unix_connect_timeout_ms
         ) do
      {:ok, socket} ->
        {:ok, worker_pid} =
          UnixStream.start_link(socket: socket, owner: self(), stream_key: key)

        :ok = :gen_tcp.controlling_process(socket, worker_pid)
        UnixStream.activate(worker_pid)
        ref = Process.monitor(worker_pid)

        ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
        RelayClient.send_binary(state.relay_pid, ack)

        %{
          state
          | streams: Map.put(state.streams, key, worker_pid),
            monitors: Map.put(state.monitors, ref, key)
        }

      {:error, reason} ->
        send_stream_error(
          state,
          client_id,
          stream_id,
          "cannot connect to Herdr socket #{target_path}: #{inspect(reason)}"
        )

        state
    end
  end

  defp open_smart_rpc_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    {:ok, worker_pid} =
      SmartRpcStream.start_link(
        owner: self(),
        stream_key: key,
        herdr_socket: state.herdr_socket
      )

    ref = Process.monitor(worker_pid)
    ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
    RelayClient.send_binary(state.relay_pid, ack)

    %{
      state
      | streams: Map.put(state.streams, key, worker_pid),
        monitors: Map.put(state.monitors, ref, key)
    }
  end

  defp open_pane_width_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    {:ok, worker_pid} =
      PaneWidthStream.start_link(
        owner: self(),
        stream_key: key,
        herdr_socket: state.herdr_socket
      )

    ref = Process.monitor(worker_pid)
    ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
    RelayClient.send_binary(state.relay_pid, ack)

    %{
      state
      | streams: Map.put(state.streams, key, worker_pid),
        monitors: Map.put(state.monitors, ref, key)
    }
  end

  defp open_agent_chat_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    {:ok, worker_pid} =
      AgentChatStream.start_link(
        owner: self(),
        stream_key: key,
        herdr_socket: state.herdr_socket
      )

    ref = Process.monitor(worker_pid)
    ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
    RelayClient.send_binary(state.relay_pid, ack)

    %{
      state
      | streams: Map.put(state.streams, key, worker_pid),
        monitors: Map.put(state.monitors, ref, key)
    }
  end

  # Dev previews expose only loopback TCP, never arbitrary destinations. The relay
  # transports the existing opaque stream frames; no public HTTP port is opened.
  defp open_dev_stream(client_id, stream_id, raw_port, address, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    with true <- String.match?(raw_port, ~r/^[0-9]{1,5}$/),
         {port, ""} when port in 1..65_535 <- Integer.parse(raw_port),
         true <- map_size(state.streams) < 128 do
      opts = [:binary, active: false, nodelay: true, exit_on_close: false]
      opts = if tuple_size(address) == 8, do: [:inet6 | opts], else: opts

      case connect_dev_loopback(address, port, opts) do
        {:ok, socket} ->
          {:ok, worker} = UnixStream.start_link(socket: socket, owner: self(), stream_key: key)
          :ok = :gen_tcp.controlling_process(socket, worker)
          UnixStream.activate(worker)
          ref = Process.monitor(worker)
          ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
          RelayClient.send_binary(state.relay_pid, ack)

          %{
            state
            | streams: Map.put(state.streams, key, worker),
              monitors: Map.put(state.monitors, ref, key)
          }

        {:error, reason} ->
          send_stream_error(
            state,
            client_id,
            stream_id,
            "电脑开发服务 localhost:#{port} 连接失败: #{inspect(reason)}"
          )

          state
      end
    else
      _ ->
        send_stream_error(
          state,
          client_id,
          stream_id,
          "invalid dev port or too many open streams"
        )

        state
    end
  end

  defp connect_dev_loopback(address, port, opts) do
    case :gen_tcp.connect(address, port, opts, 4_000) do
      {:error, :econnrefused} when address == {127, 0, 0, 1} ->
        # Node/Vite may resolve "localhost" to IPv6 and listen only on ::1.
        :gen_tcp.connect({0, 0, 0, 0, 0, 0, 0, 1}, port, [:inet6 | opts], 4_000)

      result ->
        result
    end
  end

  defp open_vnc_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    case :gen_tcp.connect(
           {127, 0, 0, 1},
           state.vnc_port,
           [:binary, active: false, nodelay: true, exit_on_close: false],
           @vnc_connect_timeout_ms
         ) do
      {:ok, socket} ->
        {:ok, worker_pid} =
          VncJpegStream.start(socket: socket, owner: self(), stream_key: key)

        :ok = :gen_tcp.controlling_process(socket, worker_pid)
        UnixStream.activate(worker_pid)
        ref = Process.monitor(worker_pid)

        ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
        RelayClient.send_binary(state.relay_pid, ack)

        %{
          state
          | streams: Map.put(state.streams, key, worker_pid),
            monitors: Map.put(state.monitors, ref, key)
        }

      {:error, :econnrefused} ->
        send_stream_error(
          state,
          client_id,
          stream_id,
          "Mac 屏幕共享未开启（127.0.0.1:#{state.vnc_port} 未监听）。请在 Mac「系统设置 → 通用 → 共享」中打开「屏幕共享」。"
        )

        state

      {:error, reason} ->
        send_stream_error(
          state,
          client_id,
          stream_id,
          "无法连接本机屏幕共享 (127.0.0.1:#{state.vnc_port}): #{inspect(reason)}"
        )

        state
    end
  end

  defp open_ssh_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)
    port = state.ssh_port

    case connect_dev_loopback({127, 0, 0, 1}, port, [:binary, active: false, nodelay: true, exit_on_close: false]) do
      {:ok, socket} ->
        {:ok, worker_pid} =
          UnixStream.start_link(socket: socket, owner: self(), stream_key: key)

        :ok = :gen_tcp.controlling_process(socket, worker_pid)
        UnixStream.activate(worker_pid)
        ref = Process.monitor(worker_pid)

        ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
        RelayClient.send_binary(state.relay_pid, ack)

        %{
          state
          | streams: Map.put(state.streams, key, worker_pid),
            monitors: Map.put(state.monitors, ref, key)
        }

      {:error, :econnrefused} ->
        send_stream_error(
          state,
          client_id,
          stream_id,
          "远端 Mac 未开启「远程登录 (SSH)」(127.0.0.1:#{port} 未监听)。请在远端 Mac「系统设置 → 通用 → 共享」中打开「远程登录」。"
        )

        state

      {:error, reason} ->
        send_stream_error(
          state,
          client_id,
          stream_id,
          "无法连接远端本机 SSH (127.0.0.1:#{port}): #{inspect(reason)}"
        )

        state
    end
  end

  defp open_desktop_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    # Always close any prior desktop capture stream (even from a stale previous client_id)
    # so only one ScreenCaptureKit + VideoToolbox DesktopStreamHelper runs on the Mac at a time.
    state =
      if state.desktop_stream_key != nil and state.desktop_stream_key != key do
        close_stream(state, state.desktop_stream_key)
      else
        state
      end

    state = close_stream(state, key)

    case DesktopStream.start(owner: self(), stream_key: key) do
      {:ok, worker_pid} ->
        ref = Process.monitor(worker_pid)
        ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
        RelayClient.send_binary(state.relay_pid, ack)

        %{
          state
          | streams: Map.put(state.streams, key, worker_pid),
            monitors: Map.put(state.monitors, ref, key),
            desktop_stream_key: key
        }

      {:error, :helper_not_found} ->
        send_stream_error(state, client_id, stream_id, "desktop h264 helper unavailable on this host")
        %{state | desktop_stream_key: nil}

      {:error, reason} ->
        send_stream_error(state, client_id, stream_id, "desktop stream start failed: #{inspect(reason)}")
        %{state | desktop_stream_key: nil}
    end
  end

  defp open_upload_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    {:ok, worker_pid} =
      UploadStream.start_link(owner: self(), stream_key: key)

    ref = Process.monitor(worker_pid)
    ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
    RelayClient.send_binary(state.relay_pid, ack)

    %{
      state
      | streams: Map.put(state.streams, key, worker_pid),
        monitors: Map.put(state.monitors, ref, key)
    }
  end

  defp open_download_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    {:ok, worker_pid} =
      DownloadStream.start_link(owner: self(), stream_key: key)

    ref = Process.monitor(worker_pid)
    ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
    RelayClient.send_binary(state.relay_pid, ack)

    %{
      state
      | streams: Map.put(state.streams, key, worker_pid),
        monitors: Map.put(state.monitors, ref, key)
    }
  end

  defp open_fs_stream(client_id, stream_id, state) do
    key = {client_id, stream_id}
    state = close_stream(state, key)

    {:ok, worker_pid} =
      FsStream.start_link(owner: self(), stream_key: key)

    ref = Process.monitor(worker_pid)
    ack = Frame.encode_envelope(client_id, Frame.encode_stream_open_ok(stream_id))
    RelayClient.send_binary(state.relay_pid, ack)

    %{
      state
      | streams: Map.put(state.streams, key, worker_pid),
        monitors: Map.put(state.monitors, ref, key)
    }
  end

  defp derive_client_socket(api_socket_path) do
    dir = Path.dirname(api_socket_path)
    base = Path.basename(api_socket_path)

    client_name =
      if String.ends_with?(base, ".sock") do
        String.replace_suffix(base, ".sock", "-client.sock")
      else
        "herdr-client.sock"
      end

    Path.join(dir, client_name)
  end

  defp send_stream_error(state, client_id, stream_id, message) do
    frame = Frame.encode_envelope(client_id, Frame.encode_stream_error(stream_id, message))
    RelayClient.send_binary(state.relay_pid, frame)
  end

  defp close_stream(state, key) do
    desktop_key = if state.desktop_stream_key == key, do: nil, else: state.desktop_stream_key

    case Map.pop(state.streams, key) do
      {nil, _} ->
        %{state | desktop_stream_key: desktop_key}

      {worker_pid, streams} ->
        UnixStream.close(worker_pid)
        %{state | streams: streams, desktop_stream_key: desktop_key}
    end
  end

  defp close_client_streams(state, client_id) do
    {to_close, keep} =
      Enum.split_with(state.streams, fn {{cid, _sid}, _pid} -> cid == client_id end)

    Enum.each(to_close, fn {_key, pid} -> UnixStream.close(pid) end)

    desktop_key =
      case state.desktop_stream_key do
        {^client_id, _} -> nil
        other -> other
      end

    %{state | streams: Map.new(keep), desktop_stream_key: desktop_key}
  end

  defp close_all_streams(state) do
    Enum.each(state.streams, fn {_key, pid} -> UnixStream.close(pid) end)
    %{state | streams: %{}, monitors: %{}, desktop_stream_key: nil}
  end
end
