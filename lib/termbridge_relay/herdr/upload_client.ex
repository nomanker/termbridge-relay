defmodule TermbridgeRelay.Herdr.UploadClient do
  @moduledoc """
  One-shot client that uploads a local image over the Relay `stream_open("upload")`
  tunnel to a remote Herdr Host and optionally injects the resulting remote file
  path into the remote Herdr's currently focused pane via `session.snapshot` +
  `pane.send_input`.

  Used by the macOS menu bar app's global `Cmd+Option+V` hotkey and `tb-upload` CLI.
  """

  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Transport.RelayClient

  @chunk_size 65_536
  @default_timeout_ms 15_000

  @doc """
  CLI entrypoint invoked by `rel/overlays/bin/tb-upload` via `termbridge_relay eval`.
  """
  def cli do
    _ = :io.setopts(:standard_io, encoding: :unicode)
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:jason)
    {:ok, _} = Application.ensure_all_started(:msgpax)

    opts = [
      relay_url: System.get_env("RELAY_URL") || "",
      discovery_url: System.get_env("TB_DISCOVERY_URL") || "",
      discovery_token: System.get_env("TB_DISCOVERY_TOKEN") || "",
      secret: System.get_env("TB_SECRET") || "",
      tls_pin: System.get_env("TB_TLS_PIN") || "",
      host_id: System.get_env("TB_TARGET_HOST") || "",
      file_path: System.get_env("TB_UPLOAD_FILE") || "",
      paste: System.get_env("TB_UPLOAD_PASTE") != "0"
    ]

    case upload_and_paste(opts) do
      {:ok, info} ->
        IO.puts(
          Jason.encode!(%{
            "ok" => true,
            "path" => info.path,
            "pane_id" => info.pane_id,
            "pasted" => info.pasted
          })
        )

      {:error, reason} ->
        IO.puts(Jason.encode!(%{"ok" => false, "error" => to_string(reason)}))
        System.halt(1)
    end
  end

  @spec upload_and_paste(keyword()) :: {:ok, map()} | {:error, String.t()}
  def upload_and_paste(opts) do
    relay_url = Keyword.get(opts, :relay_url, "")
    discovery_url = Keyword.get(opts, :discovery_url, "")
    discovery_token = Keyword.get(opts, :discovery_token, "")
    secret = Keyword.get(opts, :secret, "")
    tls_pin = Keyword.get(opts, :tls_pin, "")
    host_id = Keyword.fetch!(opts, :host_id)
    file_path = Keyword.fetch!(opts, :file_path)
    paste? = Keyword.get(opts, :paste, true)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with :ok <- validate_required(relay_url, discovery_url, host_id, file_path),
         {:ok, file_bytes} <- read_file(file_path),
         {:ok, relay_pid} <-
           RelayClient.start_link(
             owner: self(),
             relay_url: relay_url,
             discovery_url: discovery_url,
             discovery_token: discovery_token,
             secret: secret,
             tls_pin: tls_pin,
             hello: %{
               "t" => "hello",
               "role" => "client",
               "hostId" => host_id,
               "name" => "TermBridge Upload",
               "wantsHosts" => true,
               "wantsTopology" => false,
               "clientInstanceId" => Auth.random_uuid()
             },
             reconnect: false
           ) do
      try do
        with :ok <- await_ready(relay_pid, timeout_ms),
             {:ok, remote_path} <-
               upload_bytes(relay_pid, 1, Path.basename(file_path), file_bytes, timeout_ms) do
          if paste? do
            case paste_into_focused_pane(relay_pid, remote_path, timeout_ms) do
              {:ok, pane_id} ->
                {:ok, %{path: remote_path, pane_id: pane_id, pasted: true}}

              {:error, _paste_err} ->
                {:ok, %{path: remote_path, pane_id: nil, pasted: false}}
            end
          else
            {:ok, %{path: remote_path, pane_id: nil, pasted: false}}
          end
        end
      after
        RelayClient.close(relay_pid)
      end
    end
  end

  defp validate_required(relay_url, discovery_url, host_id, file_path) do
    cond do
      relay_url == "" and discovery_url == "" -> {:error, "missing relay URL"}
      host_id == "" -> {:error, "missing target hostId"}
      file_path == "" -> {:error, "missing file path"}
      true -> :ok
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, <<>>} -> {:error, "image file is empty"}
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, "cannot read file: #{inspect(reason)}"}
    end
  end

  defp await_ready(relay_pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    with :ok <- await_connected(relay_pid, deadline) do
      await_host_list_ack(relay_pid, deadline)
    end
  end

  defp await_connected(relay_pid, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_connected, ^relay_pid} ->
        :ok

      {:relay_disconnected, ^relay_pid, reason} ->
        {:error, "relay disconnected: #{inspect(reason)}"}
    after
      remaining ->
        {:error, "timed out connecting to relay"}
    end
  end

  defp await_host_list_ack(relay_pid, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_frame, ^relay_pid, raw} ->
        case Frame.decode_frame(raw) do
          {:ok, {:control, %{"t" => "host_list_result"}}} ->
            :ok

          {:ok, {:control, %{"t" => "error", "message" => msg}}} ->
            {:error, msg}

          _ ->
            await_host_list_ack(relay_pid, deadline)
        end

      {:relay_disconnected, ^relay_pid, reason} ->
        {:error, "relay closed during handshake: #{inspect(reason)}"}
    after
      remaining ->
        {:error, "timed out waiting for host handshake"}
    end
  end

  defp upload_bytes(relay_pid, stream_id, filename, bytes, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    RelayClient.send_binary(relay_pid, Frame.encode_stream_open(stream_id, "upload"))

    with :ok <- await_stream_open_ok(relay_pid, stream_id, deadline) do
      header = Jason.encode!(%{"name" => filename}) <> "\n"
      RelayClient.send_binary(relay_pid, Frame.encode_stream_data(stream_id, header))
      send_chunks(relay_pid, stream_id, bytes)
      RelayClient.send_binary(relay_pid, Frame.encode_stream_half_close(stream_id))

      with {:ok, line} <- await_stream_ndjson(relay_pid, stream_id, deadline),
           {:ok, decoded} <- Jason.decode(line) do
        if decoded["ok"] == true and is_binary(decoded["path"]) and decoded["path"] != "" do
          {:ok, decoded["path"]}
        else
          {:error, decoded["error"] || "remote host rejected upload"}
        end
      end
    end
  end

  defp paste_into_focused_pane(relay_pid, remote_path, timeout_ms) do
    with {:ok, snap_resp} <- herdr_rpc(relay_pid, 2, "session.snapshot", %{}, timeout_ms),
         {:ok, pane_id} <- extract_focused_pane_id(snap_resp),
         {:ok, _} <-
           herdr_rpc(
             relay_pid,
             3,
             "pane.send_input",
             %{"pane_id" => pane_id, "text" => remote_path <> " "},
             timeout_ms
           ) do
      {:ok, pane_id}
    end
  end

  defp extract_focused_pane_id(%{"result" => %{"snapshot" => snapshot}}) when is_map(snapshot) do
    focused =
      snapshot["focused_pane_id"] ||
        snapshot
        |> Map.get("panes", [])
        |> Enum.find_value(fn
          %{"focused" => true, "pane_id" => pid} when is_binary(pid) -> pid
          _ -> nil
        end) ||
        case Map.get(snapshot, "panes", []) do
          [%{"pane_id" => pid} | _] when is_binary(pid) -> pid
          _ -> nil
        end

    if is_binary(focused) and focused != "" do
      {:ok, focused}
    else
      {:error, "no active Herdr pane found"}
    end
  end

  defp extract_focused_pane_id(_), do: {:error, "invalid snapshot response"}

  defp herdr_rpc(relay_pid, stream_id, method, params, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    RelayClient.send_binary(relay_pid, Frame.encode_stream_open(stream_id, "herdr"))

    with :ok <- await_stream_open_ok(relay_pid, stream_id, deadline) do
      req = Jason.encode!(%{"id" => "u#{stream_id}", "method" => method, "params" => params}) <> "\n"
      RelayClient.send_binary(relay_pid, Frame.encode_stream_data(stream_id, req))
      RelayClient.send_binary(relay_pid, Frame.encode_stream_half_close(stream_id))

      with {:ok, line} <- await_stream_ndjson(relay_pid, stream_id, deadline),
           {:ok, decoded} <- Jason.decode(line) do
        if decoded["ok"] == false or is_map(decoded["error"]) do
          {:error, get_in(decoded, ["error", "message"]) || "herdr RPC failed"}
        else
          {:ok, decoded}
        end
      end
    end
  end

  defp send_chunks(_relay_pid, _stream_id, <<>>), do: :ok

  defp send_chunks(relay_pid, stream_id, bytes) when byte_size(bytes) <= @chunk_size do
    RelayClient.send_binary(relay_pid, Frame.encode_stream_data(stream_id, bytes))
    :ok
  end

  defp send_chunks(relay_pid, stream_id, <<chunk::binary-size(@chunk_size), rest::binary>>) do
    RelayClient.send_binary(relay_pid, Frame.encode_stream_data(stream_id, chunk))
    send_chunks(relay_pid, stream_id, rest)
  end

  defp await_stream_open_ok(relay_pid, stream_id, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_frame, ^relay_pid, raw} ->
        case Frame.decode_frame(raw) do
          {:ok, {:stream_open_ok, ^stream_id}} ->
            :ok

          {:ok, {:stream_error, ^stream_id, reason}} ->
            {:error, reason}

          _ ->
            await_stream_open_ok(relay_pid, stream_id, deadline)
        end

      {:relay_disconnected, ^relay_pid, reason} ->
        {:error, "relay disconnected: #{inspect(reason)}"}
    after
      remaining ->
        {:error, "timed out opening stream"}
    end
  end

  defp await_stream_ndjson(relay_pid, stream_id, deadline, acc \\ <<>>) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:relay_frame, ^relay_pid, raw} ->
        case Frame.decode_frame(raw) do
          {:ok, {:stream_data, ^stream_id, chunk}} ->
            next = acc <> chunk

            case :binary.split(next, "\n") do
              [line, _rest] when byte_size(line) > 0 ->
                RelayClient.send_binary(relay_pid, Frame.encode_stream_close(stream_id))
                {:ok, String.trim(line)}

              _ ->
                await_stream_ndjson(relay_pid, stream_id, deadline, next)
            end

          {:ok, {:stream_half_close, ^stream_id}} ->
            finish_ndjson(acc)

          {:ok, {:stream_close, ^stream_id}} ->
            finish_ndjson(acc)

          {:ok, {:stream_error, ^stream_id, reason}} ->
            {:error, reason}

          _ ->
            await_stream_ndjson(relay_pid, stream_id, deadline, acc)
        end

      {:relay_disconnected, ^relay_pid, reason} ->
        {:error, "relay disconnected: #{inspect(reason)}"}
    after
      remaining ->
        {:error, "timed out waiting for response"}
    end
  end

  defp finish_ndjson(acc) do
    trimmed = String.trim(acc)

    if trimmed != "" do
      {:ok, trimmed |> String.split("\n") |> List.first()}
    else
      {:error, "empty response from host"}
    end
  end
end
