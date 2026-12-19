defmodule TermbridgeRelay.Herdr.DesktopStream do
  @moduledoc """
  Hardware H.264 real-time remote desktop stream worker (`stream_open("desktop")`).

  Spawns the bundled macOS `DesktopStreamHelper` (ScreenCaptureKit + VideoToolbox
  hardware H.264 encoder + CGEvent mouse/keyboard injector) over an Erlang Port
  with `{:packet, 4}` binary framing and bridges framed packets cleanly over the
  Relay stream to mobile clients.
  """

  use GenServer
  require Logger

  @chunk_size 65_536
  @max_upstream_packet_bytes 4 * 1024 * 1024

  def start(opts) do
    GenServer.start(__MODULE__, opts)
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Locates the bundled `DesktopStreamHelper` executable, or returns `nil` if unavailable.
  """
  @spec find_helper_binary() :: String.t() | nil
  def find_helper_binary do
    candidates =
      [
        System.get_env("TB_DESKTOP_STREAM_HELPER"),
        release_sibling_helper(),
        Path.expand("macos/.build/release/DesktopStreamHelper", File.cwd!())
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    Enum.find(candidates, fn path ->
      File.regular?(path) and executable?(path)
    end)
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    helper_path = Keyword.get_lazy(opts, :helper_path, &find_helper_binary/0)

    if is_binary(helper_path) and helper_path != "" do
      try do
        port =
          Port.open({:spawn_executable, helper_path}, [
            :binary,
            :exit_status,
            {:packet, 4}
          ])

        Logger.info("[desktop-h264] started stream #{inspect(stream_key)} via #{Path.basename(helper_path)}")

        {:ok,
         %{
           owner: owner,
           stream_key: stream_key,
           port: port,
           in_buf: <<>>,
           frames_sent: 0,
           bytes_sent: 0
         }}
      rescue
        err ->
          {:stop, {:helper_spawn_failed, err}}
      end
    else
      {:stop, :helper_not_found}
    end
  end

  @impl true
  def handle_cast({:write, data}, %{port: port} = state)
      when is_binary(data) and is_port(port) do
    case drain_upstream_packets(state.in_buf <> data, port) do
      {:ok, rest} ->
        {:noreply, %{state | in_buf: rest}}

      {:error, reason} ->
        Logger.warning("[desktop-h264] invalid upstream packet: #{inspect(reason)}")
        {:stop, :normal, state}
    end
  end

  def handle_cast({:write, _data}, state), do: {:noreply, state}

  def handle_cast(:half_close, state) do
    {:stop, :normal, state}
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  def handle_cast(:activate, state), do: {:noreply, state}

  @impl true
  def handle_info({port, {:data, packet}}, %{port: port} = state) when is_binary(packet) do
    framed = <<byte_size(packet)::32-big, packet::binary>>
    emit_chunks(state.owner, state.stream_key, framed)
    {:noreply, %{state | frames_sent: state.frames_sent + 1, bytes_sent: state.bytes_sent + byte_size(framed)}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.info("[desktop-h264] helper exited status=#{status} frames=#{state.frames_sent}")
    send(state.owner, {:unix_eof, state.stream_key})
    {:stop, :normal, %{state | port: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_port(state.port) do
      os_pid =
        try do
          case Port.info(state.port, :os_pid) do
            {:os_pid, pid} when is_integer(pid) -> pid
            _ -> nil
          end
        catch
          _, _ -> nil
        end

      try do
        Port.close(state.port)
      catch
        _, _ -> :ok
      end

      if is_integer(os_pid) do
        # Give DesktopStreamHelper a brief moment to exit cleanly on stdin EOF,
        # then SIGTERM and finally SIGKILL if still lingering so zombies can never pile up.
        Task.start(fn ->
          pid_str = Integer.to_string(os_pid)
          Process.sleep(150)
          _ = System.cmd("kill", ["-TERM", pid_str], stderr_to_stdout: true)
          Process.sleep(600)
          _ = System.cmd("kill", ["-KILL", pid_str], stderr_to_stdout: true)
        end)
      end
    end

    send(state.owner, {:unix_closed, state.stream_key, self()})
    :ok
  end

  # --- Helpers ---

  @doc false
  def drain_upstream_packets(<<len::32-big, _rest::binary>>, _port)
      when len == 0 or len > @max_upstream_packet_bytes do
    {:error, {:invalid_length, len}}
  end

  def drain_upstream_packets(<<len::32-big, body::binary-size(len), rest::binary>>, port) do
    Port.command(port, body)
    drain_upstream_packets(rest, port)
  end

  def drain_upstream_packets(buf, _port), do: {:ok, buf}

  defp emit_chunks(owner, stream_key, data) when byte_size(data) <= @chunk_size do
    send(owner, {:unix_data, stream_key, data})
  end

  defp emit_chunks(owner, stream_key, <<chunk::binary-size(@chunk_size), rest::binary>>) do
    send(owner, {:unix_data, stream_key, chunk})
    emit_chunks(owner, stream_key, rest)
  end

  defp release_sibling_helper do
    case System.get_env("RELEASE_ROOT") do
      root when is_binary(root) and root != "" ->
        Path.expand("../../MacOS/DesktopStreamHelper", root)

      _ ->
        nil
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end
end
