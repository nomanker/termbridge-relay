defmodule TermbridgeRelay.SmartRpcStreamTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Herdr.{SmartRpcStream, UnixStream}

  defp start_fake_herdr(response_fn) do
    sock_path =
      Path.join(System.tmp_dir!(), "tb-smart-test-#{:erlang.unique_integer([:positive])}.sock")

    _ = File.rm(sock_path)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        {:ifaddr, {:local, String.to_charlist(sock_path)}},
        {:active, false},
        {:reuseaddr, true}
      ])

    spawn_link(fn -> accept_loop(listen, response_fn) end)
    on_exit(fn ->
      :gen_tcp.close(listen)
      _ = File.rm(sock_path)
    end)

    sock_path
  end

  defp accept_loop(listen, response_fn) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        case :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, data} ->
            req = Jason.decode!(String.trim(data))
            resp = response_fn.(req)
            :gen_tcp.send(sock, Jason.encode!(resp) <> "\n")
            :gen_tcp.close(sock)

          _ ->
            :gen_tcp.close(sock)
        end

        accept_loop(listen, response_fn)

      _ ->
        :ok
    end
  end

  defp collect_stream(key, acc \\ <<>>) do
    receive do
      {:unix_data, ^key, chunk} -> collect_stream(key, acc <> chunk)
      {:unix_closed, ^key} -> acc
      {:unix_eof, ^key} -> collect_stream(key, acc)
    after
      2_000 -> flunk("timed out collecting smart rpc stream")
    end
  end

  test "returns gzipped response on miss and tiny not_modified on ETag match" do
    big_text = String.duplicate("Hello Herdr agent output line 1234567890\n", 400)

    sock_path =
      start_fake_herdr(fn req ->
        %{"id" => req["id"], "ok" => true, "result" => %{"read" => %{"text" => big_text, "revision" => 0}}}
      end)

    # First call (no ETag) -> gzipped payload
    key1 = {1, 1}
    {:ok, pid1} = SmartRpcStream.start_link(owner: self(), stream_key: key1, herdr_socket: sock_path)

    req1 =
      Jason.encode!(%{
        "req" => %{"id" => "m1", "method" => "pane.read", "params" => %{"pane_id" => "w9:p6"}},
        "gzip" => true
      }) <> "\n"

    UnixStream.write(pid1, req1)
    UnixStream.half_close(pid1)

    raw1 = collect_stream(key1)
    [header1_bin, gz_body] = :binary.split(raw1, "\n")
    header1 = Jason.decode!(header1_bin)
    assert header1["not_modified"] == false
    assert header1["gzip"] == true
    assert is_binary(header1["etag"]) and byte_size(header1["etag"]) == 16
    assert byte_size(gz_body) < 1000

    inflated = :zlib.gunzip(gz_body) |> Jason.decode!()
    assert inflated["result"]["read"]["text"] == big_text

    # Second call with different request id ("m2") and matching if_none_match -> tiny not_modified
    key2 = {1, 2}
    {:ok, pid2} = SmartRpcStream.start_link(owner: self(), stream_key: key2, herdr_socket: sock_path)

    req2 =
      Jason.encode!(%{
        "req" => %{"id" => "m2", "method" => "pane.read", "params" => %{"pane_id" => "w9:p6"}},
        "if_none_match" => header1["etag"],
        "gzip" => true
      }) <> "\n"

    UnixStream.write(pid2, req2)
    UnixStream.half_close(pid2)

    raw2 = collect_stream(key2)
    assert byte_size(raw2) < 80
    header2 = Jason.decode!(String.trim(raw2))
    assert header2["not_modified"] == true
    assert header2["etag"] == header1["etag"]
  end
end
