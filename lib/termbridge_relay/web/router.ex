defmodule TermbridgeRelay.Web.Router do
  @moduledoc """
  HTTP + WebSocket entrypoint router for TermbridgeRelay.

  Endpoints:
    * `GET / HEAD /.well-known/termbridge` — Termbridge relay discovery probe
    * `GET /health`                        — health & mode metadata
    * `WS  /r/:room_id`                    — multi-tenant isolated room (verified via `X-Termbridge-Room-Key`)
    * `WS  /`                              — optional private single-tenant room (`TB_SECRET`)
    * `/admin/*`                           — optional bearer-authenticated admin API (`TB_ADMIN_TOKEN`)
  """

  use Plug.Router

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Protocol.Auth
  alias TermbridgeRelay.Tenants.Store
  alias TermbridgeRelay.Web.{AdminRouter, Socket}

  @room_key_header "x-termbridge-room-key"

  plug(:match)
  plug(:dispatch)

  forward("/admin", to: AdminRouter)

  match "/.well-known/termbridge", via: [:get, :head] do
    conn =
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-termbridge-service", "relay-v1")

    if conn.method == "HEAD" do
      send_resp(conn, 200, "")
    else
      send_resp(
        conn,
        200,
        Jason.encode!(%{
          "service" => "termbridge",
          "version" => 1,
          "transport" => "websocket"
        })
      )
    end
  end

  get "/health" do
    send_health(conn)
  end

  get "/r/:room_id" do
    if websocket_upgrade?(conn) do
      handle_room_upgrade(conn, room_id)
    else
      send_upgrade_required(conn)
    end
  end

  get "/" do
    if websocket_upgrade?(conn) do
      handle_private_root_upgrade(conn)
    else
      send_health(conn)
    end
  end

  match _ do
    send_upgrade_required(conn)
  end

  # --- Upgrade Handlers ---

  defp handle_room_upgrade(conn, raw_room_id) do
    room_id = Auth.normalize_room_id(raw_room_id)
    room_key = conn |> get_req_header(@room_key_header) |> List.first() || ""

    cond do
      not Auth.valid_room_id?(room_id) ->
        send_plain(conn, 404, "Not found")

      not Auth.room_matches_secret?(room_id, room_key) ->
        send_plain(conn, 403, "Invalid connection code")

      true ->
        case Store.authorize_room(room_id) do
          {:ok, quotas} ->
            upgrade_socket(conn, room_id, room_key, quotas)

          {:error, :unknown_tenant} ->
            send_plain(conn, 403, "Tenant room is not registered")

          {:error, :revoked} ->
            send_plain(conn, 403, "Tenant room is disabled")

          {:error, :expired} ->
            send_plain(conn, 403, "Tenant room has expired")
        end
    end
  end

  defp handle_private_root_upgrade(conn) do
    if Config.allow_private_root?() do
      upgrade_socket(conn, "private:default", Config.secret(), Config.default_quotas())
    else
      send_plain(conn, 404, "Private root relay is disabled; use /r/<roomId>")
    end
  end

  defp upgrade_socket(conn, room_id, secret, quotas) do
    socket_opts = %{
      room_id: room_id,
      secret: secret,
      quotas: quotas,
      heartbeat_ms: Config.heartbeat_ms(),
      handshake_timeout_ms: Config.handshake_timeout_ms()
    }

    idle_timeout = max(Config.heartbeat_ms() * 3, 60_000)

    WebSockAdapter.upgrade(conn, Socket, socket_opts,
      compress: false,
      timeout: idle_timeout,
      max_frame_size: quotas.max_frame_bytes + 65_536
    )
  end

  # --- HTTP Helpers ---

  defp websocket_upgrade?(conn) do
    conn
    |> get_req_header("upgrade")
    |> Enum.any?(fn value -> String.downcase(String.trim(value)) == "websocket" end)
  end

  defp send_health(conn) do
    mode = Atom.to_string(Config.tenant_mode())
    auth_mode = if Config.secret() != nil or mode in ["open", "managed"], do: "required", else: "open"

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(
      200,
      Jason.encode!(%{
        "service" => "termbridge-relay",
        "transport" => "websocket",
        "mode" => "hosted",
        "tenant_mode" => mode,
        "auth" => auth_mode
      })
    )
  end

  defp send_upgrade_required(conn) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(426, "Upgrade Required")
  end

  defp send_plain(conn, status, body) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, body)
  end
end
