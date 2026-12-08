defmodule TermbridgeRelay.Herdr.DownloadStream do
  @moduledoc """
  Handles `"download"` tunnel streams from remote clients (e.g. Android Herdr)
  to safely download non-private files referenced in Herdr panes onto the phone.

  Wire format over a single stream:
  1. Client sends one JSON header line: `{"path":"/Users/.../report.pdf"}\\n`
     followed by `stream_half_close`.
  2. Host expands `~` / `file://`, resolves symlinks, blocks private/secret
     paths (keys, credentials, `.env`, SSH/AWS/Keychain/keystore), verifies a
     regular file <= `@max_bytes` (50 MiB), and replies with one JSON header
     line `{"ok":true,"name":"report.pdf","size":1234,"mime":"application/pdf"}\\n`
     immediately followed by raw file bytes in 64 KiB chunks, then `half_close`
     and `close`.
  3. On error, replies with `{"ok":false,"error":"..."}\\n`, then `half_close`
     and `close`.
  """

  use GenServer

  @max_bytes 50 * 1024 * 1024
  @max_header_bytes 4096
  @chunk_size 65_536

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    {:ok,
     %{
       owner: owner,
       stream_key: stream_key,
       max_bytes: max_bytes,
       buf: <<>>,
       too_large: false
     }}
  end

  @impl true
  def handle_cast({:write, _data}, %{too_large: true} = state), do: {:noreply, state}

  def handle_cast({:write, data}, state) when is_binary(data) do
    next = state.buf <> data

    if byte_size(next) > @max_header_bytes do
      {:noreply, %{state | buf: <<>>, too_large: true}}
    else
      {:noreply, %{state | buf: next}}
    end
  end

  def handle_cast(:half_close, %{too_large: true} = state) do
    reply_error_and_stop(state, "download request header too large")
  end

  def handle_cast(:half_close, state) do
    line = state.buf |> String.trim() |> String.split("\n") |> List.first() || ""

    with {:ok, %{"path" => raw_path}} when is_binary(raw_path) <- Jason.decode(line),
         {:ok, resolved} <- resolve_and_validate(raw_path, state.max_bytes) do
      stream_file_and_stop(state, resolved)
    else
      {:error, reason} when is_binary(reason) ->
        reply_error_and_stop(state, reason)

      _ ->
        reply_error_and_stop(state, "invalid download request (expected JSON {\"path\": \"...\"})")
    end
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  @doc false
  def resolve_and_validate(raw_path, max_bytes \\ @max_bytes) do
    cleaned =
      raw_path
      |> String.trim()
      |> strip_file_scheme()
      |> String.trim()

    if cleaned == "" do
      {:error, "empty file path"}
    else
      expanded = Path.expand(cleaned)

      with {:ok, real_path} <- resolve_real_path(expanded),
           :ok <- check_not_private(real_path),
           {:ok, stat} <- File.stat(real_path) do
        cond do
          stat.type != :regular ->
            {:error, "path is not a regular file"}

          stat.size > max_bytes ->
            {:error, "file exceeds max download size (#{div(max_bytes, 1024 * 1024)} MB)"}

          true ->
            {:ok, %{path: real_path, name: Path.basename(real_path), size: stat.size}}
        end
      else
        {:error, :enoent} -> {:error, "file not found"}
        {:error, :eacces} -> {:error, "permission denied"}
        {:error, reason} when is_binary(reason) -> {:error, reason}
        {:error, reason} -> {:error, "cannot read file: #{inspect(reason)}"}
      end
    end
  end

  @doc false
  def private_path?(path) when is_binary(path) do
    lower = String.downcase(path)
    base = path |> Path.basename() |> String.downcase()
    segments = path |> Path.split() |> Enum.map(&String.downcase/1)

    blocked_dir? =
      Enum.any?(segments, fn seg ->
        seg in [
          ".ssh",
          ".aws",
          ".gnupg",
          ".kube",
          "keychains"
        ]
      end) or
        String.contains?(lower, "/.config/gh/") or
        String.contains?(lower, "/.config/termbridge-relay/")

    blocked_file? =
      base == ".env" or
        String.starts_with?(base, ".env.") or
        base in [".netrc", ".npmrc", ".pypirc", "credentials", "credentials.json"] or
        String.starts_with?(base, "id_rsa") or
        String.starts_with?(base, "id_ed25519") or
        String.starts_with?(base, "id_ecdsa") or
        String.ends_with?(base, ".pem") or
        String.ends_with?(base, ".key") or
        String.ends_with?(base, ".jks") or
        String.ends_with?(base, ".p12") or
        String.ends_with?(base, ".pfx") or
        String.ends_with?(base, ".keystore") or
        String.contains?(base, "secret") or
        String.contains?(base, "credential")

    blocked_dir? or blocked_file?
  end

  defp check_not_private(path) do
    if private_path?(path) do
      {:error, "blocked private or credential file"}
    else
      :ok
    end
  end

  defp strip_file_scheme("file://" <> rest) do
    URI.decode(rest)
  end

  defp strip_file_scheme(other), do: other

  defp resolve_real_path(path) do
    if File.exists?(path) do
      {:ok, follow_symlinks(path, 0)}
    else
      {:error, :enoent}
    end
  end

  defp follow_symlinks(path, depth) when depth >= 16, do: path

  defp follow_symlinks(path, depth) do
    case File.read_link(path) do
      {:ok, target} ->
        resolved = Path.expand(target, Path.dirname(path))
        follow_symlinks(resolved, depth + 1)

      {:error, _} ->
        path
    end
  end

  defp stream_file_and_stop(state, %{path: path, name: name, size: size}) do
    mime = guess_mime(name)

    header =
      Jason.encode!(%{
        "ok" => true,
        "name" => name,
        "size" => size,
        "mime" => mime
      }) <> "\n"

    send(state.owner, {:unix_data, state.stream_key, header})

    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          stream_chunks(io, state)
        after
          File.close(io)
        end

      {:error, _reason} ->
        :ok
    end

    send(state.owner, {:unix_eof, state.stream_key})
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  defp stream_chunks(io, state, count \\ 0) do
    case IO.binread(io, @chunk_size) do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      chunk when is_binary(chunk) ->
        send(state.owner, {:unix_data, state.stream_key, chunk})
        if rem(count, 2) == 1, do: Process.sleep(4)
        stream_chunks(io, state, count + 1)
    end
  end

  defp reply_error_and_stop(state, message) do
    json = Jason.encode!(%{"ok" => false, "error" => message}) <> "\n"
    send(state.owner, {:unix_data, state.stream_key, json})
    send(state.owner, {:unix_eof, state.stream_key})
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  defp guess_mime(filename) do
    case filename |> Path.extname() |> String.downcase() do
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".webp" -> "image/webp"
      ".gif" -> "image/gif"
      ".svg" -> "image/svg+xml"
      ".mp4" -> "video/mp4"
      ".mov" -> "video/quicktime"
      ".webm" -> "video/webm"
      ".mp3" -> "audio/mpeg"
      ".wav" -> "audio/wav"
      ".pdf" -> "application/pdf"
      ".zip" -> "application/zip"
      ".gz" -> "application/gzip"
      ".tar" -> "application/x-tar"
      ".apk" -> "application/vnd.android.package-archive"
      ".json" -> "application/json"
      ".md" -> "text/markdown"
      ".txt" -> "text/plain"
      ".log" -> "text/plain"
      ext when ext in [".kt", ".kts", ".java", ".swift", ".ex", ".exs", ".ts", ".tsx", ".js", ".py", ".sh", ".yaml", ".yml", ".toml", ".xml"] ->
        "text/plain"
      ".csv" -> "text/csv"
      ".html" -> "text/html"
      _ -> "application/octet-stream"
    end
  end
end
