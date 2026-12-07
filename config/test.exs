import Config

config :termbridge_relay,
  start_server: false,
  heartbeat_ms: 30_000,
  handshake_timeout_ms: 5_000,
  room_idle_timeout_ms: 5_000,
  topology_debounce_ms: 10

config :logger, level: :warning
