defmodule TermbridgeRelay.Herdr.FsStreamTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Herdr.FsStream

  setup do
    tmp = Path.join(System.tmp_dir!(), "tb-fs-test-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "sub/nested"))
    File.mkdir_p!(Path.join(tmp, ".ssh"))
    File.write!(Path.join(tmp, "README.md"), "# Hello Termbridge\nLine 2\n")
    File.write!(Path.join(tmp, "sub/app.kt"), "fun main() = println(\"ok\")\n")
    File.write!(Path.join(tmp, ".hidden.txt"), "secret-ish hidden")
    File.write!(Path.join(tmp, ".env"), "API_KEY=nope")
    File.write!(Path.join(tmp, ".ssh/id_rsa"), "PRIVATE")
    File.write!(Path.join(tmp, "bin.dat"), <<0, 1, 2, 3, 255, 0, 99>>)

    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  test "lists directory entries sorted dirs-first and filters hidden by default", %{tmp: tmp} do
    res = FsStream.list_dir(tmp, show_hidden: false, sort: "name")
    assert res["ok"] == true
    assert res["path"] == tmp
    names = Enum.map(res["entries"], & &1["name"])
    assert names == ["sub", "bin.dat", "README.md"]

    res_hidden = FsStream.list_dir(tmp, show_hidden: true, sort: "name")
    hidden_map = Map.new(res_hidden["entries"], &{&1["name"], &1})
    assert hidden_map[".env"]["private"] == true
    assert hidden_map[".ssh"]["private"] == true
    assert hidden_map[".hidden.txt"]["hidden"] == true
  end

  test "blocks listing private directory and previewing private files", %{tmp: tmp} do
    assert %{"ok" => false} = FsStream.list_dir(Path.join(tmp, ".ssh"))
    assert %{"ok" => false} = FsStream.preview_file(Path.join(tmp, ".env"))
    assert %{"ok" => false} = FsStream.preview_file(Path.join(tmp, ".ssh/id_rsa"))
  end

  test "searches subdirectories skipping private entries", %{tmp: tmp} do
    res = FsStream.search_dir(tmp, "app", show_hidden: true)
    assert res["ok"] == true
    rels = Enum.map(res["entries"], & &1["rel"])
    assert rels == ["sub/app.kt"]

    env_res = FsStream.search_dir(tmp, "env", show_hidden: true)
    assert env_res["entries"] == []
  end

  test "previews text and detects binary files", %{tmp: tmp} do
    text_res = FsStream.preview_file(Path.join(tmp, "README.md"), max_bytes: 1024)
    assert text_res["ok"] == true
    assert text_res["kind"] == "text"
    assert text_res["truncated"] == false
    assert text_res["content"] =~ "# Hello Termbridge"

    trunc_res = FsStream.preview_file(Path.join(tmp, "README.md"), max_bytes: 6)
    assert trunc_res["ok"] == true
    assert trunc_res["truncated"] == true
    assert trunc_res["content"] == "# Hell"

    bin_res = FsStream.preview_file(Path.join(tmp, "bin.dat"))
    assert bin_res["ok"] == true
    assert bin_res["kind"] == "binary"
  end

  test "GenServer wire framing returns gzipped smart response", %{tmp: tmp} do
    {:ok, pid} = FsStream.start_link(owner: self(), stream_key: {1, 9})
    req = Jason.encode!(%{"action" => "list", "path" => tmp, "gzip" => true}) <> "\n"
    GenServer.cast(pid, {:write, req})
    GenServer.cast(pid, :half_close)

    raw = collect_stream_data({1, 9}, <<>>)
    [hdr_line, body] = :binary.split(raw, "\n")
    hdr = Jason.decode!(hdr_line)
    assert hdr["ok"] == true

    json =
      if hdr["gzip"] do
        :zlib.gunzip(body)
      else
        body
      end

    parsed = Jason.decode!(json)
    assert parsed["ok"] == true
    assert Enum.any?(parsed["entries"], &(&1["name"] == "README.md"))
  end

  defp collect_stream_data(key, acc) do
    receive do
      {:unix_data, ^key, chunk} -> collect_stream_data(key, acc <> chunk)
      {:unix_closed, ^key} -> acc
    after
      2_000 -> flunk("timed out waiting for fs stream close")
    end
  end
end
