defmodule TermbridgeRelay.UploadStreamTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Herdr.UploadStream

  @png_sample <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03>>
  @jpg_sample <<0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, "JFIF", 0x00>>

  test "saves verified PNG image to upload dir with 0600 permissions" do
    dir = Path.join(System.tmp_dir!(), "tb-upload-test-#{:erlang.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = UploadStream.start_link(owner: self(), stream_key: {1, 42}, upload_dir: dir)
    GenServer.cast(pid, {:write, ~s({"mime":"image/png"}\n)})
    GenServer.cast(pid, {:write, @png_sample})
    GenServer.cast(pid, :half_close)

    assert_receive {:unix_data, {1, 42}, json_line}, 1_000
    assert_receive {:unix_eof, {1, 42}}, 1_000
    assert_receive {:unix_closed, {1, 42}}, 1_000

    resp = Jason.decode!(json_line)
    assert resp["ok"] == true
    assert resp["bytes"] == byte_size(@png_sample)
    assert String.starts_with?(resp["path"], dir)
    assert String.ends_with?(resp["path"], ".png")
    assert File.read!(resp["path"]) == @png_sample
  end

  test "saves verified JPEG image when header and body arrive in one chunk" do
    dir = Path.join(System.tmp_dir!(), "tb-upload-test-#{:erlang.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = UploadStream.start_link(owner: self(), stream_key: {2, 9}, upload_dir: dir)
    GenServer.cast(pid, {:write, "{}\n" <> @jpg_sample})
    GenServer.cast(pid, :half_close)

    assert_receive {:unix_data, {2, 9}, json_line}, 1_000
    resp = Jason.decode!(json_line)
    assert resp["ok"] == true
    assert String.ends_with?(resp["path"], ".jpg")
    assert File.read!(resp["path"]) == @jpg_sample
  end

  test "rejects non-image payloads" do
    dir = Path.join(System.tmp_dir!(), "tb-upload-test-#{:erlang.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = UploadStream.start_link(owner: self(), stream_key: {3, 1}, upload_dir: dir)
    GenServer.cast(pid, {:write, "{}\n#!/bin/sh\nrm -rf /\n"})
    GenServer.cast(pid, :half_close)

    assert_receive {:unix_data, {3, 1}, json_line}, 1_000
    resp = Jason.decode!(json_line)
    assert resp["ok"] == false
    assert resp["error"] =~ "unsupported image format"
  end

  test "rejects oversized uploads" do
    dir = Path.join(System.tmp_dir!(), "tb-upload-test-#{:erlang.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} =
      UploadStream.start_link(owner: self(), stream_key: {4, 1}, upload_dir: dir, max_bytes: 16)

    GenServer.cast(pid, {:write, "{}\n" <> @png_sample <> @png_sample})
    GenServer.cast(pid, :half_close)

    assert_receive {:unix_data, {4, 1}, json_line}, 1_000
    resp = Jason.decode!(json_line)
    assert resp["ok"] == false
    assert resp["error"] =~ "exceeds max size"
  end

  test "UploadClient uploads image through HostBridge and injects remote path into focused pane" do
    alias TermbridgeRelay.Herdr.{HostBridge, UploadClient}
    alias TermbridgeRelay.Protocol.Auth

    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    secret = Auth.generate_secret()
    {:ok, server_pid} =
      Bandit.start_link(
        plug: TermbridgeRelay.Web.Router,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    Process.unlink(server_pid)

    on_exit(fn ->
      try do
        ThousandIsland.stop(server_pid)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)
    room_id = TermbridgeRelay.Protocol.Auth.room_id_for_secret(secret)
    relay_url = "ws://127.0.0.1:#{port}/r/#{room_id}"

    tmp_dir = Path.join(System.tmp_dir!(), "tb-upload-e2e-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    sock_path = Path.join(tmp_dir, "herdr.sock")
    upload_dir = Path.join(tmp_dir, "uploads")
    src_file = Path.join(tmp_dir, "clip.png")
    File.write!(src_file, @png_sample)

    prev_upload_dir = System.get_env("TB_UPLOAD_DIR")
    System.put_env("TB_UPLOAD_DIR", upload_dir)

    on_exit(fn ->
      if prev_upload_dir, do: System.put_env("TB_UPLOAD_DIR", prev_upload_dir), else: System.delete_env("TB_UPLOAD_DIR")
    end)

    # Start a mock Herdr Unix socket server recording pane.send_input calls
    parent = self()
    {:ok, listen_sock} =
      :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, String.to_charlist(sock_path)}}, active: false])

    mock_pid =
      spawn_link(fn ->
        accept_loop = fn loop ->
          case :gen_tcp.accept(listen_sock, 5_000) do
            {:ok, conn} ->
              {:ok, data} = :gen_tcp.recv(conn, 0, 2_000)
              req = data |> String.trim() |> Jason.decode!()

              reply =
                case req["method"] do
                  "session.snapshot" ->
                    %{
                      "id" => req["id"],
                      "ok" => true,
                      "result" => %{
                        "snapshot" => %{
                          "protocol" => 2,
                          "focused_pane_id" => "w9:p6",
                          "panes" => [%{"pane_id" => "w9:p6", "focused" => true}]
                        }
                      }
                    }

                  "pane.send_input" ->
                    send(parent, {:herdr_send_input, req["params"]})
                    %{"id" => req["id"], "ok" => true, "result" => %{}}
                end

              :ok = :gen_tcp.send(conn, Jason.encode!(reply) <> "\n")
              :gen_tcp.close(conn)
              loop.(loop)

            _ ->
              :ok
          end
        end

        accept_loop.(accept_loop)
      end)

    on_exit(fn ->
      Process.exit(mock_pid, :kill)
      :gen_tcp.close(listen_sock)
    end)

    {:ok, bridge_pid} =
      HostBridge.start_link(
        relay_url: relay_url,
        secret: secret,
        host_id: "herdr-upload-e2e",
        host_name: "Test Mac",
        herdr_socket: sock_path,
        notify: self()
      )

    on_exit(fn ->
      if Process.alive?(bridge_pid), do: GenServer.stop(bridge_pid)
    end)

    assert_receive {:herdr_host_ready, ^bridge_pid, "herdr-upload-e2e"}, 3_000

    assert {:ok, res} =
             UploadClient.upload_and_paste(
               relay_url: relay_url,
               secret: secret,
               host_id: "herdr-upload-e2e",
               file_path: src_file,
               paste: true
             )

    assert res.pasted == true
    assert res.pane_id == "w9:p6"
    assert String.starts_with?(res.path, upload_dir)
    assert File.read!(res.path) == @png_sample

    assert_receive {:herdr_send_input, %{"pane_id" => "w9:p6", "text" => sent_text}}, 2_000
    assert sent_text == res.path <> " "
  end
end
