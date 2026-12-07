defmodule TermbridgeRelay.Herdr.UploadStream do
  @moduledoc """
  Handles `"upload"` tunnel streams from remote clients (e.g. Android Herdr) to
  safely stage verified image attachments onto the local Host filesystem.

  Wire format over a single stream:
  1. Optional single header line terminated by `\\n` (JSON metadata, max 2 KiB),
     followed by raw image bytes up to `@max_bytes` (10 MiB).
  2. Client sends `stream_half_close` when all bytes have been sent.
  3. Host validates image magic bytes (PNG/JPEG/WebP/GIF), writes to
     `<upload_dir>/<timestamp>-<random>.<ext>` with `0600` permissions, and
     replies with a single NDJSON line:
     `{"ok":true,"path":"/Users/.../img.jpg","bytes":12345}\\n`
     or `{"ok":false,"error":"..."}\\n`, followed by `stream_half_close` + `stream_close`.
  """

  use GenServer

  @max_bytes 10 * 1024 * 1024
  @max_header_bytes 2048

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    upload_dir = Keyword.get(opts, :upload_dir) || default_upload_dir()
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    {:ok,
     %{
       owner: owner,
       stream_key: stream_key,
       upload_dir: upload_dir,
       max_bytes: max_bytes,
       phase: :header,
       header_buf: <<>>,
       chunks: [],
       total_bytes: 0,
       exceeded: false
     }}
  end

  @impl true
  def handle_cast({:write, _data}, %{exceeded: true} = state) do
    {:noreply, state}
  end

  def handle_cast({:write, data}, %{phase: :header} = state) when is_binary(data) do
    combined = state.header_buf <> data

    case :binary.match(combined, "\n") do
      {pos, 1} when pos <= @max_header_bytes ->
        <<_header::binary-size(^pos), "\n", rest::binary>> = combined
        state = %{state | phase: :body, header_buf: <<>>}
        {:noreply, append_body(state, rest)}

      {pos, 1} when pos > @max_header_bytes ->
        reply_and_stop(state, %{"ok" => false, "error" => "upload header too large"})

      :nomatch ->
        if byte_size(combined) > @max_header_bytes do
          reply_and_stop(state, %{"ok" => false, "error" => "upload header too large"})
        else
          {:noreply, %{state | header_buf: combined}}
        end
    end
  end

  def handle_cast({:write, data}, %{phase: :body} = state) when is_binary(data) do
    {:noreply, append_body(state, data)}
  end

  def handle_cast(:half_close, state) do
    cond do
      state.exceeded ->
        reply_and_stop(state, %{
          "ok" => false,
          "error" => "image exceeds max size (#{div(state.max_bytes, 1024 * 1024)} MB)"
        })

      state.phase == :header ->
        reply_and_stop(state, %{"ok" => false, "error" => "missing upload header"})

      state.total_bytes == 0 ->
        reply_and_stop(state, %{"ok" => false, "error" => "empty image upload"})

      true ->
        payload = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()

        case detect_image_ext(payload) do
          {:ok, ext} ->
            case save_file(state.upload_dir, ext, payload) do
              {:ok, path} ->
                reply_and_stop(state, %{
                  "ok" => true,
                  "path" => path,
                  "bytes" => byte_size(payload)
                })

              {:error, reason} ->
                reply_and_stop(state, %{
                  "ok" => false,
                  "error" => "failed to save upload: #{inspect(reason)}"
                })
            end

          {:error, reason} ->
            reply_and_stop(state, %{"ok" => false, "error" => reason})
        end
    end
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  defp append_body(state, <<>>), do: state

  defp append_body(state, chunk) do
    next_total = state.total_bytes + byte_size(chunk)

    if next_total > state.max_bytes do
      %{state | chunks: [], total_bytes: next_total, exceeded: true}
    else
      %{state | chunks: [chunk | state.chunks], total_bytes: next_total}
    end
  end

  defp reply_and_stop(state, response_map) do
    json = Jason.encode!(response_map) <> "\n"
    send(state.owner, {:unix_data, state.stream_key, json})
    send(state.owner, {:unix_eof, state.stream_key})
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  @doc false
  def detect_image_ext(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>),
    do: {:ok, "png"}

  def detect_image_ext(<<0xFF, 0xD8, 0xFF, _::binary>>),
    do: {:ok, "jpg"}

  def detect_image_ext(<<"RIFF", _size::binary-size(4), "WEBP", _::binary>>),
    do: {:ok, "webp"}

  def detect_image_ext(<<"GIF87a", _::binary>>), do: {:ok, "gif"}
  def detect_image_ext(<<"GIF89a", _::binary>>), do: {:ok, "gif"}

  def detect_image_ext(_),
    do: {:error, "unsupported image format (only PNG, JPEG, WebP, GIF allowed)"}

  defp save_file(dir, ext, payload) do
    with :ok <- File.mkdir_p(dir) do
      _ = File.chmod(dir, 0o700)
      ts = System.system_time(:millisecond)
      rand = :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)
      path = Path.join(dir, "img-#{ts}-#{rand}.#{ext}")

      case File.write(path, payload, [:exclusive]) do
        :ok ->
          _ = File.chmod(path, 0o600)
          {:ok, path}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def default_upload_dir do
    case System.get_env("TB_UPLOAD_DIR") do
      dir when is_binary(dir) and dir != "" ->
        Path.expand(dir)

      _ ->
        Path.join([System.user_home!(), ".termbridge", "uploads", "herdr"])
    end
  end
end
