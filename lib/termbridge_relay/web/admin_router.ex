defmodule TermbridgeRelay.Web.AdminRouter do
  @moduledoc """
  Optional HTTP JSON Admin API mounted at `/admin`.

  Guarded by `Authorization: Bearer <TB_ADMIN_TOKEN>`. When `TB_ADMIN_TOKEN` is
  not configured, every `/admin/*` endpoint returns `404`.
  """

  use Plug.Router

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Room.Manager
  alias TermbridgeRelay.Tenants.{Store, Tenant}

  plug(:require_admin_token)
  plug(Plug.Parsers, parsers: [:json], pass: ["application/json"], json_decoder: Jason)
  plug(:match)
  plug(:dispatch)

  get "/stats" do
    json(conn, 200, Manager.global_stats())
  end

  get "/rooms" do
    json(conn, 200, %{"rooms" => Manager.list_rooms()})
  end

  delete "/rooms/:room_id" do
    reason =
      case conn.body_params do
        %{"reason" => r} when is_binary(r) and byte_size(r) > 0 -> r
        _ -> "disconnected by admin"
      end

    case Manager.kick_room(String.downcase(room_id), reason) do
      :ok -> json(conn, 200, %{"kicked" => true, "room_id" => String.downcase(room_id)})
      :not_found -> json(conn, 404, %{"error" => "room not active"})
    end
  end

  get "/tenants" do
    tenants = Enum.map(Store.list_tenants(), &Tenant.to_public_map/1)
    json(conn, 200, %{"tenant_mode" => Atom.to_string(Config.tenant_mode()), "tenants" => tenants})
  end

  get "/tenants/:room_id" do
    case Store.get_tenant(room_id) do
      {:ok, tenant} ->
        active =
          case Manager.lookup(tenant.room_id) do
            {:ok, pid} ->
              try do
                TermbridgeRelay.Room.Server.stats(pid)
              catch
                :exit, _ -> nil
              end

            :error ->
              nil
          end

        json(conn, 200, %{"tenant" => Tenant.to_public_map(tenant), "active_room" => active})

      :error ->
        json(conn, 404, %{"error" => "tenant not found"})
    end
  end

  post "/tenants" do
    params = if is_map(conn.body_params), do: conn.body_params, else: %{}

    case Store.create_generated_tenant(params) do
      {:ok, %{tenant: tenant, secret: secret, pairing_code: pairing_code}} ->
        json(conn, 201, %{
          "tenant" => Tenant.to_public_map(tenant),
          "secret" => secret,
          "pairing_code" => pairing_code,
          "room_path" => "/r/#{tenant.room_id}"
        })

      {:error, reason} ->
        json(conn, 400, %{"error" => reason})
    end
  end

  put "/tenants/:room_id" do
    params = if is_map(conn.body_params), do: conn.body_params, else: %{}

    case Store.put_tenant(room_id, params) do
      {:ok, tenant} ->
        if not tenant.enabled do
          Manager.kick_room(tenant.room_id, "tenant disabled")
        end

        json(conn, 200, %{"tenant" => Tenant.to_public_map(tenant)})

      {:error, reason} ->
        json(conn, 400, %{"error" => reason})
    end
  end

  delete "/tenants/:room_id" do
    normalized = String.downcase(room_id)
    Store.delete_tenant(normalized)
    Manager.kick_room(normalized, "tenant deleted")
    json(conn, 200, %{"deleted" => true, "room_id" => normalized})
  end

  match _ do
    json(conn, 404, %{"error" => "not found"})
  end

  defp require_admin_token(conn, _opts) do
    case Config.admin_token() do
      nil ->
        conn
        |> json(404, %{"error" => "not found"})
        |> halt()

      expected ->
        case get_req_header(conn, "authorization") do
          ["Bearer " <> token] ->
            if Plug.Crypto.secure_compare(token, expected) do
              conn
            else
              conn |> json(401, %{"error" => "unauthorized"}) |> halt()
            end

          _ ->
            conn |> json(401, %{"error" => "unauthorized"}) |> halt()
        end
    end
  end

  defp json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode!(payload))
  end
end
