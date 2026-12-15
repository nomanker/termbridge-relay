defmodule TermbridgeRelay.HerdrTunnelTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Herdr.{HostBridge, LocalProxy, Monitor}
  alias TermbridgeRelay.Protocol.Auth
  alias TermbridgeRelay.Tenants.Store

  setup_all do
    {:ok, server_pid} =
      Bandit.start_link(
        plug: TermbridgeRelay.Web.Router,
        ip: {127, 0, 0, 1},
        port: 0,
        scheme: :http,
        startup_log: false
      )

    Process.unlink(server_pid)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)

    on_exit(fn ->
      try do
        ThousandIsland.stop(server_pid)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, port: port}
  end

  setup do
    Store.clear_all()
    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    :ok
  end

  test "tunnels concurrent Unix domain socket streams and large payloads through a multi-tenant room",
       %{port: port} do
    # 1. Start a mock Herdr Unix socket server that prefixes "ECHO:" to each chunk
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    herdr_sock = "/tmp/tb-mock-herdr-#{suffix}.sock"
    proxy_sock = "/tmp/tb-proxy-herdr-#{suffix}.sock"
    _ = File.rm(herdr_sock)
    _ = File.rm(proxy_sock)

    {:ok, mock_listen} =
      :gen_tcp.listen(0, [
        :binary,
        {:ifaddr, {:local, String.to_charlist(herdr_sock)}},
        active: false
      ])

    mock_acceptor =
      spawn_link(fn ->
        accept_echo(mock_listen)
      end)

    on_exit(fn ->
      :gen_tcp.close(mock_listen)
      Process.exit(mock_acceptor, :normal)
      File.rm(herdr_sock)
      File.rm(proxy_sock)
    end)

    # 2. Boot HostBridge + LocalProxy against a fresh multi-tenant room
    secret = Auth.generate_secret()
    room_id = Auth.room_id_for_secret(secret)
    relay_url = "ws://127.0.0.1:#{port}/r/#{room_id}"

    {:ok, host_pid} =
      HostBridge.start_link(
        relay_url: relay_url,
        secret: secret,
        host_id: "mac-a",
        host_name: "Mac A",
        herdr_socket: herdr_sock,
        reconnect: false,
        notify: self()
      )

    assert_receive {:herdr_host_ready, ^host_pid, "mac-a"}, 3_000

    {:ok, proxy_pid} =
      LocalProxy.start_link(
        relay_url: relay_url,
        secret: secret,
        host_id: "mac-a",
        socket_path: proxy_sock,
        reconnect: false,
        notify: self()
      )

    assert_receive {:herdr_proxy_ready, ^proxy_pid, ^proxy_sock}, 3_000

    # 3. Open two concurrent connections to the proxy socket (just like native herdr does)
    {:ok, s1} =
      :gen_tcp.connect({:local, String.to_charlist(proxy_sock)}, 0, [:binary, active: false])

    {:ok, s2} =
      :gen_tcp.connect({:local, String.to_charlist(proxy_sock)}, 0, [:binary, active: false])

    :ok = :gen_tcp.send(s1, "hello-stream-1\n")
    :ok = :gen_tcp.send(s2, "hello-stream-2\n")

    assert recv_exact(s1, byte_size("hello-stream-1\n")) == "hello-stream-1\n"
    assert recv_exact(s2, byte_size("hello-stream-2\n")) == "hello-stream-2\n"

    # 4. Large binary payload (> 64 KiB chunk boundary) transfers intact (full-duplex)
    big = :crypto.strong_rand_bytes(150_000)
    sender = Task.async(fn -> :ok = :gen_tcp.send(s1, big) end)
    assert recv_exact(s1, byte_size(big)) == big
    Task.await(sender, 3_000)

    # 5. Half-close (SHUT_WR) RPC pattern (like `herdr api snapshot`): client sends
    # request, shuts down write half, and still receives full reply before EOF.
    {:ok, rpc} =
      :gen_tcp.connect({:local, String.to_charlist(proxy_sock)}, 0, [:binary, active: false])

    :ok = :gen_tcp.send(rpc, "snapshot-request\n")
    :ok = :gen_tcp.shutdown(rpc, :write)
    assert recv_exact(rpc, byte_size("snapshot-request\n")) == "snapshot-request\n"
    assert {:error, :closed} = :gen_tcp.recv(rpc, 0, 2_000)
    :gen_tcp.close(rpc)

    :gen_tcp.close(s1)
    :gen_tcp.close(s2)
    LocalProxy.stop(proxy_pid)
    GenServer.stop(host_pid, :normal)
  end

  test "Monitor observes empty room and receives live host updates when a Host joins", %{
    port: port
  } do
    secret = Auth.generate_secret()
    room_id = Auth.room_id_for_secret(secret)
    relay_url = "ws://127.0.0.1:#{port}/r/#{room_id}"

    {:ok, mon_pid} =
      Monitor.start_link(
        relay_url: relay_url,
        secret: secret,
        notify: self(),
        emit_stdout: false,
        reconnect: false
      )

    assert_receive {:monitor_event, %{"event" => "connecting"}}, 2_000
    assert_receive {:monitor_event, %{"event" => "connected"}}, 2_000
    assert_receive {:monitor_event, %{"event" => "hosts", "hosts" => []}}, 2_000

    {:ok, host_pid} =
      HostBridge.start_link(
        relay_url: relay_url,
        secret: secret,
        host_id: "mac-studio",
        host_name: "Mac Studio",
        herdr_socket: "/tmp/unused.sock",
        reconnect: false
      )

    assert_receive {:monitor_event,
                    %{
                      "event" => "hosts",
                      "hosts" => [%{"hostId" => "mac-studio", "name" => "Mac Studio"}]
                    }},
                   2_000

    GenServer.stop(host_pid, :normal)
    GenServer.stop(mon_pid, :normal)
  end

  test "dev preview carries HTTP upgrades and binary traffic over a loopback-only stream", %{
    port: port
  } do
    alias TermbridgeRelay.Protocol.Frame
    alias TermbridgeRelay.Test.WSClient

    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, {_, dev_port}} = :inet.sockname(listener)
    acceptor = spawn_link(fn -> accept_echo(listener) end)

    on_exit(fn ->
      :gen_tcp.close(listener)
      Process.exit(acceptor, :normal)
    end)

    secret = Auth.generate_secret()
    room = Auth.room_id_for_secret(secret)

    {:ok, host} =
      HostBridge.start_link(
        relay_url: "ws://127.0.0.1:#{port}/r/#{room}",
        secret: secret,
        host_id: "dev-mac",
        herdr_socket: "/tmp/unused.sock",
        reconnect: false,
        notify: self()
      )

    assert_receive {:herdr_host_ready, ^host, "dev-mac"}, 3_000
    {:ok, client} = WSClient.connect_room(port, secret)

    {:ok, client} =
      WSClient.send_binary(
        client,
        Frame.encode_control(%{
          "t" => "hello",
          "role" => "client",
          "hostId" => "dev-mac",
          "wantsHosts" => true
        })
      )

    {_, client} = recv_dev_frame(client)
    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_open(71, "dev:#{dev_port}"))
    assert {{:stream_open_ok, 71}, client} = recv_dev_frame(client)

    request =
      "GET /ws HTTP/1.1\r\nHost: localhost:#{dev_port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"

    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_data(71, request))
    assert {{:stream_data, 71, ^request}, client} = recv_dev_frame(client)
    binary = :crypto.strong_rand_bytes(40_000)
    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_data(71, binary))
    {received, client} = recv_dev_bytes(client, 71, byte_size(binary), <<>>)
    assert received == binary
    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_half_close(71))
    assert {{:stream_half_close, 71}, client} = recv_dev_frame(client)
    # End the completed stream before testing invalid destinations.
    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_close(71))

    client =
      Enum.reduce(
        ["dev:0", "dev:65536", "dev:-1", "dev:80@evil", "dev:localhost:80", "dev6:0"],
        client,
        fn target, client ->
          {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_open(72, target))
          assert {{:stream_error, 72, _}, client} = recv_dev_frame(client)
          client
        end
      )

    # Vite/Node can listen only on ::1 even when their printed URL is localhost.
    {:ok, v6_listener} =
      :gen_tcp.listen(0, [
        :inet6,
        :binary,
        ip: {0, 0, 0, 0, 0, 0, 0, 1},
        ipv6_v6only: true,
        active: false
      ])

    {:ok, {_, v6_port}} = :inet.sockname(v6_listener)
    v6_acceptor = spawn_link(fn -> accept_echo(v6_listener) end)

    on_exit(fn ->
      :gen_tcp.close(v6_listener)
      Process.exit(v6_acceptor, :normal)
    end)

    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_open(73, "dev:#{v6_port}"))
    assert {{:stream_open_ok, 73}, client} = recv_dev_frame(client)
    {:ok, client} = WSClient.send_binary(client, Frame.encode_stream_data(73, "ipv6-only"))
    assert {{:stream_data, 73, "ipv6-only"}, client} = recv_dev_frame(client)
    WSClient.close(client)
    GenServer.stop(host, :normal)
  end

  defp recv_dev_frame(client) do
    alias TermbridgeRelay.Test.WSClient
    alias TermbridgeRelay.Protocol.Frame
    {:ok, {:binary, bytes}, client} = WSClient.recv_frame(client)
    {:ok, frame} = Frame.decode_frame(bytes)

    case frame do
      {:stream_close, 71} -> recv_dev_frame(client)
      _ -> {frame, client}
    end
  end

  defp recv_dev_bytes(client, _id, size, acc) when byte_size(acc) == size, do: {acc, client}

  defp recv_dev_bytes(client, id, size, acc) do
    {{:stream_data, ^id, chunk}, client} = recv_dev_frame(client)
    recv_dev_bytes(client, id, size, acc <> chunk)
  end

  defp accept_echo(listen_socket) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, sock} ->
        pid =
          spawn(fn ->
            receive do
              :go -> echo_loop(sock)
            end
          end)

        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, :go)
        accept_echo(listen_socket)

      {:error, _} ->
        :ok
    end
  end

  defp echo_loop(sock) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} ->
        :ok = :gen_tcp.send(sock, data)
        echo_loop(sock)

      {:error, _} ->
        :gen_tcp.close(sock)
    end
  end

  defp recv_exact(sock, n), do: recv_exact(sock, n, <<>>)
  defp recv_exact(_sock, 0, acc), do: acc

  defp recv_exact(sock, remaining, acc) do
    case :gen_tcp.recv(sock, 0, 1_500) do
      {:ok, chunk} ->
        take = min(byte_size(chunk), remaining)
        <<part::binary-size(^take), _rest::binary>> = chunk
        recv_exact(sock, remaining - take, acc <> part)

      {:error, reason} ->
        flunk(
          "recv_exact failed with #{inspect(reason)} after receiving #{byte_size(acc)} bytes (remaining #{remaining})"
        )
    end
  end
end
