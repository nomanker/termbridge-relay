defmodule TermbridgeRelay.EndpointResolverTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Transport.{EndpointResolver, RelayClient}

  defmodule MockDiscoveryPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      expected_token = Keyword.get(opts, :expected_token)
      auth = get_req_header(conn, "authorization") |> List.first()

      cond do
        expected_token && auth != "Bearer #{expected_token}" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(401, Jason.encode!(%{"error" => "unauthorized"}))

        conn.request_path == "/json-ip" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ip" => opts[:ip], "port" => opts[:port]}))

        conn.request_path == "/nested" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ok" => true, "data" => %{"ip" => opts[:ip]}}))

        conn.request_path == "/plain" ->
          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(200, "#{opts[:ip]}\n")

        conn.request_path == "/ws-url" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"relay_url" => "ws://#{opts[:ip]}:#{opts[:port]}"}))

        conn.request_path == "/bad" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"status" => "ok"}))

        true ->
          send_resp(conn, 404, "not found")
      end
    end
  end

  defp start_mock_server(opts) do
    pid =
      start_supervised!(
        {Bandit,
         plug: {MockDiscoveryPlug, opts},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  test "static mode passes relay_url through without HTTP calls" do
    assert {:ok, "wss://example.invalid:8001"} =
             EndpointResolver.resolve("wss://example.invalid:8001")
  end

  test "resolves JSON ip with Bearer token and applies {ip} template + room path" do
    room = String.duplicate("a", 64)
    base = start_mock_server(expected_token: "test-read-token", ip: "198.51.100.42", port: 8001)

    # Non-RFC1918 enterprise/routable IP must be accepted
    assert {:ok, "wss://198.51.100.42:8001/r/#{room}"} ==
             EndpointResolver.resolve(
               "wss://{ip}:8001/r/#{room}",
               discovery_url: "#{base}/json-ip",
               discovery_token: "test-read-token"
             )
  end

  test "rejects missing or wrong Bearer token with explicit HTTP 401 error" do
    base = start_mock_server(expected_token: "secret-query-key", ip: "198.51.100.42", port: 8001)

    assert {:error, {:discovery_http_error, 401}} =
             EndpointResolver.resolve(
               "wss://{ip}:8001",
               discovery_url: "#{base}/json-ip",
               discovery_token: "wrong-key"
             )
  end

  test "supports nested data.ip, plain text IP, and full ws_url responses" do
    room = String.duplicate("b", 64)
    base = start_mock_server(ip: "203.0.113.9", port: 9443)

    assert {:ok, "wss://203.0.113.9:8001"} ==
             EndpointResolver.resolve("wss://placeholder:8001", discovery_url: "#{base}/nested")

    assert {:ok, "ws://203.0.113.9:8001"} ==
             EndpointResolver.resolve("ws://{host}:8001", discovery_url: "#{base}/plain")

    assert {:ok, "ws://203.0.113.9:9443/r/#{room}"} ==
             EndpointResolver.resolve("ws://{ip}:8001/r/#{room}", discovery_url: "#{base}/ws-url")

    assert {:error, :discovery_missing_ip} =
             EndpointResolver.resolve("wss://{ip}:8001", discovery_url: "#{base}/bad")
  end

  test "RelayClient resolves dynamic IP via HTTP discovery before connecting" do
    relay_pid =
      start_supervised!(
        {Bandit,
         plug: TermbridgeRelay.Web.Router,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: :test_dynamic_relay
      )

    {:ok, {_ip, relay_port}} = ThousandIsland.listener_info(relay_pid)
    base = start_mock_server(expected_token: "tok-1", ip: "127.0.0.1", port: relay_port)

    secret = TermbridgeRelay.Config.secret()

    {:ok, client_pid} =
      RelayClient.start_link(
        relay_url: "ws://{ip}:#{relay_port}",
        discovery_url: "#{base}/json-ip",
        discovery_token: "tok-1",
        secret: secret,
        owner: self(),
        reconnect: false,
        hello: %{
          "t" => "hello",
          "role" => "client",
          "hostId" => "",
          "name" => "Dynamic Test Client",
          "wantsHosts" => true,
          "wantsTopology" => false,
          "clientInstanceId" => TermbridgeRelay.Protocol.Auth.random_uuid()
        }
      )

    assert_receive {:relay_resolved, ^client_pid, resolved}, 3_000
    assert resolved == "ws://127.0.0.1:#{relay_port}"
    assert_receive {:relay_connected, ^client_pid}, 3_000

    RelayClient.close(client_pid)
  end
end
