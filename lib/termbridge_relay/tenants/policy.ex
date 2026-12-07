defmodule TermbridgeRelay.Tenants.Policy do
  @moduledoc """
  Per-room quota policy and tenant descriptor structs.
  """

  defstruct max_hosts: 16,
            max_clients: 64,
            max_frame_bytes: 4 * 1024 * 1024,
            max_msgs_per_sec: 1_000

  @type t :: %__MODULE__{
          max_hosts: pos_integer(),
          max_clients: pos_integer(),
          max_frame_bytes: pos_integer(),
          max_msgs_per_sec: pos_integer()
        }

  @spec from_map(map() | t() | nil, t()) :: t()
  def from_map(input, defaults \\ %__MODULE__{})
  def from_map(nil, defaults), do: defaults
  def from_map(%__MODULE__{} = policy, _defaults), do: policy

  def from_map(map, defaults) when is_map(map) do
    %__MODULE__{
      max_hosts: positive_int(map, :max_hosts, "max_hosts", defaults.max_hosts),
      max_clients: positive_int(map, :max_clients, "max_clients", defaults.max_clients),
      max_frame_bytes:
        positive_int(map, :max_frame_bytes, "max_frame_bytes", defaults.max_frame_bytes),
      max_msgs_per_sec:
        positive_int(map, :max_msgs_per_sec, "max_msgs_per_sec", defaults.max_msgs_per_sec)
    }
  end

  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = policy) do
    %{
      "max_hosts" => policy.max_hosts,
      "max_clients" => policy.max_clients,
      "max_frame_bytes" => policy.max_frame_bytes,
      "max_msgs_per_sec" => policy.max_msgs_per_sec
    }
  end

  defp positive_int(map, atom_key, str_key, default) do
    val = Map.get(map, atom_key, Map.get(map, str_key))
    if is_integer(val) and val > 0, do: val, else: default
  end
end

defmodule TermbridgeRelay.Tenants.Tenant do
  @moduledoc """
  Managed tenant record keyed by `room_id` (64-char hex SHA-256 of the tenant secret).
  Raw secrets are never stored in this struct or serialized to disk/API.
  """

  alias TermbridgeRelay.Tenants.Policy

  @enforce_keys [:room_id]
  defstruct [
    :room_id,
    label: "",
    enabled: true,
    expires_at: nil,
    quotas: %Policy{},
    created_at: 0,
    updated_at: 0
  ]

  @type t :: %__MODULE__{
          room_id: String.t(),
          label: String.t(),
          enabled: boolean(),
          expires_at: integer() | nil,
          quotas: Policy.t(),
          created_at: integer(),
          updated_at: integer()
        }

  @spec expired?(t(), integer()) :: boolean()
  def expired?(%__MODULE__{expires_at: nil}, _now_ms), do: false
  def expired?(%__MODULE__{expires_at: exp}, now_ms), do: now_ms >= exp

  @spec to_public_map(t()) :: map()
  def to_public_map(%__MODULE__{} = tenant) do
    %{
      "room_id" => tenant.room_id,
      "label" => tenant.label,
      "enabled" => tenant.enabled,
      "expires_at" => tenant.expires_at,
      "quotas" => Policy.to_map(tenant.quotas),
      "created_at" => tenant.created_at,
      "updated_at" => tenant.updated_at
    }
  end

  @spec from_map(map(), Policy.t()) :: {:ok, t()} | {:error, String.t()}
  def from_map(map, default_quotas) when is_map(map) do
    room_id = Map.get(map, :room_id) || Map.get(map, "room_id")

    if TermbridgeRelay.Protocol.Auth.valid_room_id?(room_id) do
      now = System.system_time(:millisecond)

      {:ok,
       %__MODULE__{
         room_id: String.downcase(room_id),
         label: to_string(Map.get(map, :label, Map.get(map, "label", ""))),
         enabled: Map.get(map, :enabled, Map.get(map, "enabled", true)) != false,
         expires_at: parse_expires_at(Map.get(map, :expires_at, Map.get(map, "expires_at"))),
         quotas: Policy.from_map(Map.get(map, :quotas, Map.get(map, "quotas")), default_quotas),
         created_at: Map.get(map, :created_at, Map.get(map, "created_at", now)),
         updated_at: Map.get(map, :updated_at, Map.get(map, "updated_at", now))
       }}
    else
      {:error, "invalid room_id (expected 64 hex chars)"}
    end
  end

  defp parse_expires_at(nil), do: nil
  defp parse_expires_at(ms) when is_integer(ms) and ms > 0, do: ms

  defp parse_expires_at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_expires_at(_), do: nil
end
