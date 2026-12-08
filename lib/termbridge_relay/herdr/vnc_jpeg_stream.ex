defmodule TermbridgeRelay.Herdr.VncJpegStream do
  @moduledoc """
  Loopback RFB bridge (`127.0.0.1:5900` <-> Relay stream) with transparent
  post-auth Tight JPEG transcoding powered by Apple Silicon hardware `ImageIO`
  (`VncJpegEncoder`).

  Why: macOS Screen Sharing (`screensharingd`) only supports lossless encodings
  (ZRLE / Zlib / Raw), producing 1–2 MB per Retina frame over WAN relays.
  When a client advertises Tight encoding (`7`) and `VncJpegEncoder` is present,
  this stream:
    1. Passes all authentication bytes (RFB 3.889 / ARD DH / VNC Auth / ServerInit)
       100% opaquely untouched — credentials are never inspected or logged.
    2. Rewrites post-auth `SetEncodings` to `[Raw (0), DesktopSize (-223)]` on
       the local loopback socket (2+ GB/s on localhost).
    3. Re-encodes incoming Raw rectangles into standard RFB Tight JPEG (`7`,
       control byte `0x90`, compact length) — shrinking 1.2+ MB Retina frames
       down to ~80–150 KB and offloading decoding to Chromium's native JPEG
       decoder in Android/iOS WebViews.

  If `VncJpegEncoder` is unavailable or an unknown security type is negotiated,
  it degrades cleanly to transparent binary pass-through.
  """

  use GenServer
  require Logger

  @chunk_size 65_536
  @max_pixels 32 * 1024 * 1024
  @small_rect_pixels 256
  @enc_raw 0
  @enc_tight 7
  @enc_desktop_size -223
  @enc_last_rect -224
  @initial_quality 58
  @min_quality 42
  @max_quality 72

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def start(opts) do
    GenServer.start(__MODULE__, opts)
  end

  @doc """
  Locates the bundled `VncJpegEncoder` executable, or returns `nil` if unavailable.
  """
  @spec find_encoder_binary() :: String.t() | nil
  def find_encoder_binary do
    candidates =
      [
        System.get_env("TB_VNC_JPEG_ENCODER"),
        release_sibling_encoder(),
        Path.expand("macos/.build/release/VncJpegEncoder", File.cwd!())
      ]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    Enum.find(candidates, fn path ->
      File.regular?(path) and executable?(path)
    end)
  end

  @doc """
  Encodes a Tight JPEG rectangle (RFB encoding `7`, control byte `0x90`).
  """
  @spec encode_tight_jpeg_rect(
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          pos_integer(),
          binary()
        ) :: binary()
  def encode_tight_jpeg_rect(x, y, w, h, jpeg) when is_binary(jpeg) do
    len_bytes = encode_compact_length(byte_size(jpeg))
    <<x::16, y::16, w::16, h::16, @enc_tight::signed-32, 0x90, len_bytes::binary, jpeg::binary>>
  end

  @doc """
  RFB Tight compact length encoding (1..3 bytes, max 4,194,303 bytes).
  """
  @spec encode_compact_length(non_neg_integer()) :: binary()
  def encode_compact_length(n) when is_integer(n) and n >= 0 and n < 4_194_304 do
    b0 = Bitwise.band(n, 0x7F)
    rest1 = Bitwise.bsr(n, 7)

    if rest1 == 0 do
      <<b0>>
    else
      b1 = Bitwise.band(rest1, 0x7F)
      rest2 = Bitwise.bsr(rest1, 7)

      if rest2 == 0 do
        <<Bitwise.bor(b0, 0x80), b1>>
      else
        <<Bitwise.bor(b0, 0x80), Bitwise.bor(b1, 0x80), rest2>>
      end
    end
  end

  @doc """
  Rewrites a `SetEncodings` RFB message so localhost `screensharingd` sends only
  `Raw (0)` and `DesktopSize (-223)`.
  """
  @spec loopback_set_encodings_packet() :: binary()
  def loopback_set_encodings_packet do
    <<2, 0, 2::16, @enc_raw::signed-32, @enc_desktop_size::signed-32>>
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    socket = Keyword.fetch!(opts, :socket)
    owner = Keyword.fetch!(opts, :owner)
    stream_key = Keyword.fetch!(opts, :stream_key)
    encoder_path = Keyword.get_lazy(opts, :encoder_path, &find_encoder_binary/0)
    reader_pid = self()

    writer = spawn_link(fn -> writer_loop(socket, reader_pid) end)

    {:ok,
     %{
       socket: socket,
       owner: owner,
       stream_key: stream_key,
       writer: writer,
       encoder_path: encoder_path,
       encoder_port: nil,
       active: false,
       local_eof: false,
       remote_eof: false,
       # Mode: :handshake | :post_auth | :passthrough
       mode: if(encoder_path, do: :handshake, else: :passthrough),
       # Handshake tracking (never inspects secret contents)
       hs_step: :server_version,
       hs_auth_type: nil,
       hs_ard_key_len: 0,
       hs_s_buf: <<>>,
       hs_c_buf: <<>>,
       # Post-auth state
       transcode_enabled: false,
       pixel_order: 0,
       bpp: 32,
       fb_w: 0,
       fb_h: 0,
       quality: @initial_quality,
       frame_seq: 0,
       fbu_raw_bytes: 0,
       fbu_started_ms: 0,
       c_buf: <<>>,
       # O(1) append server buffer: {chunks_list_rev, total_bytes}
       s_chunks: [],
       s_len: 0,
       s_state: :msg_type,
       fbu_rects_left: 0,
       fbu_rect_hdr: nil,
       fbu_out_rects: []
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
    state = handle_client_bytes(data, state)
    {:noreply, state}
  end

  def handle_cast({:write, _data}, state), do: {:noreply, state}

  def handle_cast(:half_close, %{remote_eof: true} = state), do: {:noreply, state}

  def handle_cast(:half_close, state) do
    send(state.writer, :half_close)
    {:noreply, %{state | remote_eof: true}}
  end

  def handle_cast(:close, state) do
    cleanup(state)
    {:stop, :normal, state}
  end

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    state = handle_server_bytes(data, state)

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

  def handle_info({port, {:exit_status, _status}}, %{encoder_port: port} = state) do
    {:noreply, %{state | encoder_port: nil}}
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

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cleanup(state)
    :ok
  end

  # --- Client -> Mac Handling ---

  defp handle_client_bytes(data, %{mode: :passthrough} = state) do
    send(state.writer, {:write, data})
    state
  end

  defp handle_client_bytes(data, %{mode: :handshake} = state) do
    # Forward immediately so handshake latency is zero; also advance step tracker
    send(state.writer, {:write, data})
    advance_client_handshake(%{state | hs_c_buf: state.hs_c_buf <> data})
  end

  defp handle_client_bytes(data, %{mode: :post_auth} = state) do
    process_client_post_auth(%{state | c_buf: state.c_buf <> data})
  end

  defp advance_client_handshake(%{mode: :handshake, hs_step: :client_version, hs_c_buf: buf} = state)
       when byte_size(buf) >= 12 do
    <<_ver::binary-size(12), rest::binary>> = buf
    state = %{state | hs_c_buf: rest, hs_step: :server_sec_types}
    advance_server_handshake(state)
  end

  defp advance_client_handshake(%{mode: :handshake, hs_step: :client_sec_choice, hs_c_buf: buf} = state)
       when byte_size(buf) >= 1 do
    <<chosen::8, rest::binary>> = buf

    next_step =
      case chosen do
        1 -> :server_sec_result
        2 -> :server_vnc_challenge
        30 -> :server_ard_params
        _ -> :unsupported
      end

    if next_step == :unsupported do
      %{state | mode: :passthrough, hs_c_buf: <<>>, hs_s_buf: <<>>}
    else
      state = %{state | hs_c_buf: rest, hs_auth_type: chosen, hs_step: next_step}
      advance_server_handshake(state)
    end
  end

  defp advance_client_handshake(%{mode: :handshake, hs_step: :client_vnc_response, hs_c_buf: buf} = state)
       when byte_size(buf) >= 16 do
    <<_resp::binary-size(16), rest::binary>> = buf
    state = %{state | hs_c_buf: rest, hs_step: :server_sec_result}
    advance_server_handshake(state)
  end

  defp advance_client_handshake(
         %{mode: :handshake, hs_step: :client_ard_response, hs_ard_key_len: key_len, hs_c_buf: buf} =
           state
       )
       when byte_size(buf) >= 128 + key_len do
    need = 128 + key_len
    <<_payload::binary-size(^need), rest::binary>> = buf
    state = %{state | hs_c_buf: rest, hs_step: :server_sec_result}
    advance_server_handshake(state)
  end

  defp advance_client_handshake(%{mode: :handshake, hs_step: :client_init, hs_c_buf: buf} = state)
       when byte_size(buf) >= 1 do
    <<_shared::8, rest::binary>> = buf
    state = %{state | hs_c_buf: rest, hs_step: :server_init}
    advance_server_handshake(state)
  end

  defp advance_client_handshake(state), do: state

  defp process_client_post_auth(%{c_buf: <<>>} = state), do: state

  # SetPixelFormat (type 0, 20 bytes)
  defp process_client_post_auth(
         %{
           c_buf:
             <<0, _pad::binary-size(3), bpp::8, _depth::8, big_endian::8, _true_color::8,
               _rmax::16, _gmax::16, _bmax::16, rshift::8, _gshift::8, bshift::8,
               _pad2::binary-size(3), rest::binary>> = buf
         } = state
       ) do
    packet = binary_part(buf, 0, 20)
    send(state.writer, {:write, packet})

    pixel_order =
      cond do
        big_endian == 0 and rshift == 0 and bshift == 16 -> 0
        big_endian == 0 and rshift == 16 and bshift == 0 -> 1
        true -> 0
      end

    process_client_post_auth(%{state | c_buf: rest, bpp: bpp, pixel_order: pixel_order})
  end

  defp process_client_post_auth(%{c_buf: <<0, _::binary>>} = state), do: state

  # SetEncodings (type 2, 4 + 4*n bytes)
  defp process_client_post_auth(%{c_buf: <<2, _pad::8, count::16, rest::binary>> = buf} = state)
       when byte_size(rest) >= count * 4 do
    enc_bytes_len = count * 4
    <<enc_bin::binary-size(^enc_bytes_len), tail::binary>> = rest
    packet = binary_part(buf, 0, 4 + enc_bytes_len)
    encs = decode_encodings(enc_bin, [])

    state =
      if @enc_tight in encs and state.bpp == 32 and is_binary(state.encoder_path) do
        state = ensure_encoder_port(state)

        if state.encoder_port != nil do
          send(state.writer, {:write, loopback_set_encodings_packet()})
          Logger.info("[vnc-jpeg] enabled Tight JPEG transcoding (#{state.fb_w}x#{state.fb_h}, q=#{state.quality})")
          %{state | transcode_enabled: true}
        else
          send(state.writer, {:write, packet})
          %{state | transcode_enabled: false}
        end
      else
        send(state.writer, {:write, packet})
        state
      end

    process_client_post_auth(%{state | c_buf: tail})
  end

  defp process_client_post_auth(%{c_buf: <<2, _::binary>>} = state), do: state

  # FramebufferUpdateRequest (type 3, 10 bytes)
  defp process_client_post_auth(%{c_buf: <<3, _::binary-size(9), rest::binary>> = buf} = state) do
    send(state.writer, {:write, binary_part(buf, 0, 10)})
    process_client_post_auth(%{state | c_buf: rest})
  end

  defp process_client_post_auth(%{c_buf: <<3, _::binary>>} = state), do: state

  # KeyEvent (type 4, 8 bytes)
  defp process_client_post_auth(%{c_buf: <<4, _::binary-size(7), rest::binary>> = buf} = state) do
    send(state.writer, {:write, binary_part(buf, 0, 8)})
    process_client_post_auth(%{state | c_buf: rest})
  end

  defp process_client_post_auth(%{c_buf: <<4, _::binary>>} = state), do: state

  # PointerEvent (type 5, 6 bytes)
  defp process_client_post_auth(%{c_buf: <<5, _::binary-size(5), rest::binary>> = buf} = state) do
    send(state.writer, {:write, binary_part(buf, 0, 6)})
    process_client_post_auth(%{state | c_buf: rest})
  end

  defp process_client_post_auth(%{c_buf: <<5, _::binary>>} = state), do: state

  # ClientCutText (type 6, 8 + len bytes)
  defp process_client_post_auth(
         %{c_buf: <<6, _pad::binary-size(3), len::32, rest::binary>> = buf} = state
       )
       when byte_size(rest) >= len do
    packet = binary_part(buf, 0, 8 + len)
    <<_text::binary-size(^len), tail::binary>> = rest
    send(state.writer, {:write, packet})
    process_client_post_auth(%{state | c_buf: tail})
  end

  defp process_client_post_auth(%{c_buf: <<6, _::binary>>} = state), do: state

  # ClientFence (type 248, 8 + len bytes)
  defp process_client_post_auth(
         %{c_buf: <<248, _pad::binary-size(3), _flags::32, len::8, rest::binary>> = buf} = state
       )
       when byte_size(rest) >= len do
    packet = binary_part(buf, 0, 9 + len)
    <<_payload::binary-size(^len), tail::binary>> = rest
    send(state.writer, {:write, packet})
    process_client_post_auth(%{state | c_buf: tail})
  end

  defp process_client_post_auth(%{c_buf: <<248, _::binary>>} = state), do: state

  # Unknown client extension (e.g. QEMU/Apple proprietary): forward verbatim
  defp process_client_post_auth(%{c_buf: <<type::8, _::binary>> = buf} = state) do
    Logger.warning("[vnc-jpeg] forwarding unknown client RFB msg type=#{type} len=#{byte_size(buf)}")
    send(state.writer, {:write, buf})
    %{state | c_buf: <<>>}
  end

  defp decode_encodings(<<>>, acc), do: acc

  defp decode_encodings(<<enc::signed-32, rest::binary>>, acc) do
    decode_encodings(rest, [enc | acc])
  end

  # --- Mac -> Client Handling ---

  defp handle_server_bytes(data, %{mode: :passthrough} = state) do
    emit_chunks(state.owner, state.stream_key, data)
    state
  end

  defp handle_server_bytes(data, %{mode: :handshake} = state) do
    # Forward handshake bytes immediately unless we cross the exact ServerInit boundary
    state = %{state | hs_s_buf: state.hs_s_buf <> data}
    advance_server_handshake(state)
  end

  defp handle_server_bytes(data, %{mode: :post_auth, transcode_enabled: false} = state) do
    emit_chunks(state.owner, state.stream_key, data)
    state
  end

  defp handle_server_bytes(data, %{mode: :post_auth, transcode_enabled: true} = state) do
    state = push_s_bytes(state, data)
    process_server_post_auth(state)
  end

  defp advance_server_handshake(%{mode: :handshake, hs_step: :server_version, hs_s_buf: buf} = state)
       when byte_size(buf) >= 12 do
    <<ver::binary-size(12), rest::binary>> = buf
    emit_chunks(state.owner, state.stream_key, ver)
    state = %{state | hs_s_buf: rest, hs_step: :client_version}
    advance_client_handshake(state)
  end

  defp advance_server_handshake(
         %{mode: :handshake, hs_step: :server_sec_types, hs_s_buf: <<0, _::binary>> = buf} = state
       ) do
    # Server rejected connection with reason string; pass through everything remaining
    emit_chunks(state.owner, state.stream_key, buf)
    %{state | mode: :passthrough, hs_s_buf: <<>>, hs_c_buf: <<>>}
  end

  defp advance_server_handshake(
         %{mode: :handshake, hs_step: :server_sec_types, hs_s_buf: <<n::8, rest::binary>>} = state
       )
       when byte_size(rest) >= n do
    <<types::binary-size(^n), tail::binary>> = rest
    emit_chunks(state.owner, state.stream_key, <<n, types::binary>>)
    state = %{state | hs_s_buf: tail, hs_step: :client_sec_choice}
    advance_client_handshake(state)
  end

  defp advance_server_handshake(
         %{mode: :handshake, hs_step: :server_vnc_challenge, hs_s_buf: buf} = state
       )
       when byte_size(buf) >= 16 do
    <<chal::binary-size(16), tail::binary>> = buf
    emit_chunks(state.owner, state.stream_key, chal)
    state = %{state | hs_s_buf: tail, hs_step: :client_vnc_response}
    advance_client_handshake(state)
  end

  defp advance_server_handshake(
         %{
           mode: :handshake,
           hs_step: :server_ard_params,
           hs_s_buf: <<_gen::16, key_len::16, rest::binary>> = buf
         } = state
       )
       when key_len > 0 and key_len <= 1024 and byte_size(rest) >= key_len * 2 do
    total = 4 + key_len * 2
    <<packet::binary-size(^total), tail::binary>> = buf
    emit_chunks(state.owner, state.stream_key, packet)
    state = %{state | hs_s_buf: tail, hs_ard_key_len: key_len, hs_step: :client_ard_response}
    advance_client_handshake(state)
  end

  defp advance_server_handshake(
         %{mode: :handshake, hs_step: :server_sec_result, hs_s_buf: <<0::32, tail::binary>>} = state
       ) do
    emit_chunks(state.owner, state.stream_key, <<0::32>>)
    state = %{state | hs_s_buf: tail, hs_step: :client_init}
    advance_client_handshake(state)
  end

  defp advance_server_handshake(
         %{mode: :handshake, hs_step: :server_sec_result, hs_s_buf: <<status::32, _::binary>> = buf} =
           state
       )
       when status != 0 do
    # Auth failed; forward remaining reason bytes opaquely
    emit_chunks(state.owner, state.stream_key, buf)
    %{state | mode: :passthrough, hs_s_buf: <<>>, hs_c_buf: <<>>}
  end

  defp advance_server_handshake(
         %{
           mode: :handshake,
           hs_step: :server_init,
           hs_s_buf: <<w::16, h::16, _pf::binary-size(16), name_len::32, rest::binary>> = buf
         } = state
       )
       when byte_size(rest) >= name_len do
    total = 24 + name_len
    <<server_init::binary-size(^total), s_tail::binary>> = buf
    emit_chunks(state.owner, state.stream_key, server_init)

    c_tail = state.hs_c_buf

    state = %{
      state
      | mode: :post_auth,
        fb_w: w,
        fb_h: h,
        hs_s_buf: <<>>,
        hs_c_buf: <<>>,
        c_buf: c_tail
    }

    state = if c_tail != <<>>, do: process_client_post_auth(state), else: state
    if s_tail != <<>>, do: handle_server_bytes(s_tail, state), else: state
  end

  defp advance_server_handshake(state), do: state

  # --- Post-Auth Server FramebufferUpdate Transcoder ---

  defp process_server_post_auth(%{s_len: 0} = state), do: state

  defp process_server_post_auth(%{s_state: :msg_type} = state) do
    {<<type::8>>, state} = take_s_bytes(state, 1)

    case type do
      0 ->
        process_server_post_auth(%{state | s_state: :fbu_header})

      2 ->
        # Bell (1 byte)
        emit_chunks(state.owner, state.stream_key, <<2>>)
        process_server_post_auth(state)

      3 ->
        # ServerCutText
        process_server_post_auth(%{state | s_state: :cut_text_header})

      _ ->
        # Unexpected server message type: emit and drop back to passthrough safely
        Logger.warning("[vnc-jpeg] unexpected server RFB message #{type}, switching to passthrough")
        {rest, state} = take_s_bytes(state, state.s_len)
        emit_chunks(state.owner, state.stream_key, <<type, rest::binary>>)
        %{state | mode: :passthrough, transcode_enabled: false}
    end
  end

  defp process_server_post_auth(%{s_state: :cut_text_header, s_len: len} = state) when len < 7,
    do: state

  defp process_server_post_auth(%{s_state: :cut_text_header} = state) do
    {<<pad::binary-size(3), text_len::32>>, state} = take_s_bytes(state, 7)
    process_server_post_auth(%{state | s_state: {:cut_text_body, pad, text_len}})
  end

  defp process_server_post_auth(%{s_state: {:cut_text_body, _pad, text_len}, s_len: len} = state)
       when len < text_len,
       do: state

  defp process_server_post_auth(%{s_state: {:cut_text_body, pad, text_len}} = state) do
    {body, state} = take_s_bytes(state, text_len)
    emit_chunks(state.owner, state.stream_key, <<3, pad::binary, text_len::32, body::binary>>)
    process_server_post_auth(%{state | s_state: :msg_type})
  end

  defp process_server_post_auth(%{s_state: :fbu_header, s_len: len} = state) when len < 3,
    do: state

  defp process_server_post_auth(%{s_state: :fbu_header} = state) do
    {<<_pad::8, num_rects::16>>, state} = take_s_bytes(state, 3)

    if num_rects == 0 do
      emit_chunks(state.owner, state.stream_key, <<0, 0, 0::16>>)
      process_server_post_auth(%{state | s_state: :msg_type})
    else
      process_server_post_auth(%{
        state
        | s_state: :rect_header,
          fbu_rects_left: num_rects,
          fbu_out_rects: [],
          fbu_raw_bytes: 0,
          fbu_started_ms: System.monotonic_time(:millisecond)
      })
    end
  end

  defp process_server_post_auth(%{s_state: :rect_header, s_len: len} = state) when len < 12,
    do: state

  defp process_server_post_auth(%{s_state: :rect_header} = state) do
    {<<x::16, y::16, w::16, h::16, enc::signed-32>> = hdr, state} = take_s_bytes(state, 12)

    cond do
      enc == @enc_desktop_size ->
        state = %{state | fb_w: w, fb_h: h}
        finish_rect(hdr, state)

      enc == @enc_last_rect ->
        finish_rect(hdr, %{state | fbu_rects_left: 1})

      enc == @enc_raw and (w == 0 or h == 0) ->
        finish_rect(hdr, state)

      enc == @enc_raw and w > 0 and h > 0 and w * h <= @max_pixels ->
        process_server_post_auth(%{
          state
          | s_state: :rect_raw_pixels,
            fbu_rect_hdr: {x, y, w, h, hdr}
        })

      true ->
        Logger.warning("[vnc-jpeg] unexpected rect encoding=#{enc} #{w}x#{h}, switching to passthrough")
        {rest, state} = take_s_bytes(state, state.s_len)
        emit_chunks(state.owner, state.stream_key, hdr <> rest)
        %{state | mode: :passthrough, transcode_enabled: false}
    end
  end

  defp process_server_post_auth(
         %{s_state: :rect_raw_pixels, fbu_rect_hdr: {_x, _y, w, h, _hdr}, s_len: len} = state
       )
       when len < w * h * 4,
       do: state

  defp process_server_post_auth(
         %{s_state: :rect_raw_pixels, fbu_rect_hdr: {x, y, w, h, hdr}} = state
       ) do
    raw_size = w * h * 4
    {pixels, state} = take_s_bytes(state, raw_size)

    {encoded_rect, state} =
      if w * h <= @small_rect_pixels do
        {hdr <> pixels, state}
      else
        case encode_jpeg_via_port(w, h, state.quality, state.pixel_order, pixels, state) do
          {:ok, jpeg, state} when byte_size(jpeg) < raw_size and byte_size(jpeg) < 4_194_304 ->
            next_q = adapt_quality(state.quality, byte_size(jpeg), w * h)
            {encode_tight_jpeg_rect(x, y, w, h, jpeg), %{state | quality: next_q}}

          {:ok, _jpeg, state} ->
            {hdr <> pixels, state}

          {:error, state} ->
            {hdr <> pixels, state}
        end
      end

    finish_rect(encoded_rect, %{
      state
      | fbu_rect_hdr: nil,
        fbu_raw_bytes: state.fbu_raw_bytes + raw_size
    })
  end

  defp finish_rect(rect_bin, %{fbu_rects_left: 1, fbu_out_rects: acc} = state) do
    rects = Enum.reverse([rect_bin | acc])
    count = length(rects)
    frame = IO.iodata_to_binary([<<0, 0, count::16>> | rects])
    emit_chunks(state.owner, state.stream_key, frame)

    seq = state.frame_seq + 1
    if seq <= 10 or rem(seq, 30) == 0 do
      dt = System.monotonic_time(:millisecond) - state.fbu_started_ms
      Logger.info(
        "[vnc-jpeg] frame ##{seq} rects=#{count} raw=#{div(state.fbu_raw_bytes, 1024)}KB " <>
          "out=#{div(byte_size(frame), 1024)}KB q=#{state.quality} #{dt}ms"
      )
    end

    process_server_post_auth(%{
      state
      | s_state: :msg_type,
        fbu_rects_left: 0,
        fbu_out_rects: [],
        fbu_raw_bytes: 0,
        frame_seq: seq
    })
  end

  defp finish_rect(rect_bin, %{fbu_rects_left: left, fbu_out_rects: acc} = state) do
    process_server_post_auth(%{
      state
      | s_state: :rect_header,
        fbu_rects_left: left - 1,
        fbu_out_rects: [rect_bin | acc]
    })
  end

  defp adapt_quality(q, jpeg_bytes, pixels) do
    cond do
      jpeg_bytes > 220_000 -> max(@min_quality, q - 4)
      jpeg_bytes < 55_000 and pixels > 200_000 -> min(@max_quality, q + 2)
      true -> q
    end
  end

  # --- O(1) Append Buffer Helpers ---

  defp push_s_bytes(state, <<>>), do: state

  defp push_s_bytes(%{s_chunks: chunks, s_len: len} = state, data) do
    %{state | s_chunks: [data | chunks], s_len: len + byte_size(data)}
  end

  defp take_s_bytes(%{s_chunks: [single], s_len: len} = state, count) when count == len do
    {single, %{state | s_chunks: [], s_len: 0}}
  end

  defp take_s_bytes(%{s_chunks: chunks, s_len: len} = state, count) do
    flat = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    <<taken::binary-size(^count), rest::binary>> = flat
    next_chunks = if rest == <<>>, do: [], else: [rest]
    {taken, %{state | s_chunks: next_chunks, s_len: len - count}}
  end

  # --- Persistent VncJpegEncoder Port ---

  defp ensure_encoder_port(%{encoder_port: port} = state) when is_port(port), do: state

  defp ensure_encoder_port(%{encoder_path: path} = state) when is_binary(path) do
    port =
      Port.open({:spawn_executable, path}, [
        :binary,
        :exit_status,
        {:packet, 4}
      ])

    %{state | encoder_port: port}
  rescue
    err ->
      Logger.warning("[vnc-jpeg] failed to start VncJpegEncoder (#{inspect(err)})")
      %{state | encoder_port: nil}
  end

  defp encode_jpeg_via_port(w, h, quality, pixel_order, pixels, %{encoder_port: port} = state)
       when is_port(port) do
    payload = [<<w::32, h::32, quality::8, pixel_order::8>>, pixels]
    Port.command(port, payload)

    receive do
      {^port, {:data, <<0, jpeg::binary>>}} ->
        {:ok, jpeg, state}

      {^port, {:data, <<1, reason::binary>>}} ->
        Logger.warning("[vnc-jpeg] encoder error: #{reason}")
        {:error, state}

      {^port, {:exit_status, code}} ->
        Logger.warning("[vnc-jpeg] encoder exited with status #{code}")
        {:error, %{state | encoder_port: nil}}
    after
      5_000 ->
        Logger.warning("[vnc-jpeg] encoder timeout")
        {:error, state}
    end
  rescue
    err ->
      Logger.warning("[vnc-jpeg] encoder port error: #{inspect(err)}")
      {:error, %{state | encoder_port: nil}}
  end

  defp encode_jpeg_via_port(_w, _h, _q, _order, _pixels, state), do: {:error, state}

  # --- Socket / Process Lifecycle ---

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

  defp cleanup(state) do
    send(state.writer, :stop)
    :gen_tcp.close(state.socket)

    if is_port(state.encoder_port) do
      try do
        Port.close(state.encoder_port)
      catch
        _, _ -> :ok
      end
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

  defp release_sibling_encoder do
    case System.get_env("RELEASE_ROOT") do
      root when is_binary(root) and root != "" ->
        # Contents/Resources/relay -> Contents/MacOS/VncJpegEncoder
        Path.expand("../../MacOS/VncJpegEncoder", root)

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
