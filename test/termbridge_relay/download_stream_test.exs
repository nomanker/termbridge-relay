defmodule TermbridgeRelay.DownloadStreamTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Herdr.DownloadStream

  test "streams a regular file with JSON metadata header and raw bytes" do
    dir = Path.join(System.tmp_dir!(), "tb-dl-test-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    file = Path.join(dir, "sample.txt")
    content = "hello from remote mac!\nline 2\n"
    File.write!(file, content)

    {:ok, pid} = DownloadStream.start_link(owner: self(), stream_key: {1, 7})
    GenServer.cast(pid, {:write, Jason.encode!(%{"path" => file}) <> "\n"})
    GenServer.cast(pid, :half_close)

    assert_receive {:unix_data, {1, 7}, header_line}, 1_000
    meta = header_line |> String.trim() |> Jason.decode!()
    assert meta["ok"] == true
    assert meta["name"] == "sample.txt"
    assert meta["size"] == byte_size(content)
    assert meta["mime"] == "text/plain"

    assert_receive {:unix_data, {1, 7}, body}, 1_000
    assert body == content
    assert_receive {:unix_eof, {1, 7}}, 1_000
    assert_receive {:unix_closed, {1, 7}}, 1_000
  end

  test "blocks private/secret files like .env, .ssh, and keystores" do
    assert DownloadStream.private_path?("/Users/dev/.ssh/id_ed25519")
    assert DownloadStream.private_path?("/Users/dev/project/.env")
    assert DownloadStream.private_path?("/Users/dev/project/.env.production")
    assert DownloadStream.private_path?("/Users/dev/.config/termbridge-relay/android-signing.jks")
    assert DownloadStream.private_path?("/Users/dev/tls-key.pem")
    refute DownloadStream.private_path?("/Users/dev/workspace/demo/output.mp4")

    dir = Path.join(System.tmp_dir!(), "tb-dl-priv-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    env_file = Path.join(dir, ".env")
    File.write!(env_file, "SECRET=123")

    {:ok, pid} = DownloadStream.start_link(owner: self(), stream_key: {2, 1})
    GenServer.cast(pid, {:write, Jason.encode!(%{"path" => env_file}) <> "\n"})
    GenServer.cast(pid, :half_close)

    assert_receive {:unix_data, {2, 1}, err_line}, 1_000
    resp = err_line |> String.trim() |> Jason.decode!()
    assert resp["ok"] == false
    assert resp["error"] =~ "private"
  end
end
