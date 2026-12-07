defmodule TermbridgeRelay.UploadStreamTest do
  use ExUnit.Case, async: true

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
end
