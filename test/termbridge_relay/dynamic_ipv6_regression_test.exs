defmodule TermbridgeRelay.DynamicIpv6RegressionTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Herdr.{CliDaemon, HostBridge, Monitor}
  alias TermbridgeRelay.Protocol.Auth
  alias TermbridgeRelay.Redaction
  alias TermbridgeRelay.Transport.RelayClient

  defmodule DiscoveryPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      expected_token = Keyword.fetch!(opts, :token)
      ip = Keyword.fetch!(opts, :ip)
      counter = Keyword.fetch!(opts, :counter)

      case get_req_header(conn, "authorization") do
        ["Bearer " <> ^expected_token] ->
          :atomics.add(counter, 1, 1)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ip" => ip}))

        _ ->
          send_resp(conn, 401, "unauthorized")
      end
    end
  end

  defp generate_self_signed_tls! do
    dir = Path.join(System.tmp_dir!(), "tb-tls-test-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    key_path = Path.join(dir, "server.key")
    cert_path = Path.join(dir, "server.crt")

    {_out, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-keyout",
          key_path,
          "-out",
          cert_path,
          "-days",
          "1",
          "-nodes",
          "-subj",
          "/CN=localhost"
        ],
        stderr_to_stdout: true
      )

    pem = File.read!(cert_path)
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    pin = :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)

    on_exit(fn -> File.rm_rf(dir) end)
    {cert_path, key_path, pin}
  end

  defp unix_rpc(socket_path, payload) do
    {:ok, sock} =
      :gen_tcp.connect({:local, String.to_charlist(socket_path)}, 0, [
        :binary,
        active: false,
        packet: :line
      ])

    try do
      :ok = :gen_tcp.send(sock, Jason.encode!(payload) <> "\n")
      {:ok, line} = :gen_tcp.recv(sock, 0, 5_000)
      Jason.decode!(String.trim(line))
    after
      :gen_tcp.close(sock)
    end
  end

  test "RelayClient resolves IPv4, IPv6, IPv4-mapped IPv6, and DNS targets and formats Host header" do
    assert {{127, 0, 0, 1}, [:inet], true} = RelayClient.resolve_connect_target("127.0.0.1")

    assert {{0, 0, 0, 0, 0, 0, 0, 1}, [:inet6], true} =
             RelayClient.resolve_connect_target("::1")

    assert {{0, 0, 0, 0, 0, 65535, 32512, 1}, [:inet6], true} =
             RelayClient.resolve_connect_target("::ffff:127.0.0.1")

    assert {{0, 0, 0, 0, 0, 65535, 32512, 1}, [:inet6], true} =
             RelayClient.resolve_connect_target("[::ffff:127.0.0.1]")

    assert {~c"relay.example.com", [], false} =
             RelayClient.resolve_connect_target("relay.example.com")

    assert RelayClient.format_host_header("::ffff:127.0.0.1", 7400) == "[::ffff:127.0.0.1]:7400"
    assert RelayClient.format_host_header("::1", 7400) == "[::1]:7400"
    assert RelayClient.format_host_header("127.0.0.1", 7400) == "127.0.0.1:7400"
    assert RelayClient.format_host_header("relay.example.com", 443) == "relay.example.com:443"
  end

  test "RelayClient connects to pure IPv6 [::1] relay listener" do
    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    secret = Auth.generate_secret()

    {:ok, server_pid} =
      Bandit.start_link(
        plug: TermbridgeRelay.Web.Router,
        port: 0,
        ip: {0, 0, 0, 0, 0, 0, 0, 1},
        thousand_island_options: [transport_options: [:inet6]],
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
    room_id = Auth.room_id_for_secret(secret)
    relay_url = "ws://[::1]:#{port}/r/#{room_id}"

    {:ok, client_pid} =
      RelayClient.start_link(
        owner: self(),
        relay_url: relay_url,
        secret: secret,
        hello: %{
          "t" => "hello",
          "role" => "client",
          "hostId" => "",
          "name" => "IPv6 Test Client",
          "wantsHosts" => true,
          "wantsTopology" => false,
          "clientInstanceId" => Auth.random_uuid()
        },
        reconnect: false
      )

    on_exit(fn -> RelayClient.close(client_pid) end)
    assert_receive {:relay_connected, ^client_pid}, 3_000
  end

  test "discovery -> IPv4-mapped IPv6 TLS/WSS -> HostBridge + CliDaemon + Monitor + reconnect re-discovery + format_status redaction" do
    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    secret = "super-secret-room-credential-#{Auth.generate_secret()}"
    discovery_token = "super-secret-discovery-bearer-token-xyz"
    room_id = Auth.room_id_for_secret(secret)
    hits = :atomics.new(1, signed: false)

    {cert_path, key_path, tls_pin} = generate_self_signed_tls!()

    # 1. Start TLS/WSS Relay on IPv4 127.0.0.1 (reachable via IPv4-mapped IPv6 ::ffff:127.0.0.1)
    {:ok, relay_server} =
      Bandit.start_link(
        plug: TermbridgeRelay.Web.Router,
        scheme: :https,
        certfile: cert_path,
        keyfile: key_path,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    Process.unlink(relay_server)

    on_exit(fn ->
      try do
        ThousandIsland.stop(relay_server)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, {_ip, relay_port}} = ThousandIsland.listener_info(relay_server)

    # 2. Start HTTP discovery server
    {:ok, disc_server} =
      Bandit.start_link(
        plug: {DiscoveryPlug, token: discovery_token, ip: "127.0.0.1", counter: hits},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    Process.unlink(disc_server)

    on_exit(fn ->
      try do
        ThousandIsland.stop(disc_server)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, {_ip, disc_port}} = ThousandIsland.listener_info(disc_server)
    discovery_url = "http://127.0.0.1:#{disc_port}/resolve?token=inline-query-secret"
    template_url = "wss://[::ffff:{ip}]:#{relay_port}/r/#{room_id}"

    # 3. Start HostBridge, CliDaemon, and Monitor with dynamic template
    cli_sock =
      Path.join(System.tmp_dir!(), "tb-cli-ipv6-#{:erlang.unique_integer([:positive])}.sock")

    {:ok, host_pid} =
      HostBridge.start_link(
        relay_url: template_url,
        discovery_url: discovery_url,
        discovery_token: discovery_token,
        secret: secret,
        tls_pin: tls_pin,
        host_id: "herdr-ipv6-test",
        host_name: "IPv6 Dynamic Mac",
        herdr_socket: Path.join(System.tmp_dir!(), "unused-herdr.sock"),
        reconnect: true,
        notify: self()
      )

    {:ok, daemon_pid} =
      CliDaemon.start_link(
        socket_path: cli_sock,
        relay_url: template_url,
        discovery_url: discovery_url,
        discovery_token: discovery_token,
        secret: secret,
        tls_pin: tls_pin,
        reconnect: true
      )

    {:ok, monitor_pid} =
      Monitor.start_link(
        relay_url: template_url,
        discovery_url: discovery_url,
        discovery_token: discovery_token,
        secret: secret,
        tls_pin: tls_pin,
        notify: self(),
        emit_stdout: false,
        reconnect: true,
        reconnect_ms: 150
      )

    on_exit(fn ->
      for pid <- [monitor_pid, daemon_pid, host_pid], Process.alive?(pid) do
        GenServer.stop(pid, :normal, 1_000)
      end

      File.rm(cli_sock)
    end)

    # HostBridge comes online over IPv4-mapped IPv6 TLS/WSS
    assert_receive {:herdr_host_ready, ^host_pid, "herdr-ipv6-test"}, 5_000

    # Monitor receives resolved URL with [::ffff:127.0.0.1] and sees the online host
    assert_eventually(fn ->
      ping = unix_rpc(cli_sock, %{"cmd" => "ping"})
      hosts = ping["hosts"] || []
      ping["ok"] == true and Enum.any?(hosts, &(&1["hostId"] == "herdr-ipv6-test"))
    end)

    assert Process.alive?(daemon_pid)

    # Verify Monitor also observed the host online
    wait_for_monitor_host("herdr-ipv6-test")

    # 4. Verify format_status/1 redacts secrets & discovery_token on CliDaemon and RelayClient
    daemon_status_str = inspect(:sys.get_status(daemon_pid))
    refute daemon_status_str =~ secret
    refute daemon_status_str =~ discovery_token
    refute daemon_status_str =~ "inline-query-secret"
    assert daemon_status_str =~ "[REDACTED]"

    %{observer_pid: observer_pid} = :sys.get_state(daemon_pid)
    relay_status_str = inspect(:sys.get_status(observer_pid))
    refute relay_status_str =~ secret
    refute relay_status_str =~ discovery_token
    refute relay_status_str =~ "inline-query-secret"
    assert relay_status_str =~ "[REDACTED]"

    # 5. Force a disconnect on the RelayClient and confirm reconnect re-queries discovery
    hits_before = :atomics.get(hits, 1)
    assert hits_before >= 3

    %{socket: ssl_sock} = :sys.get_state(observer_pid)
    :ssl.close(ssl_sock)
    send(observer_pid, {:ssl_closed, ssl_sock})

    assert_eventually(fn ->
      :atomics.get(hits, 1) > hits_before
    end)

    assert Process.alive?(daemon_pid)
  end

  test "Redaction sanitizes sensitive keys and URL tokens" do
    redacted =
      Redaction.redact_state(%{
        secret: "abc",
        discovery_token: "tok",
        conn: %{
          "secret" => "nested-secret",
          "discoveryToken" => "nested-tok",
          relay_url:
            "wss://[::ffff:127.0.0.1]:7400/r/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef?k=v"
        }
      })

    assert redacted.secret == "[REDACTED]"
    assert redacted.discovery_token == "[REDACTED]"
    assert redacted.conn["secret"] == "[REDACTED]"
    assert redacted.conn["discoveryToken"] == "[REDACTED]"
    assert redacted.conn.relay_url == "wss://[::ffff:127.0.0.1]:7400/r/01234567...?[REDACTED]"
  end

  defp wait_for_monitor_host(host_id, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 4_000
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:monitor_event, %{"event" => "hosts", "hosts" => hosts}} ->
        if Enum.any?(hosts, &(&1["hostId"] == host_id)) do
          :ok
        else
          wait_for_monitor_host(host_id, deadline)
        end

      {:monitor_event, _other} ->
        wait_for_monitor_host(host_id, deadline)
    after
      remaining -> flunk("timed out waiting for Monitor to report host #{host_id}")
    end
  end

  defp assert_eventually(fun, attempts \\ 40) do
    if fun.() do
      :ok
    else
      if attempts <= 1 do
        flunk("condition not met before timeout")
      else
        Process.sleep(100)
        assert_eventually(fun, attempts - 1)
      end
    end
  end
end
