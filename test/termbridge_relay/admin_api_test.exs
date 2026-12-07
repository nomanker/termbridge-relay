defmodule TermbridgeRelay.AdminApiTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Protocol.{CloseCode, Frame}
  alias TermbridgeRelay.Tenants.Store
  alias TermbridgeRelay.Test.WSClient

  @admin_token "super-secret-admin-token"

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
    prev_token = Application.get_env(:termbridge_relay, :admin_token)
    prev_mode = Application.get_env(:termbridge_relay, :tenant_mode, :open)
    Store.clear_all()

    on_exit(fn ->
      Application.put_env(:termbridge_relay, :admin_token, prev_token)
      Application.put_env(:termbridge_relay, :tenant_mode, prev_mode)
      Store.clear_all()
    end)

    :ok
  end

  test "returns 404 when TB_ADMIN_TOKEN is unset and 401 on wrong bearer token", %{port: port} do
    Application.put_env(:termbridge_relay, :admin_token, nil)
    {:ok, 404, _, _} = WSClient.http_request(port, "GET", "/admin/stats")

    Application.put_env(:termbridge_relay, :admin_token, @admin_token)
    {:ok, 401, _, _} = WSClient.http_request(port, "GET", "/admin/stats")

    {:ok, 401, _, _} =
      WSClient.http_request(port, "GET", "/admin/stats", [{"authorization", "Bearer wrong"}])

    {:ok, 200, _, body} =
      WSClient.http_request(port, "GET", "/admin/stats", [{"authorization", "Bearer #{@admin_token}"}])

    stats = Jason.decode!(body)
    assert stats["tenant_mode"] == "open"
    assert is_integer(stats["active_rooms"])
  end

  test "creates tenant, inspects live room stats, and kicks connections on disable", %{port: port} do
    Application.put_env(:termbridge_relay, :admin_token, @admin_token)
    Application.put_env(:termbridge_relay, :tenant_mode, :managed)

    auth_headers = [
      {"authorization", "Bearer #{@admin_token}"},
      {"content-type", "application/json"}
    ]

    # Create tenant via admin API
    {:ok, 201, _, created_body} =
      WSClient.http_request(
        port,
        "POST",
        "/admin/tenants",
        auth_headers,
        Jason.encode!(%{"label" => "Customer A", "quotas" => %{"max_hosts" => 3}})
      )

    created = Jason.decode!(created_body)
    room_id = created["tenant"]["room_id"]
    secret = created["secret"]
    assert String.starts_with?(created["pairing_code"], "tb1_")
    assert created["room_path"] == "/r/#{room_id}"

    # Listing tenants must NOT expose raw secret
    {:ok, 200, _, list_body} = WSClient.http_request(port, "GET", "/admin/tenants", auth_headers)
    refute list_body =~ secret

    # Connect a live Host to this tenant room
    {:ok, host} = WSClient.connect_room(port, secret)

    {:ok, host} =
      WSClient.send_binary(
        host,
        Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "cust-mac"})
      )

    {:ok, {:binary, _reg}, host} = WSClient.recv_frame(host)

    # Admin sees active room
    {:ok, 200, _, rooms_body} = WSClient.http_request(port, "GET", "/admin/rooms", auth_headers)
    rooms = Jason.decode!(rooms_body)["rooms"]
    assert Enum.any?(rooms, &(&1["room_id"] == room_id and &1["host_count"] == 1))

    # Disabling tenant immediately disconnects live connections with 4009
    {:ok, 200, _, _} =
      WSClient.http_request(
        port,
        "PUT",
        "/admin/tenants/#{room_id}",
        auth_headers,
        Jason.encode!(%{"enabled" => false})
      )

    {:ok, {:binary, err_bin}, host} = WSClient.recv_frame(host)
    assert {:ok, {:control, %{"t" => "error", "message" => "tenant disabled"}}} =
             Frame.decode_frame(err_bin)

    assert {:ok, {:close, code, _}, host} = WSClient.recv_frame(host)
    assert code == CloseCode.tenant_revoked()
    WSClient.close(host)

    # Subsequent reconnect is blocked with 403
    assert {:http_error, 403, _} =
             WSClient.connect(port, "/r/#{room_id}", [{"x-termbridge-room-key", secret}])

    # Delete tenant
    {:ok, 200, _, _} = WSClient.http_request(port, "DELETE", "/admin/tenants/#{room_id}", auth_headers)
    {:ok, 404, _, _} = WSClient.http_request(port, "GET", "/admin/tenants/#{room_id}", auth_headers)
  end
end
