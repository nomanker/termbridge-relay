defmodule TermbridgeRelay.RelayWSTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Protocol.{Auth, CloseCode, Frame}
  alias TermbridgeRelay.Tenants.Store
  alias TermbridgeRelay.Test.WSClient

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
    prev_mode = Application.get_env(:termbridge_relay, :tenant_mode, :open)
    prev_secret = Application.get_env(:termbridge_relay, :secret)
    prev_timeout = Application.get_env(:termbridge_relay, :handshake_timeout_ms, 5_000)

    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    Application.put_env(:termbridge_relay, :secret, nil)
    Application.put_env(:termbridge_relay, :handshake_timeout_ms, 5_000)
    Store.clear_all()

    on_exit(fn ->
      Application.put_env(:termbridge_relay, :tenant_mode, prev_mode)
      Application.put_env(:termbridge_relay, :secret, prev_secret)
      Application.put_env(:termbridge_relay, :handshake_timeout_ms, prev_timeout)
      Store.clear_all()
    end)

    :ok
  end

  test "serves /.well-known/termbridge, /health, and 426 on plain HTTP room path", %{port: port} do
    {:ok, 200, headers, body} = WSClient.http_request(port, "GET", "/.well-known/termbridge")
    assert Enum.any?(headers, fn {k, v} -> String.downcase(k) == "x-termbridge-service" and v == "relay-v1" end)
    assert Jason.decode!(body) == %{"service" => "termbridge", "version" => 1, "transport" => "websocket"}

    {:ok, 200, _headers, ""} = WSClient.http_request(port, "HEAD", "/.well-known/termbridge")

    {:ok, 200, _headers, health_body} = WSClient.http_request(port, "GET", "/health")
    health = Jason.decode!(health_body)
    assert health["service"] == "termbridge-relay"
    assert health["mode"] == "hosted"
    assert health["tenant_mode"] == "open"

    room_id = Auth.room_id_for_secret(Auth.generate_secret())
    {:ok, 426, _, _} = WSClient.http_request(port, "GET", "/r/#{room_id}")
  end

  test "rejects missing or mismatched room keys before WebSocket upgrade", %{port: port} do
    secret = "termbridge-test-secret-with-32-characters"
    room_id = Auth.room_id_for_secret(secret)

    assert {:http_error, 403, _} = WSClient.connect(port, "/r/#{room_id}")

    assert {:http_error, 403, _} =
             WSClient.connect(port, "/r/#{room_id}", [{"x-termbridge-room-key", secret <> "-wrong"}])
  end

  test "rejects wrong HMAC auth_response with error frame and 4001 close code", %{port: port} do
    secret = Auth.generate_secret()
    room_id = Auth.room_id_for_secret(secret)

    {:ok, ws} = WSClient.connect(port, "/r/#{room_id}", [{"x-termbridge-room-key", secret}])
    {:ok, {:binary, _challenge}, ws} = WSClient.recv_frame(ws)

    {:ok, ws} =
      WSClient.send_binary(
        ws,
        Frame.encode_control(%{"t" => "auth_response", "mac" => String.duplicate("0", 64)})
      )

    {:ok, {:binary, err_bin}, ws} = WSClient.recv_frame(ws)
    assert {:ok, {:control, %{"t" => "error", "message" => msg}}} = Frame.decode_frame(err_bin)
    assert msg =~ "wrong password"

    assert {:ok, {:close, code, _reason}, ws} = WSClient.recv_frame(ws)
    assert code == CloseCode.auth_failed()
    WSClient.close(ws)
  end

  test "registers a host, forwards binary frames in both directions, and isolates rooms", %{port: port} do
    secret_a = Auth.generate_secret()
    secret_b = Auth.generate_secret()

    {:ok, host} = WSClient.connect_room(port, secret_a)

    {:ok, host} =
      WSClient.send_binary(
        host,
        Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "mac-mini", "name" => "Mac mini"})
      )

    {:ok, {:binary, reg_env}, host} = WSClient.recv_frame(host)
    assert {:ok, 0, reg_frame} = Frame.decode_envelope(reg_env)
    assert {:ok, {:control, %{"t" => "host_register_ok"}}} = Frame.decode_frame(reg_frame)

    # Client in room B cannot see host in room A
    {:ok, wrong_room_client} = WSClient.connect_room(port, secret_b)

    {:ok, wrong_room_client} =
      WSClient.send_binary(
        wrong_room_client,
        Frame.encode_control(%{"t" => "hello", "role" => "client", "hostId" => "mac-mini"})
      )

    {:ok, {:binary, err_bin}, wrong_room_client} = WSClient.recv_frame(wrong_room_client)
    assert {:ok, {:control, %{"t" => "error", "message" => "host not found: mac-mini"}}} =
             Frame.decode_frame(err_bin)

    assert {:ok, {:close, code, _}, wrong_room_client} = WSClient.recv_frame(wrong_room_client)
    assert code == CloseCode.host_not_found()
    WSClient.close(wrong_room_client)

    # Client in room A connects and exchanges control + raw PTY frames
    {:ok, client} = WSClient.connect_room(port, secret_a)

    {:ok, client} =
      WSClient.send_binary(
        client,
        Frame.encode_control(%{"t" => "hello", "role" => "client", "hostId" => "mac-mini"})
      )

    {:ok, {:binary, conn_env}, host} = WSClient.recv_frame(host)
    assert {:ok, client_id, conn_frame} = Frame.decode_envelope(conn_env)
    assert client_id > 0
    assert {:ok, {:control, %{"t" => "client_connect"}}} = Frame.decode_frame(conn_frame)

    # Client -> Host
    {:ok, client} = WSClient.send_binary(client, Frame.encode_pty_in(3, "echo hi\r"))
    {:ok, {:binary, fwd_in}, host} = WSClient.recv_frame(host)
    assert {:ok, ^client_id, in_frame} = Frame.decode_envelope(fwd_in)
    assert {:ok, {:pty_in, 3, "echo hi\r"}} = Frame.decode_frame(in_frame)

    # Host -> unknown client_id is ignored, then valid client_id arrives
    {:ok, host} =
      WSClient.send_binary(host, Frame.encode_envelope(999_999, Frame.encode_pty_out(3, "drop")))

    {:ok, host} =
      WSClient.send_binary(host, Frame.encode_envelope(client_id, Frame.encode_pty_out(3, "hi\r\n")))

    {:ok, {:binary, out_frame}, client} = WSClient.recv_frame(client)
    assert {:ok, {:pty_out, 3, "hi\r\n"}} = Frame.decode_frame(out_frame)

    # Client closes -> Host receives client_disconnect
    WSClient.close(client)
    {:ok, {:binary, disc_env}, host} = WSClient.recv_frame(host)
    assert {:ok, ^client_id, disc_frame} = Frame.decode_envelope(disc_env)
    assert {:ok, {:control, %{"t" => "client_disconnect"}}} = Frame.decode_frame(disc_frame)

    WSClient.close(host)
  end

  test "supports authenticated read-only topology observer when no hosts are online", %{port: port} do
    secret = Auth.generate_secret()
    {:ok, obs} = WSClient.connect_room(port, secret)

    {:ok, obs} =
      WSClient.send_binary(
        obs,
        Frame.encode_control(%{
          "t" => "hello",
          "role" => "client",
          "hostId" => "",
          "wantsHosts" => true,
          "wantsTopology" => true
        })
      )

    {:ok, {:binary, roster_bin}, obs} = WSClient.recv_frame(obs)
    assert {:ok, {:control, %{"t" => "host_list_result", "hosts" => [], "selectedHostId" => ""}}} =
             Frame.decode_frame(roster_bin)

    {:ok, {:binary, topo_bin}, obs} = WSClient.recv_frame(obs)
    assert {:ok, {:control, %{"t" => "relay_topology", "nodes" => nodes}}} = Frame.decode_frame(topo_bin)
    refute Enum.any?(nodes, &(&1["role"] == "host"))

    # Trying to forward a command from observer returns error and closes
    {:ok, obs} = WSClient.send_binary(obs, Frame.encode_control(%{"t" => "session_list"}))
    {:ok, {:binary, err_bin}, obs} = WSClient.recv_frame(obs)
    assert {:ok, {:control, %{"t" => "error"}}} = Frame.decode_frame(err_bin)
    WSClient.close(obs)
  end

  test "enforces replaceExisting=false, hostInstanceId recovery, and topology grouping", %{port: port} do
    secret = Auth.generate_secret()
    instance = "33333333-3333-4333-8333-333333333333"
    client_instance = "22222222-2222-4222-8222-222222222222"

    {:ok, host} = WSClient.connect_room(port, secret)

    {:ok, host} =
      WSClient.send_binary(
        host,
        Frame.encode_control(%{
          "t" => "hello",
          "role" => "host",
          "hostId" => "topo-host",
          "name" => "Mac",
          "wantsTopology" => true,
          "replaceExisting" => false,
          "hostInstanceId" => instance
        })
      )

    {:ok, {:binary, _ok}, host} = WSClient.recv_frame(host)

    # Two client sockets with same clientInstanceId should be grouped into connections: 2
    {:ok, c1} = WSClient.connect_room(port, secret)
    {:ok, c1} =
      WSClient.send_binary(
        c1,
        Frame.encode_control(%{
          "t" => "hello",
          "role" => "client",
          "hostId" => "topo-host",
          "name" => "Desktop",
          "wantsTopology" => true,
          "clientInstanceId" => client_instance
        })
      )

    {:ok, c2} = WSClient.connect_room(port, secret)
    {:ok, c2} =
      WSClient.send_binary(
        c2,
        Frame.encode_control(%{
          "t" => "hello",
          "role" => "client",
          "hostId" => "topo-host",
          "name" => "Desktop",
          "wantsTopology" => true,
          "clientInstanceId" => client_instance
        })
      )

    topo = wait_for_topology(c2, fn msg ->
      Enum.any?(msg["nodes"], &(&1["role"] == "client" and &1["connections"] == 2))
    end)

    assert length(topo["nodes"]) == 3
    assert length(topo["edges"]) == 2
    assert topo["selfNodeId"] == "client:" <> client_instance
    assert topo["selectedHostId"] == "topo-host"
    refute Jason.encode!(topo) =~ secret

    # Duplicate host with replaceExisting=false and no matching instance is rejected without disturbing host
    {:ok, dup} = WSClient.connect_room(port, secret)

    {:ok, dup} =
      WSClient.send_binary(
        dup,
        Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "topo-host", "replaceExisting" => false})
      )

    {:ok, {:binary, dup_err}, dup} = WSClient.recv_frame(dup)
    assert {:ok, {:control, %{"t" => "error", "message" => "host already registered"}}} =
             Frame.decode_frame(dup_err)

    assert {:ok, {:close, code, _}, dup} = WSClient.recv_frame(dup)
    assert code == CloseCode.replaced()
    WSClient.close(dup)

    # Same hostInstanceId CAN replace its own stale registration
    {:ok, repl} = WSClient.connect_room(port, secret)

    {:ok, repl} =
      WSClient.send_binary(
        repl,
        Frame.encode_control(%{
          "t" => "hello",
          "role" => "host",
          "hostId" => "topo-host",
          "name" => "Replacement",
          "replaceExisting" => false,
          "hostInstanceId" => instance
        })
      )

    {:ok, {:binary, repl_ok}, repl} = WSClient.recv_frame(repl)
    assert {:ok, 0, ok_frame} = Frame.decode_envelope(repl_ok)
    assert {:ok, {:control, %{"t" => "host_register_ok"}}} = Frame.decode_frame(ok_frame)

    WSClient.close(repl)
    WSClient.close(host)
    WSClient.close(c1)
    WSClient.close(c2)
  end

  test "enforces per-tenant quotas (max_hosts, max_clients, max_frame_bytes) and managed mode", %{port: port} do
    Application.put_env(:termbridge_relay, :tenant_mode, :managed)
    unregistered_secret = Auth.generate_secret()
    unregistered_room = Auth.room_id_for_secret(unregistered_secret)

    # Unregistered room rejected in managed mode
    assert {:http_error, 403, _} =
             WSClient.connect(port, "/r/#{unregistered_room}", [
               {"x-termbridge-room-key", unregistered_secret}
             ])

    # Register a tenant with tight quotas
    {:ok, %{secret: secret}} =
      Store.create_generated_tenant(%{
        label: "Tight Quota",
        quotas: %{max_hosts: 1, max_clients: 1, max_frame_bytes: 128}
      })

    {:ok, h1} = WSClient.connect_room(port, secret)

    {:ok, h1} =
      WSClient.send_binary(
        h1,
        Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "h1"})
      )

    {:ok, {:binary, _}, h1} = WSClient.recv_frame(h1)

    # Second host hits max_hosts=1 -> 4008
    {:ok, h2} = WSClient.connect_room(port, secret)

    {:ok, h2} =
      WSClient.send_binary(
        h2,
        Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "h2"})
      )

    {:ok, {:binary, h2_err}, h2} = WSClient.recv_frame(h2)
    assert {:ok, {:control, %{"t" => "error", "message" => msg}}} = Frame.decode_frame(h2_err)
    assert msg =~ "host limit"
    assert {:ok, {:close, code, _}, h2} = WSClient.recv_frame(h2)
    assert code == CloseCode.quota_exceeded()
    WSClient.close(h2)

    # First client connects
    {:ok, c1} = WSClient.connect_room(port, secret)

    {:ok, c1} =
      WSClient.send_binary(
        c1,
        Frame.encode_control(%{"t" => "hello", "role" => "client", "hostId" => "h1"})
      )

    {:ok, {:binary, _conn}, h1} = WSClient.recv_frame(h1)

    # Second client hits max_clients=1 -> 4008
    {:ok, c2} = WSClient.connect_room(port, secret)

    {:ok, c2} =
      WSClient.send_binary(
        c2,
        Frame.encode_control(%{"t" => "hello", "role" => "client", "hostId" => "h1"})
      )

    {:ok, {:binary, c2_err}, c2} = WSClient.recv_frame(c2)
    assert {:ok, {:control, %{"t" => "error", "message" => msg2}}} = Frame.decode_frame(c2_err)
    assert msg2 =~ "client limit"
    assert {:ok, {:close, code2, _}, c2} = WSClient.recv_frame(c2)
    assert code2 == CloseCode.quota_exceeded()
    WSClient.close(c2)

    # Oversized frame hits max_frame_bytes=128 -> 4008
    {:ok, c1} = WSClient.send_binary(c1, Frame.encode_pty_in(1, String.duplicate("x", 200)))
    {:ok, {:binary, size_err}, c1} = WSClient.recv_frame(c1)
    assert {:ok, {:control, %{"t" => "error", "message" => msg3}}} = Frame.decode_frame(size_err)
    assert msg3 =~ "max size"
    assert {:ok, {:close, code3, _}, c1} = WSClient.recv_frame(c1)
    assert code3 == CloseCode.quota_exceeded()

    WSClient.close(c1)
    WSClient.close(h1)
  end

  test "supports private single-tenant root endpoint / with optional TB_SECRET", %{port: port} do
    Application.put_env(:termbridge_relay, :secret, "private-root-password")

    {:ok, ws} = WSClient.connect(port, "/")
    {:ok, {:binary, challenge_bin}, ws} = WSClient.recv_frame(ws)
    assert {:ok, {:control, %{"t" => "auth_challenge", "nonce" => nonce, "required" => true}}} =
             Frame.decode_frame(challenge_bin)

    {:ok, ws} =
      WSClient.send_binary(
        ws,
        Frame.encode_control(%{"t" => "auth_response", "mac" => Auth.hmac_hex("private-root-password", nonce)})
      )

    {:ok, ws} =
      WSClient.send_binary(
        ws,
        Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "root-mac"})
      )

    {:ok, {:binary, reg_env}, ws} = WSClient.recv_frame(ws)
    assert {:ok, 0, reg_frame} = Frame.decode_envelope(reg_env)
    assert {:ok, {:control, %{"t" => "host_register_ok"}}} = Frame.decode_frame(reg_frame)
    WSClient.close(ws)
  end

  test "closes idle unauthenticated connections after handshake_timeout_ms", %{port: port} do
    Application.put_env(:termbridge_relay, :handshake_timeout_ms, 80)
    secret = Auth.generate_secret()
    room_id = Auth.room_id_for_secret(secret)

    {:ok, ws} = WSClient.connect(port, "/r/#{room_id}", [{"x-termbridge-room-key", secret}])
    {:ok, {:binary, _challenge}, ws} = WSClient.recv_frame(ws)

    # Do nothing — should time out with error + 4002
    {:ok, {:binary, err_bin}, ws} = WSClient.recv_frame(ws, 1_000)
    assert {:ok, {:control, %{"t" => "error", "message" => "handshake timeout"}}} =
             Frame.decode_frame(err_bin)

    assert {:ok, {:close, code, _}, ws} = WSClient.recv_frame(ws, 1_000)
    assert code == CloseCode.bad_handshake()
    WSClient.close(ws)
  end

  defp wait_for_topology(client, predicate, attempts \\ 15)

  defp wait_for_topology(_client, _predicate, 0) do
    flunk("timed out waiting for expected relay_topology snapshot")
  end

  defp wait_for_topology(client, predicate, attempts) do
    case WSClient.recv_frame(client, 1_000) do
      {:ok, {:binary, bin}, next_client} ->
        case Frame.decode_frame(bin) do
          {:ok, {:control, %{"t" => "relay_topology"} = msg}} ->
            if predicate.(msg), do: msg, else: wait_for_topology(next_client, predicate, attempts - 1)

          _ ->
            wait_for_topology(next_client, predicate, attempts - 1)
        end

      other ->
        flunk("unexpected frame while waiting for topology: #{inspect(other)}")
    end
  end
end
