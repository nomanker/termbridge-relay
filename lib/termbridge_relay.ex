defmodule TermbridgeRelay do
  @moduledoc """
  Multi-tenant Elixir/BEAM WebSocket relay for Termbridge.

  Wire-compatible with both Termbridge's Node relay (`packages/relay`) and
  Cloudflare hosted-room relay (`packages/cloudflare-relay`), supporting:

    * Stateless multi-tenant rooms (`/r/<64-hex-roomId>` + `X-Termbridge-Room-Key`)
    * Managed multi-tenant rooms with allowlist, quotas, expiration, and HTTP Admin API
    * Optional private single-tenant root endpoint (`/`) with `TB_SECRET`
  """
end
