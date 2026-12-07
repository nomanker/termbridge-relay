defmodule TermbridgeRelay.Config do
  @moduledoc """
  Runtime configuration helpers for TermbridgeRelay.
  """

  alias TermbridgeRelay.Tenants.Policy

  @spec start_server?() :: boolean()
  def start_server? do
    Application.get_env(:termbridge_relay, :start_server, true)
  end

  @spec bind() :: String.t()
  def bind do
    Application.get_env(:termbridge_relay, :bind, "0.0.0.0")
  end

  @spec bind_ip() :: :inet.ip_address()
  def bind_ip do
    case :inet.parse_address(String.to_charlist(bind())) do
      {:ok, ip} -> ip
      {:error, _} -> {0, 0, 0, 0}
    end
  end

  @spec port() :: pos_integer()
  def port do
    Application.get_env(:termbridge_relay, :port, 7400)
  end

  @spec tenant_mode() :: :open | :managed
  def tenant_mode do
    case Application.get_env(:termbridge_relay, :tenant_mode, :open) do
      :managed -> :managed
      "managed" -> :managed
      _ -> :open
    end
  end

  @spec allow_private_root?() :: boolean()
  def allow_private_root? do
    Application.get_env(:termbridge_relay, :allow_private_root, true)
  end

  @spec secret() :: String.t() | nil
  def secret do
    case Application.get_env(:termbridge_relay, :secret) do
      s when is_binary(s) and byte_size(s) > 0 -> s
      _ -> nil
    end
  end

  @spec admin_token() :: String.t() | nil
  def admin_token do
    case Application.get_env(:termbridge_relay, :admin_token) do
      t when is_binary(t) and byte_size(t) > 0 -> t
      _ -> nil
    end
  end

  @spec tenants_file() :: String.t() | nil
  def tenants_file do
    case Application.get_env(:termbridge_relay, :tenants_file) do
      p when is_binary(p) and byte_size(p) > 0 -> p
      _ -> nil
    end
  end

  @spec heartbeat_ms() :: pos_integer()
  def heartbeat_ms do
    Application.get_env(:termbridge_relay, :heartbeat_ms, 30_000)
  end

  @spec handshake_timeout_ms() :: pos_integer()
  def handshake_timeout_ms do
    Application.get_env(:termbridge_relay, :handshake_timeout_ms, 10_000)
  end

  @spec room_idle_timeout_ms() :: pos_integer()
  def room_idle_timeout_ms do
    Application.get_env(:termbridge_relay, :room_idle_timeout_ms, 30_000)
  end

  @spec topology_debounce_ms() :: non_neg_integer()
  def topology_debounce_ms do
    Application.get_env(:termbridge_relay, :topology_debounce_ms, 25)
  end

  @spec default_quotas() :: Policy.t()
  def default_quotas do
    raw = Application.get_env(:termbridge_relay, :default_quotas, %{})
    Policy.from_map(raw)
  end

  @spec tls() :: %{certfile: String.t(), keyfile: String.t()} | nil
  def tls do
    Application.get_env(:termbridge_relay, :tls)
  end

  @spec relay_id() :: String.t()
  def relay_id do
    case Application.get_env(:termbridge_relay, :relay_id) do
      id when is_binary(id) and byte_size(id) > 0 ->
        if String.starts_with?(id, "relay:"), do: id, else: "relay:" <> id

      _ ->
        case :persistent_term.get({__MODULE__, :generated_relay_id}, nil) do
          nil ->
            id = "relay:" <> TermbridgeRelay.Protocol.Auth.random_uuid()
            :persistent_term.put({__MODULE__, :generated_relay_id}, id)
            id

          id ->
            id
        end
    end
  end

  @spec relay_display_name() :: String.t()
  def relay_display_name do
    resolve_relay_display_name(
      Application.get_env(:termbridge_relay, :relay_name),
      :os.type(),
      hostname()
    )
  end

  @doc """
  Matches `packages/relay/src/relayIdentity.ts`:
  Explicit `TB_RELAY_NAME` wins; otherwise `<OS> · <hostname>`.
  """
  @spec resolve_relay_display_name(String.t() | nil, {atom(), atom()}, String.t()) :: String.t()
  def resolve_relay_display_name(env_name, os_type, host) do
    case env_name && String.trim(env_name) do
      explicit when is_binary(explicit) and byte_size(explicit) > 0 ->
        explicit

      _ ->
        os_label =
          case os_type do
            {:unix, :linux} -> "Linux"
            {:unix, :darwin} -> "macOS"
            {:win32, _} -> "Windows"
            {_, name} -> Atom.to_string(name)
          end

        clean_host =
          host
          |> String.trim()
          |> String.replace(~r/\.local$/i, "")

        if clean_host != "", do: "#{os_label} · #{clean_host}", else: "#{os_label} Relay"
    end
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, charlist} -> List.to_string(charlist)
      _ -> ""
    end
  end
end
