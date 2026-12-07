import Config

config :termbridge_relay,
  start_server: true,
  bind: "0.0.0.0",
  port: 7400,
  tenant_mode: :open,
  allow_private_root: true,
  secret: nil,
  admin_token: nil,
  tenants_file: nil,
  relay_id: nil,
  relay_name: nil,
  heartbeat_ms: 30_000,
  handshake_timeout_ms: 10_000,
  room_idle_timeout_ms: 30_000,
  topology_debounce_ms: 25,
  default_quotas: %{
    max_hosts: 16,
    max_clients: 64,
    max_frame_bytes: 4 * 1024 * 1024,
    max_msgs_per_sec: 1_000
  },
  tls: nil

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:room_id, :host_id, :client_id]

if File.exists?("config/#{config_env()}.exs") do
  import_config "#{config_env()}.exs"
end
