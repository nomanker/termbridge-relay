defmodule TermbridgeRelay.Herdr.LocalProxy do
  @moduledoc """
  Local Unix Domain Socket proxy that tunnels BOTH native `herdr` sockets
  (`herdr.sock` for API/status and sibling `herdr-client.sock` for the
  interactive TUI) through a Termbridge Relay to a remote `HostBridge`.

  Usage on the client computer:
    1. Start `LocalProxy` listening at `/tmp/tb-herdr-xxx/herdr.sock`
       (automatically also creates `/tmp/tb-herdr-xxx/herdr-client.sock`)
    2. Run `HERDR_SOCKET_PATH=/tmp/tb-herdr-xxx/herdr.sock herdr`
  """

  use GenServer
  require Logger

  alias TermbridgeRelay.Herdr.UnixStream
  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Redaction
  alias TermbridgeRelay.Settings
  alias TermbridgeRelay.Transport.RelayClient

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec socket_path(pid()) :: String.t()
  def socket_path(pid) when is_pid(pid) do
    GenServer.call(pid, :socket_path)
  end

  @spec stop(pid()) :: :ok
  def stop(pid) when is_pid(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    relay_url = Settings.resolve_relay_url(opts)
    secret = Settings.resolve_secret(opts)
    tls_pin = Settings.resolve_tls_pin(opts)
    discovery_url = Settings.resolve_discovery_url(opts)
    discovery_token = Settings.resolve_discovery_token(opts)
    target_host_id = Keyword.get(opts, :host_id, "")
    listen_path = Keyword.get(opts, :socket_path) || default_listen_path(target_host_id)
    client_listen_path = derive_client_socket(listen_path)
    reconnect? = Keyword.get(opts, :reconnect, true)
    notify = Keyword.get(opts, :notify)

    _ = File.rm(listen_path)
    _ = File.rm(client_listen_path)
    File.mkdir_p!(Path.dirname(listen_path))

    with {:ok, api_listen_socket} <- listen_unix(listen_path),
         {:ok, client_listen_socket} <- listen_unix(client_listen_path) do
      hello = %{
        "t" => "hello",
        "role" => "client",
        "hostId" => target_host_id,
        "name" => Keyword.get(opts, :client_name, "Herdr Proxy"),
        "wantsHosts" => false,
        "wantsTopology" => false,
        "clientInstanceId" => Auth.random_uuid()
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

      proxy_pid = self()
      api_acceptor = spawn_link(fn -> accept_loop(api_listen_socket, proxy_pid, "herdr") end)

      client_acceptor =
        spawn_link(fn -> accept_loop(client_listen_socket, proxy_pid, "herdr-client") end)

      {:ok,
       %{
         relay_url: relay_url,
         target_host_id: target_host_id,
         listen_path: listen_path,
         client_listen_path: client_listen_path,
         api_listen_socket: api_listen_socket,
         client_listen_socket: client_listen_socket,
         api_acceptor: api_acceptor,
         client_acceptor: client_acceptor,
         relay_pid: relay_pid,
         connected: false,
         notify: notify,
         next_stream_id: 1,
         streams: %{},
         pending_acks: %{},
         monitors: %{}
       }}
    else
      {:error, reason} ->
        _ = File.rm(listen_path)
        _ = File.rm(client_listen_path)
        {:stop, {:listen_failed, listen_path, reason}}
    end
  end

  @impl true
  def handle_call(:socket_path, _from, state) do
    {:reply, state.listen_path, state}
  end

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, &Redaction.redact_state/1)
  end

  @impl true
  def handle_info({:relay_connected, pid}, %{relay_pid: pid} = state) do
    Logger.info(
      "[herdr-proxy] connected to #{Redaction.redact_url(state.relay_url)} (host=#{if state.target_host_id == "", do: "default", else: state.target_host_id}) -> local socket #{state.listen_path}"
    )

    if state.notify, do: send(state.notify, {:herdr_proxy_ready, self(), state.listen_path})
    {:noreply, %{state | connected: true}}
  end

  def handle_info({:relay_disconnected, pid, reason}, %{relay_pid: pid} = state) do
    Logger.warning("[herdr-proxy] relay disconnected: #{inspect(reason)}")
    if state.notify, do: send(state.notify, {:herdr_proxy_disconnected, self(), reason})
    state = close_all_streams(state)
    {:noreply, %{state | connected: false}}
  end

  def handle_info({:accepted_unix, _target, client_socket}, %{connected: false} = state) do
    :gen_tcp.close(client_socket)
    {:noreply, state}
  end

  def handle_info({:accepted_unix, target, client_socket}, state) do
    stream_id = state.next_stream_id

    {:ok, worker_pid} =
      UnixStream.start_link(socket: client_socket, owner: self(), stream_key: stream_id)

    case :gen_tcp.controlling_process(client_socket, worker_pid) do
      :ok ->
        RelayClient.send_binary(state.relay_pid, Frame.encode_stream_open(stream_id, target))
        UnixStream.activate(worker_pid)
        ref = Process.monitor(worker_pid)
        ack_timer = Process.send_after(self(), {:stream_open_timeout, stream_id}, 4_000)

        {:noreply,
         %{
           state
           | next_stream_id: stream_id + 1,
             streams: Map.put(state.streams, stream_id, worker_pid),
             pending_acks: Map.put(state.pending_acks, stream_id, ack_timer),
             monitors: Map.put(state.monitors, ref, stream_id)
         }}

      {:error, _reason} ->
        UnixStream.close(worker_pid)
        :gen_tcp.close(client_socket)
        {:noreply, state}
    end
  end

  def handle_info({:unix_data, stream_id, data}, state) do
    if Map.has_key?(state.streams, stream_id) do
      RelayClient.send_binary(state.relay_pid, Frame.encode_stream_data(stream_id, data))
    end

    {:noreply, state}
  end

  def handle_info({:unix_eof, stream_id}, state) do
    if Map.has_key?(state.streams, stream_id) do
      RelayClient.send_binary(state.relay_pid, Frame.encode_stream_half_close(stream_id))
    end

    {:noreply, state}
  end

  def handle_info({:unix_closed, stream_id}, state) do
    case Map.pop(state.streams, stream_id) do
      {nil, _} ->
        {:noreply, state}

      {_pid, streams} ->
        state = clear_pending_ack(state, stream_id)
        RelayClient.send_binary(state.relay_pid, Frame.encode_stream_close(stream_id))
        {:noreply, %{state | streams: streams}}
    end
  end

  def handle_info({:stream_open_timeout, stream_id}, state) do
    case Map.pop(state.pending_acks, stream_id) do
      {nil, _} ->
        {:noreply, state}

      {_timer, pending_acks} ->
        Logger.error(
          "[herdr-proxy] target host did not acknowledge Herdr tunnel (is it running TermBridge Herdr Host instead of legacy Node Host?)"
        )

        state = %{state | pending_acks: pending_acks}
        {:noreply, close_stream(state, stream_id)}
    end
  end

  def handle_info({:relay_frame, pid, raw_frame}, %{relay_pid: pid} = state) do
    case Frame.decode_frame(raw_frame) do
      {:ok, {:stream_open_ok, stream_id}} ->
        {:noreply, clear_pending_ack(state, stream_id)}

      {:ok, {:stream_data, stream_id, data}} ->
        state = clear_pending_ack(state, stream_id)

        case Map.get(state.streams, stream_id) do
          nil -> :ok
          worker_pid -> UnixStream.write(worker_pid, data)
        end

        {:noreply, state}

      {:ok, {:stream_half_close, stream_id}} ->
        case Map.get(state.streams, stream_id) do
          nil -> :ok
          worker_pid -> UnixStream.half_close(worker_pid)
        end

        {:noreply, state}

      {:ok, {:stream_close, stream_id}} ->
        {:noreply, close_stream(state, stream_id)}

      {:ok, {:stream_error, stream_id, message}} ->
        Logger.warning("[herdr-proxy] remote stream #{stream_id} error: #{message}")
        {:noreply, close_stream(state, stream_id)}

      {:ok, {:control, %{"t" => "error", "message" => message}}} ->
        Logger.error("[herdr-proxy] relay error: #{message}")
        if state.notify, do: send(state.notify, {:herdr_proxy_error, self(), message})
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {stream_id, monitors} ->
        state = %{state | monitors: monitors}

        case Map.pop(state.streams, stream_id) do
          {nil, _} ->
            {:noreply, state}

          {_pid, streams} ->
            state = clear_pending_ack(state, stream_id)

            if reason != :normal do
              RelayClient.send_binary(state.relay_pid, Frame.encode_stream_close(stream_id))
            end

            {:noreply, %{state | streams: streams}}
        end
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = close_all_streams(state)
    if state.relay_pid, do: RelayClient.close(state.relay_pid)
    if state.api_listen_socket, do: :gen_tcp.close(state.api_listen_socket)
    if state.client_listen_socket, do: :gen_tcp.close(state.client_listen_socket)
    _ = File.rm(state.listen_path)
    _ = File.rm(state.client_listen_path)
    :ok
  end

  defp listen_unix(path) do
    case :gen_tcp.listen(0, [
           :binary,
           {:ifaddr, {:local, String.to_charlist(path)}},
           {:active, false},
           {:exit_on_close, false},
           {:reuseaddr, true}
         ]) do
      {:ok, sock} ->
        _ = File.chmod(path, 0o600)
        {:ok, sock}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp accept_loop(listen_socket, proxy_pid, target) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, client_socket} ->
        case :gen_tcp.controlling_process(client_socket, proxy_pid) do
          :ok -> send(proxy_pid, {:accepted_unix, target, client_socket})
          {:error, _} -> :gen_tcp.close(client_socket)
        end

        accept_loop(listen_socket, proxy_pid, target)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        :ok
    end
  end

  defp clear_pending_ack(state, stream_id) do
    case Map.pop(state.pending_acks, stream_id) do
      {nil, _} ->
        state

      {timer, pending_acks} ->
        Process.cancel_timer(timer)
        %{state | pending_acks: pending_acks}
    end
  end

  defp close_stream(state, stream_id) do
    state = clear_pending_ack(state, stream_id)

    case Map.pop(state.streams, stream_id) do
      {nil, _} ->
        state

      {worker_pid, streams} ->
        UnixStream.close(worker_pid)
        %{state | streams: streams}
    end
  end

  defp close_all_streams(state) do
    Enum.each(state.pending_acks, fn {_sid, timer} -> Process.cancel_timer(timer) end)
    Enum.each(state.streams, fn {_sid, pid} -> UnixStream.close(pid) end)
    %{state | streams: %{}, pending_acks: %{}, monitors: %{}}
  end

  defp default_listen_path(host_id) do
    tag =
      host_id
      |> to_string()
      |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
      |> String.slice(0, 18)
      |> then(fn s -> if s == "", do: "default", else: s end)

    suffix = :crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)
    dir = "/tmp/tb-h-#{tag}-#{suffix}"
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    Path.join(dir, "herdr.sock")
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
end
