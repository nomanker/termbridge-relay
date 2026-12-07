defmodule TermbridgeRelay.Tenants.Store do
  @moduledoc """
  ETS-backed tenant registry with optional atomic JSON file persistence.

  Supports two admission modes controlled by `TB_TENANT_MODE`:

    * `:open` (default) — any cryptographically valid `/r/<roomId>` room is
      permitted unless explicitly disabled or expired in the store; per-tenant
      quotas override global defaults when present.
    * `:managed` — only explicitly registered, enabled, non-expired `room_id`s
      are admitted.
  """

  use GenServer
  require Logger

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Protocol.Auth
  alias TermbridgeRelay.Tenants.{Policy, Tenant}

  @table :termbridge_relay_tenants

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Fast zero-GenServer-hop admission check backed directly by ETS.
  """
  @spec authorize_room(String.t()) ::
          {:ok, Policy.t()} | {:error, :unknown_tenant | :revoked | :expired}
  def authorize_room(room_id) when is_binary(room_id) do
    normalized = String.downcase(room_id)
    now = System.system_time(:millisecond)

    case lookup_ets(normalized) do
      {:ok, %Tenant{} = tenant} ->
        cond do
          not tenant.enabled -> {:error, :revoked}
          Tenant.expired?(tenant, now) -> {:error, :expired}
          true -> {:ok, tenant.quotas}
        end

      :error ->
        case Config.tenant_mode() do
          :open -> {:ok, Config.default_quotas()}
          :managed -> {:error, :unknown_tenant}
        end
    end
  end

  @spec get_tenant(String.t()) :: {:ok, Tenant.t()} | :error
  def get_tenant(room_id) when is_binary(room_id) do
    lookup_ets(String.downcase(room_id))
  end

  @spec list_tenants() :: [Tenant.t()]
  def list_tenants do
    :ets.tab2list(@table)
    |> Enum.map(fn {_id, tenant} -> tenant end)
    |> Enum.sort_by(& &1.room_id)
  end

  @spec put_tenant(String.t(), map()) :: {:ok, Tenant.t()} | {:error, String.t()}
  def put_tenant(room_id, attrs \\ %{}) when is_binary(room_id) and is_map(attrs) do
    GenServer.call(__MODULE__, {:put_tenant, room_id, attrs})
  end

  @doc """
  Creates a brand-new tenant with a cryptographically generated secret and
  pairing code (`tb1_...`). The raw secret is returned once to the caller and
  is never stored by the relay.
  """
  @spec create_generated_tenant(map()) ::
          {:ok, %{tenant: Tenant.t(), secret: String.t(), pairing_code: String.t()}}
          | {:error, String.t()}
  def create_generated_tenant(attrs \\ %{}) when is_map(attrs) do
    secret = Auth.generate_secret()
    room_id = Auth.room_id_for_secret(secret)

    case put_tenant(room_id, attrs) do
      {:ok, tenant} ->
        {:ok, %{tenant: tenant, secret: secret, pairing_code: Auth.pairing_code(secret)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec delete_tenant(String.t()) :: :ok
  def delete_tenant(room_id) when is_binary(room_id) do
    GenServer.call(__MODULE__, {:delete_tenant, room_id})
  end

  @spec clear_all() :: :ok
  def clear_all do
    GenServer.call(__MODULE__, :clear_all)
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    table = :ets.new(@table, [:named_table, :set, :public, {:read_concurrency, true}])
    file = Keyword.get(opts, :file, Config.tenants_file())
    state = %{table: table, file: file}
    load_from_file(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:put_tenant, room_id, attrs}, _from, state) do
    if Auth.valid_room_id?(room_id) do
      normalized = String.downcase(room_id)
      now = System.system_time(:millisecond)
      default_quotas = Config.default_quotas()

      existing =
        case :ets.lookup(state.table, normalized) do
          [{^normalized, tenant}] -> tenant
          [] -> nil
        end

      base_quotas = if existing, do: existing.quotas, else: default_quotas

      merged_quotas =
        case Map.get(attrs, :quotas, Map.get(attrs, "quotas")) do
          nil ->
            # Also allow top-level quota keys for convenience
            Policy.from_map(attrs, base_quotas)

          q ->
            Policy.from_map(q, base_quotas)
        end

      tenant = %Tenant{
        room_id: normalized,
        label: fetch_opt(attrs, :label, "label", if(existing, do: existing.label, else: "")),
        enabled:
          fetch_opt(attrs, :enabled, "enabled", if(existing, do: existing.enabled, else: true)) !=
            false,
        expires_at:
          parse_expires_opt(
            attrs,
            if(existing, do: existing.expires_at, else: nil)
          ),
        quotas: merged_quotas,
        created_at: if(existing, do: existing.created_at, else: now),
        updated_at: now
      }

      :ets.insert(state.table, {normalized, tenant})
      persist_to_file(state)
      {:reply, {:ok, tenant}, state}
    else
      {:reply, {:error, "invalid room_id (expected 64 hex chars)"}, state}
    end
  end

  def handle_call({:delete_tenant, room_id}, _from, state) do
    :ets.delete(state.table, String.downcase(room_id))
    persist_to_file(state)
    {:reply, :ok, state}
  end

  def handle_call(:clear_all, _from, state) do
    :ets.delete_all_objects(state.table)
    persist_to_file(state)
    {:reply, :ok, state}
  end

  # --- Helpers ---

  defp lookup_ets(normalized_id) do
    case :ets.lookup(@table, normalized_id) do
      [{^normalized_id, tenant}] -> {:ok, tenant}
      [] -> :error
    end
  end

  defp fetch_opt(map, atom_key, str_key, default) do
    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> default
    end
  end

  defp parse_expires_opt(attrs, default) do
    cond do
      Map.has_key?(attrs, :expires_at) -> parse_expires(Map.get(attrs, :expires_at))
      Map.has_key?(attrs, "expires_at") -> parse_expires(Map.get(attrs, "expires_at"))
      true -> default
    end
  end

  defp parse_expires(nil), do: nil
  defp parse_expires(ms) when is_integer(ms) and ms > 0, do: ms

  defp parse_expires(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_expires(_), do: nil

  defp load_from_file(%{file: nil}), do: :ok

  defp load_from_file(%{file: path, table: table}) do
    if File.exists?(path) do
      default_quotas = Config.default_quotas()

      with {:ok, raw} <- File.read(path),
           {:ok, list} when is_list(list) <- Jason.decode(raw) do
        Enum.each(list, fn item ->
          case Tenant.from_map(item, default_quotas) do
            {:ok, tenant} -> :ets.insert(table, {tenant.room_id, tenant})
            {:error, reason} -> Logger.warning("Skipping invalid tenant entry: #{reason}")
          end
        end)
      else
        error -> Logger.warning("Failed to load tenants file #{path}: #{inspect(error)}")
      end
    end
  end

  defp persist_to_file(%{file: nil}), do: :ok

  defp persist_to_file(%{file: path, table: table}) do
    entries =
      :ets.tab2list(table)
      |> Enum.map(fn {_id, tenant} -> Tenant.to_public_map(tenant) end)
      |> Enum.sort_by(& &1["room_id"])

    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(entries, pretty: true))
    File.rename!(tmp, path)
  rescue
    error ->
      Logger.error("Failed to persist tenants file #{path}: #{inspect(error)}")
  end
end
