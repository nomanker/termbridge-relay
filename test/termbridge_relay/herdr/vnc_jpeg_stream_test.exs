defmodule TermbridgeRelay.Herdr.VncJpegStreamTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Herdr.{UnixStream, VncJpegStream}

  test "encode_compact_length matches RFB Tight 1/2/3-byte encoding" do
    assert VncJpegStream.encode_compact_length(0) == <<0>>
    assert VncJpegStream.encode_compact_length(127) == <<127>>
    assert VncJpegStream.encode_compact_length(128) == <<0x80, 0x01>>
    assert VncJpegStream.encode_compact_length(16_383) == <<0xFF, 0x7F>>
    assert VncJpegStream.encode_compact_length(16_384) == <<0x80, 0x80, 0x01>>
    assert VncJpegStream.encode_compact_length(120_000) == <<0xC0, 0xA9, 0x07>>
  end

  test "encode_tight_jpeg_rect emits encoding 7 + 0x90 + compact length + JPEG" do
    jpeg = <<0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10>>
    rect = VncJpegStream.encode_tight_jpeg_rect(10, 20, 320, 240, jpeg)
    assert rect == <<10::16, 20::16, 320::16, 240::16, 7::signed-32, 0x90, 6, jpeg::binary>>
  end

  test "end-to-end ARD handshake + Raw->Tight JPEG transcoding over loopback TCP" do
    encoder_path = VncJpegStream.find_encoder_binary()
    assert is_binary(encoder_path), "expected VncJpegEncoder to be built for test"

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    server_task =
      Task.async(fn ->
        {:ok, srv} = :gen_tcp.accept(listen, 2_000)
        # 1. Server sends RFB 3.889 banner
        :ok = :gen_tcp.send(srv, "RFB 003.889\n")
        {:ok, "RFB 003.008\n"} = :gen_tcp.recv(srv, 12, 2_000)

        # 2. Security types: [30] (Apple ARD)
        :ok = :gen_tcp.send(srv, <<1, 30>>)
        {:ok, <<30>>} = :gen_tcp.recv(srv, 1, 2_000)

        # 3. ARD DH params (gen=2, key_len=128, prime=128B, pub=128B)
        prime = :binary.copy(<<0xAA>>, 128)
        pub = :binary.copy(<<0xBB>>, 128)
        :ok = :gen_tcp.send(srv, <<2::16, 128::16, prime::binary, pub::binary>>)
        {:ok, ard_client} = :gen_tcp.recv(srv, 256, 2_000)
        assert byte_size(ard_client) == 256

        # 4. SecurityResult = OK
        :ok = :gen_tcp.send(srv, <<0::32>>)

        # 5. ClientInit
        {:ok, <<1>>} = :gen_tcp.recv(srv, 1, 2_000)

        # 6. ServerInit (64x64, name "Mac")
        pf = <<32, 24, 0, 1, 255::16, 255::16, 255::16, 0, 8, 16, 0, 0, 0>>
        :ok = :gen_tcp.send(srv, <<64::16, 64::16, pf::binary, 3::32, "Mac">>)

        # 7. Expect SetPixelFormat (20B) + REWRITTEN SetEncodings (12B: Raw + DesktopSize)
        {:ok, set_pf} = :gen_tcp.recv(srv, 20, 2_000)
        assert binary_part(set_pf, 0, 1) == <<0>>
        {:ok, set_enc} = :gen_tcp.recv(srv, 12, 2_000)
        assert set_enc == VncJpegStream.loopback_set_encodings_packet()

        # 8. Expect FramebufferUpdateRequest (10B)
        {:ok, <<3, 0, 0::16, 0::16, 64::16, 64::16>>} = :gen_tcp.recv(srv, 10, 2_000)

        # 9. Send Raw 64x64 framebuffer update (16,384 raw pixel bytes)
        pixels = :binary.copy(<<240, 20, 40, 255>>, 64 * 64)
        fbu = <<0, 0, 1::16, 0::16, 0::16, 64::16, 64::16, 0::signed-32, pixels::binary>>
        :ok = :gen_tcp.send(srv, fbu)

        # 10. Expect PointerEvent (6B) + incremental FramebufferUpdateRequest (10B)
        {:ok, <<5, 1, 32::16, 32::16>>} = :gen_tcp.recv(srv, 6, 2_000)
        {:ok, <<3, 1, 0::16, 0::16, 64::16, 64::16>>} = :gen_tcp.recv(srv, 10, 2_000)

        # 11. Send Frame #2 with a tiny 16x16 raw rect (256 px) + a 20x20 noisy rect
        small_px = :binary.copy(<<10, 20, 30, 255>>, 16 * 16)
        noisy_px = :crypto.strong_rand_bytes(20 * 20 * 4)

        fbu2 =
          <<0, 0, 2::16, 0::16, 0::16, 16::16, 16::16, 0::signed-32, small_px::binary, 16::16,
            0::16, 20::16, 20::16, 0::signed-32, noisy_px::binary>>

        :ok = :gen_tcp.send(srv, fbu2)

        :gen_tcp.close(srv)
        :gen_tcp.close(listen)
      end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    key = {"test-client", 1}

    {:ok, pid} =
      VncJpegStream.start_link(
        socket: client_sock,
        owner: self(),
        stream_key: key,
        encoder_path: encoder_path
      )

    :ok = :gen_tcp.controlling_process(client_sock, pid)
    UnixStream.activate(pid)

    assert recv_bytes(key, 12) == "RFB 003.889\n"
    UnixStream.write(pid, "RFB 003.008\n")

    assert recv_bytes(key, 2) == <<1, 30>>
    UnixStream.write(pid, <<30>>)

    ard_params = recv_bytes(key, 260)
    assert byte_size(ard_params) == 260
    UnixStream.write(pid, :binary.copy(<<0xCC>>, 256))

    assert recv_bytes(key, 4) == <<0::32>>
    UnixStream.write(pid, <<1>>)

    server_init = recv_bytes(key, 27)
    assert <<64::16, 64::16, _::binary-size(16), 3::32, "Mac">> = server_init

    # Send SetPixelFormat + SetEncodings (including Tight=7 & ZRLE=16) + FBU Request
    set_pf = <<0, 0, 0, 0, 32, 24, 0, 1, 255::16, 255::16, 255::16, 0, 8, 16, 0, 0, 0>>
    set_enc = <<2, 0, 2::16, 7::signed-32, 16::signed-32>>
    fbu_req = <<3, 0, 0::16, 0::16, 64::16, 64::16>>
    UnixStream.write(pid, set_pf <> set_enc <> fbu_req)

    # Receive transcoded Tight JPEG FramebufferUpdate #1!
    {fbu1_hdr, buf} = recv_bytes(key, 17, <<>>)
    assert <<0, 0, 1::16, 0::16, 0::16, 64::16, 64::16, 7::signed-32, 0x90>> = fbu1_hdr
    {jpeg_len, buf} = recv_compact_len(key, buf)
    {jpeg, buf} = recv_bytes(key, jpeg_len, buf)
    assert byte_size(jpeg) == jpeg_len
    assert binary_part(jpeg, 0, 2) == <<0xFF, 0xD8>>
    assert byte_size(jpeg) < 2_000

    # Send PointerEvent + Frame #2 incremental request, verify Frame #2 arrives cleanly
    UnixStream.write(pid, <<5, 1, 32::16, 32::16, 3, 1, 0::16, 0::16, 64::16, 64::16>>)
    fbu2 = recv_until_eof(key, buf)
    assert <<0, 0, 2::16, _rest::binary>> = fbu2

    Task.await(server_task, 3_000)
  end

  defp recv_compact_len(key, buf) do
    {<<b0>>, buf} = recv_bytes(key, 1, buf)

    if b0 < 128 do
      {b0, buf}
    else
      {<<b1>>, buf} = recv_bytes(key, 1, buf)

      if b1 < 128 do
        {Bitwise.band(b0, 0x7F) + Bitwise.bsl(b1, 7), buf}
      else
        {<<b2>>, buf} = recv_bytes(key, 1, buf)
        {Bitwise.band(b0, 0x7F) + Bitwise.bsl(Bitwise.band(b1, 0x7F), 7) + Bitwise.bsl(b2, 14), buf}
      end
    end
  end

  defp recv_bytes(key, need) do
    {taken, _rest} = recv_bytes(key, need, <<>>)
    taken
  end

  defp recv_bytes(_key, need, acc) when byte_size(acc) >= need do
    <<taken::binary-size(^need), rest::binary>> = acc
    {taken, rest}
  end

  defp recv_bytes(key, need, acc) do
    receive do
      {:unix_data, ^key, chunk} -> recv_bytes(key, need, acc <> chunk)
    after
      2_000 -> flunk("timed out waiting for #{need} bytes (got #{byte_size(acc)})")
    end
  end

  defp recv_until_eof(key, acc) do
    receive do
      {:unix_data, ^key, chunk} -> recv_until_eof(key, acc <> chunk)
      {:unix_eof, ^key} -> acc
      {:unix_closed, ^key} -> acc
    after
      2_000 -> flunk("timed out waiting for eof (got #{byte_size(acc)} bytes)")
    end
  end
end
