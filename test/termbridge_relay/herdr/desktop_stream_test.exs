defmodule TermbridgeRelay.Herdr.DesktopStreamTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Herdr.{DesktopStream, UnixStream}

  test "DesktopStream bridges 4-byte framed packets bidirectionally across split chunks" do
    # Tiny python3 echo helper speaking the exact {:packet, 4} stdin/stdout protocol
    tmp_script =
      Path.join(System.tmp_dir!(), "tb-mock-desktop-helper-#{:erlang.unique_integer([:positive])}.py")

    File.write!(
      tmp_script,
      """
      #!/usr/bin/env python3
      import struct, sys

      def send(msg_type, payload):
          body = bytes([msg_type]) + payload
          sys.stdout.buffer.write(struct.pack(">I", len(body)) + body)
          sys.stdout.buffer.flush()

      # Send initial HELLO
      send(0x01, b'{"codec":"h264","width":1280,"height":800}')

      while True:
          hdr = sys.stdin.buffer.read(4)
          if len(hdr) < 4:
              break
          n = struct.unpack(">I", hdr)[0]
          body = sys.stdin.buffer.read(n)
          if len(body) < n:
              break
          # Echo back as STATUS packet (0x04) with received length + type
          send(0x04, f"ack:{body[0]}:{len(body)}".encode())
      """
    )

    File.chmod!(tmp_script, 0o755)
    on_exit(fn -> File.rm(tmp_script) end)

    {:ok, pid} =
      DesktopStream.start(
        owner: self(),
        stream_key: {1, 42},
        helper_path: tmp_script
      )

    # Receive initial HELLO packet
    assert_receive {:unix_data, {1, 42}, hello_framed}, 3_000
    <<hlen::32-big, 0x01, hello_json::binary-size(hlen - 1)>> = hello_framed
    assert %{"codec" => "h264", "width" => 1280} = Jason.decode!(hello_json)

    # Send a split upstream mouse packet (type 0x12 + 10-byte payload = 11 bytes)
    upstream = <<11::32-big, 0x12, 6, 128::16-big, 256::16-big, 0, 0::16-big, 0::16-big>>
    <<part1::binary-size(5), part2::binary>> = upstream
    UnixStream.write(pid, part1)
    UnixStream.write(pid, part2)

    assert_receive {:unix_data, {1, 42}, ack_framed}, 3_000
    <<alen::32-big, 0x04, ack_body::binary-size(alen - 1)>> = ack_framed
    assert ack_body == "ack:18:11"

    UnixStream.close(pid)
    assert_receive {:unix_closed, {1, 42}, ^pid}, 2_000
  end
end
