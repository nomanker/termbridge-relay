# Termbridge Relay (Elixir / BEAM)

A multi-tenant, high-concurrency WebSocket relay server for [Termbridge](https://github.com/yunfengsay/termbridge), written in Elixir on top of `Bandit` + `WebSock` + OTP.

Wire-compatible with Termbridge Host, CLI (`tb`), Android, iOS, and macOS clients without any client-side changes.

## Architecture

- **Process-per-connection (`TermbridgeRelay.Web.Socket`)**: Each Host or Client WebSocket runs in its own lightweight BEAM process with independent heartbeat ping/pong, handshake timeout, frame-size limits, and per-second rate limiting.
- **Process-per-tenant-room (`TermbridgeRelay.Room.Server`)**: Dynamically supervised under `DynamicSupervisor` + `Registry` keyed by `room_id`. Empty rooms automatically shut down after an idle grace period.
- **Lock-free hot path**: Once authenticated and registered, client sockets forward directly to the target host `pid`, and host sockets resolve client `pid`s via a room-local `:ets` table (`read_concurrency: true`) with `:atomics` traffic counters—no GenServer bottleneck on PTY/audio/desktop binary frames.
- **Pluggable multi-tenant admission (`TermbridgeRelay.Tenants.Store`)**:
  - `TB_TENANT_MODE=open` (default): Any cryptographically valid `/r/<64-hex-roomId>` room matching `SHA-256(X-Termbridge-Room-Key)` is admitted with default quotas (unless explicitly disabled/expired via the Admin API).
  - `TB_TENANT_MODE=managed`: Only explicitly registered, enabled, non-expired tenant rooms are admitted.
- **Optional private single-tenant root (`/`)**: Compatible with `packages/relay` (`TB_SECRET` + `/.well-known/termbridge`).

## Quick Start

```bash
mix deps.get
mix test

# Run in open multi-tenant mode on :7400
PORT=7400 mix run --no-halt

# Run in managed multi-tenant mode with Admin API and JSON persistence
PORT=7400 \
TB_TENANT_MODE=managed \
TB_ADMIN_TOKEN=change-me-strong-token \
TB_TENANTS_FILE=./data/tenants.json \
mix run --no-halt
```

## Connecting Existing Termbridge Clients & Host

### Multi-tenant room mode (`/r/<roomId>`)

1. Generate a tenant (in `managed` mode via Admin API, or generate any 32-byte base64url secret in `open` mode):
   ```bash
   curl -s -X POST http://127.0.0.1:7400/admin/tenants \
     -H "Authorization: Bearer $TB_ADMIN_TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"label": "Team A", "quotas": {"max_hosts": 4, "max_clients": 16}}'
   ```
   The response returns `room_path` (`/r/<room_id>`), `secret`, and `pairing_code` (`tb1_...`) **once** (the relay never stores raw secrets).

2. Point Termbridge Host & clients at the room URL:
   ```bash
   tb middle set "wss://relay.example.com/r/<room_id>"
   tb secret set "<secret>"
   ```
   Or set `TB_HOSTED_CLOUDFLARE_RELAY=wss://relay.example.com` and use standard `tb` pairing codes (`tb1_...`).

## Native Remote Herdr Tunnel (Computer B -> Relay -> Computer A)

### macOS Menu Bar App (Recommended, Zero Setup)

Download **`TermBridge-Herdr-macos-arm64.zip`** from [GitHub Releases](https://github.com/nomanker/termbridge-relay/releases) (or build locally with `./macos/scripts/build-app.sh`), unzip, and drag **`TermBridge Herdr.app`** to `/Applications`.

- Bundled with the Elixir runtime (~9 MB zipped, no Elixir installation required).
- Auto-imports `~/.termbridge/settings.json` (`middle`, `secret`, `tlsPin`), or supports 1-click **New Isolated Room**, **Copy Pairing Link**, and **Paste Import**.
- Toggle **Share Local Herdr** to expose this Mac's `~/.config/herdr/herdr.sock`.
- Shows all online machines in real time; click **Open in Herdr** to launch native `herdr` directly inside iTerm2 / Ghostty / WezTerm / Kitty / Terminal.app.

### CLI / Mix Usage

### On Computer A (where Herdr runs)

Reads `middle`, `secret`, `tlsPin` automatically from `~/.termbridge/settings.json` (or pass `--relay`, `--secret`, `--pin`):

```bash
mix tb.host --host-id mac-home --name "Home Mac"
```

### On Computer B (remote Mac/Linux with `herdr` installed)

1. Open the local Unix socket tunnel to `mac-home`:
   ```bash
   mix tb.herdr --host mac-home --socket /tmp/mac-home.sock
   ```
   *(If Computer B doesn't have `~/.termbridge/settings.json` configured, pass `--relay "wss://<server>:8001/r/<roomId>" --secret "<secret>" --pin "<tlsPin>"`.)*

2. Launch native `herdr` against that tunneled socket:
   ```bash
   HERDR_SOCKET_PATH=/tmp/mac-home.sock herdr
   ```
   Every `herdr` subcommand works over the tunnel too (`herdr status`, `herdr api snapshot`, etc.).

### Standalone Binary Usage (No Elixir Needed!)

Download the prebuilt archive for your platform (`macos-arm64`, `linux-x86_64`, or `linux-arm64`) from [GitHub Releases](https://github.com/nomanker/termbridge-relay/releases), extract it, and run directly:

```bash
# On Computer A (exposes local ~/.config/herdr/herdr.sock):
./bin/tb-host --host-id mac-home --relay "wss://<server>:8001/r/<roomId>" --secret "<secret>" --pin "<tlsPin>"

# On Computer B (one command: connects + launches native herdr + cleans up on exit!):
./bin/tb-herdr --host mac-home --relay "wss://<server>:8001/r/<roomId>" --secret "<secret>" --pin "<tlsPin>" --exec

# Or keep a persistent local Unix socket on Computer B:
./bin/tb-herdr --host mac-home --socket /tmp/mac-home.sock
HERDR_SOCKET_PATH=/tmp/mac-home.sock herdr
```

*(If `~/.termbridge/settings.json` already has `middle`, `secret`, `tlsPin`, you can omit `--relay`, `--secret`, and `--pin`.)*

## Admin API (`/admin/*`)

Enabled only when `TB_ADMIN_TOKEN` is set (`Authorization: Bearer <TB_ADMIN_TOKEN>`):

| Method & Path | Description |
|---|---|
| `GET /admin/stats` | Global live stats (active rooms, hosts, clients, bytes relayed) |
| `GET /admin/rooms` | List currently active rooms and byte counters |
| `DELETE /admin/rooms/:room_id` | Kick all live connections in a room (`4009`) |
| `GET /admin/tenants` | List registered tenants (never exposes raw secrets) |
| `GET /admin/tenants/:room_id` | Tenant details + live room status |
| `POST /admin/tenants` | Generate a new tenant secret, `room_id`, and `tb1_...` pairing code |
| `PUT /admin/tenants/:room_id` | Register/update tenant (`label`, `enabled`, `expires_at`, `quotas`); setting `enabled: false` immediately kicks active sockets |
| `DELETE /admin/tenants/:room_id` | Delete tenant and kick active sockets |

## Environment Variables

| Variable | Default | Description |
|---|---|---|
| `PORT` | `7400` | Listen port |
| `TB_RELAY_BIND` | `0.0.0.0` | Bind IP address |
| `TB_TENANT_MODE` | `open` | `open` (stateless rooms) or `managed` (allowlisted tenants) |
| `TB_ADMIN_TOKEN` | unset | Enables `/admin/*` Bearer-authenticated API |
| `TB_TENANTS_FILE` | unset | Optional JSON file path for persisting tenants atomically |
| `TB_ALLOW_PRIVATE_ROOT` | `true` | Enable `/` private single-tenant WebSocket endpoint |
| `TB_SECRET` | unset | Optional password for `/` private root endpoint |
| `TB_RELAY_ID` | random UUID | Stable relay node ID in `relay_topology` |
| `TB_RELAY_NAME` | `<OS> · <host>` | Display name in `relay_topology` |
| `TB_HEARTBEAT_MS` | `30000` | WebSocket ping/pong heartbeat interval |
| `TB_HANDSHAKE_TIMEOUT_MS` | `10000` | Max ms to complete `auth_response` + `hello` |
| `TB_ROOM_IDLE_TIMEOUT_MS` | `30000` | Idle time before empty room processes exit |
| `TB_MAX_HOSTS_PER_ROOM` | `16` | Default max hosts per room |
| `TB_MAX_CLIENTS_PER_ROOM` | `64` | Default max clients per room |
| `TB_MAX_FRAME_BYTES` | `4194304` | Default max WebSocket binary frame size (4 MiB) |
| `TB_MAX_MSGS_PER_SEC` | `1000` | Default per-socket message rate limit |
| `TB_TLS_CERT` / `TB_TLS_KEY` | unset | Serve native `wss://` (supports Termbridge self-signed cert + pin) |
| `TB_RELAY_NO_TLS` | `false` | Force plain `ws://` even if TLS paths are set |

## Deploy to Linux Server (No Docker, No Erlang Required)

Pre-built standalone Linux OTP releases (`x86_64` and `arm64`, with ERTS bundled) are published automatically on [GitHub Releases](https://github.com/nomanker/termbridge-relay/releases).

One-command install/upgrade via `systemd`:

```bash
curl -fsSL https://github.com/nomanker/termbridge-relay/releases/latest/download/install.sh \
  | sudo REPO="nomanker/termbridge-relay" bash
```

Then edit `/etc/termbridge-relay.env` (set a strong `TB_ADMIN_TOKEN` and desired `TB_TENANT_MODE`), and restart:

```bash
sudo nano /etc/termbridge-relay.env
sudo systemctl restart termbridge-relay
sudo systemctl status termbridge-relay
```

## Build Release Locally

```bash
MIX_ENV=prod mix release
PORT=7400 TB_TENANT_MODE=managed TB_ADMIN_TOKEN=... _build/prod/rel/termbridge_relay/bin/termbridge_relay start
```

### Android 电脑开发预览

在手机会话里点击 `http://localhost:8765`、`http://127.0.0.1:3000` 等开发链接，会打开当前电脑的内置预览。也可以从工作区顶部的「电脑开发预览」入口手动输入地址。电脑与手机只需连接同一中转配置，无需同一局域网；开发服务仍可只监听电脑的 loopback。

Android 与电脑 Host 都需更新到包含此功能的版本。现有中转服务器无需更改或开放开发端口。预览固定使用进入时的配置与电脑，不随其他界面的主机切换而改变。公网网页仍在系统浏览器打开。

预览支持 HTTP、HTTPS（保留证书校验）、WebSocket / HMR，并保留 localhost 安全来源。麦克风访问需要确认网页来源与 Android 录音授权；网页语音识别 API 的支持仍取决于 Android WebView，不能用麦克风授权替代浏览器语音识别能力。

实现使用独立 `:devbrowser` 进程的 WebView SOCKS5 代理，仅将 loopback 请求转发至 Host 的 `dev:<port>` / `dev6:<port>` 二进制流。公网子资源直接联网，Host 拒绝任意远程地址及无效端口，每个预览最多 16 个 TCP 隧道；关闭预览释放连接。主进程的终端和远程桌面不使用这个代理。
