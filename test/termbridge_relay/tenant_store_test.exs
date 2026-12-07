defmodule TermbridgeRelay.TenantStoreTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Protocol.Auth
  alias TermbridgeRelay.Tenants.{Policy, Store}

  setup do
    prev_mode = Application.get_env(:termbridge_relay, :tenant_mode, :open)
    Store.clear_all()

    on_exit(fn ->
      Application.put_env(:termbridge_relay, :tenant_mode, prev_mode)
      Store.clear_all()
    end)

    :ok
  end

  test "open mode admits unknown rooms with default quotas but blocks explicitly disabled rooms" do
    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    room = Auth.room_id_for_secret(Auth.generate_secret())

    assert {:ok, %Policy{}} = Store.authorize_room(room)

    {:ok, _} = Store.put_tenant(room, %{enabled: false, label: "Abusive room"})
    assert {:error, :revoked} = Store.authorize_room(room)

    {:ok, _} = Store.put_tenant(room, %{enabled: true, quotas: %{max_clients: 3}})
    assert {:ok, %Policy{max_clients: 3}} = Store.authorize_room(room)
  end

  test "managed mode rejects unknown and expired rooms, admits registered rooms" do
    Application.put_env(:termbridge_relay, :tenant_mode, :managed)
    unknown = Auth.room_id_for_secret(Auth.generate_secret())
    assert {:error, :unknown_tenant} = Store.authorize_room(unknown)

    {:ok, %{tenant: tenant, secret: secret, pairing_code: code}} =
      Store.create_generated_tenant(%{label: "Team Alpha", max_hosts: 4})

    assert Auth.room_id_for_secret(secret) == tenant.room_id
    assert code == "tb1_" <> secret
    assert {:ok, %Policy{max_hosts: 4}} = Store.authorize_room(tenant.room_id)

    past_ms = System.system_time(:millisecond) - 1_000
    {:ok, _} = Store.put_tenant(tenant.room_id, %{expires_at: past_ms})
    assert {:error, :expired} = Store.authorize_room(tenant.room_id)
  end
end
