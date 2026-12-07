import Config

parse_int = fn env_var, default ->
  case System.get_env(env_var) do
    nil ->
      default

    "" ->
      default

    val ->
      case Integer.parse(val) do
        {int, ""} when int > 0 -> int
        _ -> default
      end
  end
end

parse_bool = fn env_var, default ->
  case System.get_env(env_var) do
    nil -> default
    v when v in ["1", "true", "TRUE", "yes", "on"] -> true
    v when v in ["0", "false", "FALSE", "no", "off"] -> false
    _ -> default
  end
end

if config_env() != :test do
  mode =
    case System.get_env("TB_MODE") do
      "host" -> :host
      "herdr_proxy" -> :herdr_proxy
      "herdr" -> :herdr_proxy
      "monitor" -> :monitor
      _ -> :relay
    end

  if mode == :monitor do
    config :logger, :default_handler, config: %{type: :standard_error}
    config :logger, level: :error
  end

  tenant_mode =
    case System.get_env("TB_TENANT_MODE") do
      "managed" -> :managed
      "open" -> :open
      _ -> :open
    end

  tls =
    if parse_bool.("TB_RELAY_NO_TLS", false) do
      nil
    else
      case {System.get_env("TB_TLS_CERT"), System.get_env("TB_TLS_KEY")} do
        {cert, key} when is_binary(cert) and cert != "" and is_binary(key) and key != "" ->
          %{certfile: cert, keyfile: key}

        _ ->
          nil
      end
    end

  secret =
    case System.get_env("TB_SECRET") do
      nil -> nil
      "" -> nil
      value -> value
    end

  admin_token =
    case System.get_env("TB_ADMIN_TOKEN") do
      nil -> nil
      "" -> nil
      value -> value
    end

  tenants_file =
    case System.get_env("TB_TENANTS_FILE") do
      nil -> nil
      "" -> nil
      value -> value
    end

  config :termbridge_relay,
    mode: mode,
    bind: System.get_env("TB_RELAY_BIND") || "0.0.0.0",
    port: parse_int.("PORT", 7400),
    tenant_mode: tenant_mode,
    allow_private_root: parse_bool.("TB_ALLOW_PRIVATE_ROOT", true),
    secret: secret,
    admin_token: admin_token,
    tenants_file: tenants_file,
    relay_id: System.get_env("TB_RELAY_ID"),
    relay_name: System.get_env("TB_RELAY_NAME"),
    heartbeat_ms: parse_int.("TB_HEARTBEAT_MS", 30_000),
    handshake_timeout_ms: parse_int.("TB_HANDSHAKE_TIMEOUT_MS", 10_000),
    room_idle_timeout_ms: parse_int.("TB_ROOM_IDLE_TIMEOUT_MS", 30_000),
    default_quotas: %{
      max_hosts: parse_int.("TB_MAX_HOSTS_PER_ROOM", 16),
      max_clients: parse_int.("TB_MAX_CLIENTS_PER_ROOM", 64),
      max_frame_bytes: parse_int.("TB_MAX_FRAME_BYTES", 4 * 1024 * 1024),
      max_msgs_per_sec: parse_int.("TB_MAX_MSGS_PER_SEC", 1_000)
    },
    tls: tls
end
