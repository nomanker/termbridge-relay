defmodule TermbridgeRelay.Herdr.UnixStream do
  @moduledoc """
  Bridges a single local Unix Domain Socket (`:gen_tcp` `{:local, path}`) to
  a tunnel controller (`HostBridge` or `LocalProxy`), chunking outbound reads
  at 64 KiB and preserving TCP/Unix half-close (`SHUT_WR`) semantics so RPC
  commands like `herdr api snapshot` receive full responses after closing their
  write side.

  Reading (`active: :once`) and writing (a dedicated linked writer process) are
  decoupled so full-duplex bursts over small OS Unix socket buffers (8 KiB on
  macOS) never deadlock.
  """

  use GenServer

  @chunk_size 65_536

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec write(pid(), binary()) :: :ok
  def write(pid, data) when is_pid(pid) and is_binary(data) do
    GenServer.cast(pid, {:write, data})
  end

  @spec half_close(pid()) :: :ok
  def half_close(pid) when is_pid(pid) do
    GenServer.cast(pid, :half_close)
  end

  @spec close(pid()) :: :ok
  def close(pid) when is_pid(pid) do
    GenServer.cast(pid, :close)
  end

  @spec activate(pid()) :: :ok
  def activate(pid) when is_pid(pid) do
    GenServer.cast(pid, :activate)
  end

  @impl true
  def init(opts) do
    socket = Keyword.fetch!(opts, :socket)
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    reader_pid = self()

    writer = spawn_link(fn -> writer_loop(socket, reader_pid) end)

    {:ok,
     %{
       socket: socket,
       owner: owner,
       stream_key: stream_key,
       writer: writer,
       active: false,
       local_eof: false,
       remote_eof: false
     }}
  end

  @impl true
  def handle_cast(:activate, %{active: false} = state) do
    case :inet.setopts(state.socket, [{:exit_on_close, false}, {:active, :once}]) do
      :ok ->
        {:noreply, %{state | active: true}}

      {:error, _reason} ->
        send(state.owner, {:unix_closed, state.stream_key})
        {:stop, :normal, state}
    end
  end

  def handle_cast(:activate, state), do: {:noreply, state}

  def handle_cast({:write, data}, %{remote_eof: false} = state) do
    send(state.writer, {:write, data})
    {:noreply, state}
  end

  def handle_cast({:write, _data}, state), do: {:noreply, state}

  def handle_cast(:half_close, %{remote_eof: true} = state), do: {:noreply, state}

  def handle_cast(:half_close, state) do
    send(state.writer, :half_close)
    {:noreply, %{state | remote_eof: true}}
  end

  def handle_cast(:close, state) do
    send(state.writer, :stop)
    :gen_tcp.close(state.socket)
    {:stop, :normal, state}
  end

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    emit_chunks(state.owner, state.stream_key, data)

    case :inet.setopts(socket, active: :once) do
      :ok ->
        {:noreply, state}

      {:error, _reason} ->
        handle_local_eof(state)
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    handle_local_eof(state)
  end

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state) do
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  def handle_info(:writer_half_closed, state) do
    if state.local_eof do
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:writer_error, _reason}, state) do
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  @impl true
  def terminate(_reason, state) do
    send(state.writer, :stop)
    :gen_tcp.close(state.socket)
    :ok
  end

  defp handle_local_eof(%{local_eof: true} = state), do: {:noreply, state}

  defp handle_local_eof(state) do
    send(state.owner, {:unix_eof, state.stream_key})
    state = %{state | local_eof: true}

    if state.remote_eof do
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  defp writer_loop(socket, reader_pid) do
    receive do
      {:write, data} ->
        case :gen_tcp.send(socket, data) do
          :ok ->
            writer_loop(socket, reader_pid)

          {:error, reason} ->
            send(reader_pid, {:writer_error, reason})
        end

      :half_close ->
        _ = :gen_tcp.shutdown(socket, :write)
        send(reader_pid, :writer_half_closed)

      :stop ->
        :ok
    end
  end

  defp emit_chunks(owner, key, data) when byte_size(data) <= @chunk_size do
    send(owner, {:unix_data, key, data})
  end

  defp emit_chunks(owner, key, <<chunk::binary-size(@chunk_size), rest::binary>>) do
    send(owner, {:unix_data, key, chunk})
    emit_chunks(owner, key, rest)
  end
end
