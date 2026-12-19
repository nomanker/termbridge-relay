using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Web;
using System.Windows;
using System.Windows.Threading;
using Tether.Core;

namespace Tether.App;

/// <summary>
/// Loopback-only HTTP + RFC 6455 WebSocket server (`127.0.0.1:<ephemeral>`) authenticated
/// by a per-launch 256-bit random token. Zero admin privileges or URLACL reservations required.
/// </summary>
internal sealed class LocalBridgeServer : IDisposable
{
    private readonly string _wwwroot;
    private readonly Dispatcher _dispatcher;
    private readonly string _token;
    private readonly TcpListener _listener;
    private readonly CancellationTokenSource _cts = new();
    private readonly ConcurrentDictionary<Guid, WebSocket> _controlClients = new();
    private readonly object _storeLock = new();
    private readonly HostObserver _observer;
    private ProfileStoreData _store;

    public int Port { get; private set; }
    public string IndexUrl => $"http://127.0.0.1:{Port}/index.html?token={_token}";

    public LocalBridgeServer(string wwwroot, Dispatcher dispatcher)
    {
        _wwwroot = wwwroot;
        _dispatcher = dispatcher;
        _token = Convert.ToHexString(RandomNumberGenerator.GetBytes(24)).ToLowerInvariant();
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _store = ProfileStore.Load();
        _observer = new HostObserver(OnObserverSnapshot);
    }

    public void Start()
    {
        _listener.Start();
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _observer.Restart(_store.ActiveProfile);
        _ = Task.Run(() => AcceptLoopAsync(_cts.Token), _cts.Token);
    }

    private void OnObserverSnapshot(ObserverSnapshot snap)
    {
        var payload = BuildStateEventJson();
        _ = BroadcastControlTextAsync(payload);
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync(ct);
            }
            catch
            {
                break;
            }
            client.NoDelay = true;
            _ = Task.Run(() => HandleTcpClientAsync(client, ct), ct);
        }
    }

    private async Task HandleTcpClientAsync(TcpClient client, CancellationToken ct)
    {
        using (client)
        await using (var stream = client.GetStream())
        {
            var req = await ReadHttpRequestAsync(stream, ct);
            if (req == null) return;

            var (path, query, headers) = req.Value;
            if (!string.Equals(query["token"], _token, StringComparison.Ordinal))
            {
                await WriteHttpResponseAsync(stream, 403, "text/plain; charset=utf-8", "Forbidden"u8.ToArray(), ct);
                return;
            }

            if (headers.TryGetValue("upgrade", out var upgrade) &&
                upgrade.Equals("websocket", StringComparison.OrdinalIgnoreCase) &&
                headers.TryGetValue("sec-websocket-key", out var wsKey))
            {
                var acceptKey = ComputeWebSocketAccept(wsKey);
                var handshake =
                    "HTTP/1.1 101 Switching Protocols\r\n" +
                    "Upgrade: websocket\r\n" +
                    "Connection: Upgrade\r\n" +
                    $"Sec-WebSocket-Accept: {acceptKey}\r\n\r\n";
                await stream.WriteAsync(Encoding.ASCII.GetBytes(handshake), ct);
                await stream.FlushAsync(ct);

                using var ws = WebSocket.CreateFromStream(stream, isServer: true, subProtocol: null, keepAliveInterval: TimeSpan.FromSeconds(25));
                if (path == "/api/control")
                {
                    await HandleControlWebSocketAsync(ws, ct);
                }
                else if (path == "/api/desktop")
                {
                    await HandleDesktopWebSocketAsync(ws, query, ct);
                }
                return;
            }

            await ServeStaticFileAsync(stream, path, ct);
        }
    }

    private async Task ServeStaticFileAsync(NetworkStream stream, string path, CancellationToken ct)
    {
        var rel = path.TrimStart('/');
        if (string.IsNullOrEmpty(rel)) rel = "index.html";
        if (rel.Contains("..") || rel.Contains('\\'))
        {
            await WriteHttpResponseAsync(stream, 400, "text/plain; charset=utf-8", "Bad Request"u8.ToArray(), ct);
            return;
        }

        var full = Path.Combine(_wwwroot, rel);
        if (!File.Exists(full))
        {
            await WriteHttpResponseAsync(stream, 404, "text/plain; charset=utf-8", "Not Found"u8.ToArray(), ct);
            return;
        }

        var mime = Path.GetExtension(full).ToLowerInvariant() switch
        {
            ".html" => "text/html; charset=utf-8",
            ".js" => "application/javascript; charset=utf-8",
            ".css" => "text/css; charset=utf-8",
            ".svg" => "image/svg+xml",
            ".png" => "image/png",
            _ => "application/octet-stream",
        };
        var body = await File.ReadAllBytesAsync(full, ct);
        await WriteHttpResponseAsync(stream, 200, mime, body, ct);
    }

    private async Task HandleControlWebSocketAsync(WebSocket ws, CancellationToken ct)
    {
        var id = Guid.NewGuid();
        _controlClients[id] = ws;
        try
        {
            await SendTextAsync(ws, BuildStateEventJson(), ct);

            var buf = new byte[32 * 1024];
            using var ms = new MemoryStream();
            while (!ct.IsCancellationRequested && ws.State == WebSocketState.Open)
            {
                var res = await ws.ReceiveAsync(buf, ct);
                if (res.MessageType == WebSocketMessageType.Close) break;
                if (res.Count > 0) ms.Write(buf, 0, res.Count);
                if (!res.EndOfMessage) continue;

                var text = Encoding.UTF8.GetString(ms.ToArray());
                ms.SetLength(0);
                if (string.IsNullOrWhiteSpace(text)) continue;

                var reply = await HandleControlCommandAsync(text, ct);
                if (reply != null)
                {
                    await SendTextAsync(ws, reply, ct);
                }
            }
        }
        catch
        {
            // Client disconnected
        }
        finally
        {
            _controlClients.TryRemove(id, out _);
        }
    }

    private async Task<string?> HandleControlCommandAsync(string rawJson, CancellationToken ct)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            var root = doc.RootElement;
            var reqId = root.TryGetProperty("reqId", out var rEl) ? rEl.GetString() : null;
            var cmd = root.TryGetProperty("cmd", out var cEl) ? cEl.GetString() ?? string.Empty : string.Empty;

            object result = cmd switch
            {
                "get_state" => BuildStatePayload(),
                "select_profile" => SelectProfile(root.GetProperty("profileId").GetString() ?? string.Empty),
                "create_profile" => CreateProfile(root.TryGetProperty("name", out var n) ? n.GetString() ?? "新配置" : "新配置"),
                "delete_profile" => DeleteProfile(root.GetProperty("profileId").GetString() ?? string.Empty),
                "save_profile" => SaveProfile(root.GetProperty("profile")),
                "import_pairing" => ImportPairing(root.TryGetProperty("uri", out var u) ? u.GetString() ?? string.Empty : string.Empty),
                "import_clipboard_pairing" => await ImportClipboardPairingAsync(),
                "test_discovery" => await TestDiscoveryAsync(
                    root.TryGetProperty("discoveryURL", out var du) ? du.GetString() ?? string.Empty : string.Empty,
                    root.TryGetProperty("discoveryToken", out var dt) ? dt.GetString() ?? string.Empty : string.Empty,
                    root.TryGetProperty("relayURL", out var ru) ? ru.GetString() ?? string.Empty : string.Empty,
                    ct),
                "open_ssh" => OpenSshTerminal(
                    root.GetProperty("hostId").GetString() ?? string.Empty,
                    root.TryGetProperty("hostName", out var hn) ? hn.GetString() ?? string.Empty : string.Empty),
                "check_update" => await CheckUpdateAsync(ct),
                "open_url" => OpenExternalUrl(root.GetProperty("url").GetString() ?? string.Empty),
                _ => new { ok = false, error = $"unknown command: {cmd}" },
            };

            return JsonSerializer.Serialize(new { type = "reply", reqId, ok = true, data = result });
        }
        catch (Exception ex)
        {
            string? reqId = null;
            try
            {
                using var d = JsonDocument.Parse(rawJson);
                if (d.RootElement.TryGetProperty("reqId", out var r)) reqId = r.GetString();
            }
            catch { }
            return JsonSerializer.Serialize(new { type = "reply", reqId, ok = false, error = ex.Message });
        }
    }

    private object SelectProfile(string profileId)
    {
        RelayProfile active;
        lock (_storeLock)
        {
            if (_store.Profiles.Any(p => p.Id == profileId))
            {
                _store.ActiveProfileId = profileId;
                ProfileStore.Save(_store);
            }
            active = _store.ActiveProfile;
        }
        _observer.Restart(active);
        _ = BroadcastControlTextAsync(BuildStateEventJson());
        return BuildStatePayload();
    }

    private object CreateProfile(string name)
    {
        RelayProfile active;
        lock (_storeLock)
        {
            var created = new RelayProfile { ProfileName = string.IsNullOrWhiteSpace(name) ? $"配置 {_store.Profiles.Count + 1}" : name.Trim() };
            _store.Profiles.Add(created);
            _store.ActiveProfileId = created.Id;
            ProfileStore.Save(_store);
            active = created;
        }
        _observer.Restart(active);
        _ = BroadcastControlTextAsync(BuildStateEventJson());
        return BuildStatePayload();
    }

    private object DeleteProfile(string profileId)
    {
        RelayProfile active;
        lock (_storeLock)
        {
            if (_store.Profiles.Count > 1)
            {
                _store.Profiles.RemoveAll(p => p.Id == profileId);
                if (!_store.Profiles.Any(p => p.Id == _store.ActiveProfileId))
                {
                    _store.ActiveProfileId = _store.Profiles[0].Id;
                }
                ProfileStore.Save(_store);
            }
            active = _store.ActiveProfile;
        }
        _observer.Restart(active);
        _ = BroadcastControlTextAsync(BuildStateEventJson());
        return BuildStatePayload();
    }

    private object SaveProfile(JsonElement el)
    {
        RelayProfile active;
        lock (_storeLock)
        {
            var id = el.TryGetProperty("id", out var idEl) ? idEl.GetString() : _store.ActiveProfile.Id;
            var target = _store.Profiles.FirstOrDefault(p => p.Id == id) ?? _store.ActiveProfile;
            if (el.TryGetProperty("profileName", out var pn)) target.ProfileName = (pn.GetString() ?? "默认").Trim();
            if (el.TryGetProperty("relayURL", out var ru)) target.RelayUrl = (ru.GetString() ?? string.Empty).Trim();
            if (el.TryGetProperty("discoveryURL", out var du)) target.DiscoveryUrl = (du.GetString() ?? string.Empty).Trim();
            if (el.TryGetProperty("discoveryToken", out var dt)) target.DiscoveryToken = (dt.GetString() ?? string.Empty).Trim();
            if (el.TryGetProperty("secret", out var sec)) target.Secret = (sec.GetString() ?? string.Empty).Trim();
            if (el.TryGetProperty("tlsPin", out var pin)) target.TlsPin = (pin.GetString() ?? string.Empty).Trim();
            _store.ActiveProfileId = target.Id;
            ProfileStore.Save(_store);
            active = target;
        }
        _observer.Restart(active);
        _ = BroadcastControlTextAsync(BuildStateEventJson());
        return BuildStatePayload();
    }

    private object ImportPairing(string rawUri)
    {
        var parsed = ProfileStore.ParsePairingUri(rawUri);
        if (parsed == null)
        {
            throw new InvalidOperationException("无效的 termbridge://pair 配对链接");
        }
        RelayProfile active;
        lock (_storeLock)
        {
            var targetName = string.IsNullOrWhiteSpace(parsed.ProfileName) ? null : parsed.ProfileName;
            RelayProfile? match = null;
            if (targetName != null)
            {
                match = _store.Profiles.FirstOrDefault(p => p.ProfileName.Equals(targetName, StringComparison.OrdinalIgnoreCase));
            }
            if (match == null && !_store.ActiveProfile.IsConfigured)
            {
                match = _store.ActiveProfile;
            }
            if (match == null)
            {
                match = new RelayProfile { ProfileName = targetName ?? $"配置 {_store.Profiles.Count + 1}" };
                _store.Profiles.Add(match);
            }
            if (!string.IsNullOrWhiteSpace(parsed.RelayUrl)) match.RelayUrl = parsed.RelayUrl;
            match.Secret = parsed.Secret;
            match.TlsPin = parsed.TlsPin;
            match.DiscoveryUrl = parsed.DiscoveryUrl;
            match.DiscoveryToken = parsed.DiscoveryToken;
            if (targetName != null) match.ProfileName = targetName;
            _store.ActiveProfileId = match.Id;
            ProfileStore.Save(_store);
            active = match;
        }
        _observer.Restart(active);
        _ = BroadcastControlTextAsync(BuildStateEventJson());
        return new { imported = true, profileName = active.ProfileName, state = BuildStatePayload() };
    }

    private async Task<object> ImportClipboardPairingAsync()
    {
        var clipText = await _dispatcher.InvokeAsync(() =>
            Clipboard.ContainsText() ? Clipboard.GetText() : string.Empty);
        if (string.IsNullOrWhiteSpace(clipText))
        {
            throw new InvalidOperationException("剪贴板中没有文本内容，请先从 Mac 端复制配对链接");
        }
        return ImportPairing(clipText);
    }

    private static async Task<object> TestDiscoveryAsync(string discoveryUrl, string token, string template, CancellationToken ct)
    {
        var temp = new RelayProfile
        {
            DiscoveryUrl = discoveryUrl,
            DiscoveryToken = token,
            RelayUrl = template,
        };
        var resolved = await ProfileStore.ResolveRelayUrlAsync(temp, ct);
        return new { resolvedUrl = resolved };
    }

    private object OpenSshTerminal(string hostId, string hostName)
    {
        if (string.IsNullOrWhiteSpace(hostId)) throw new InvalidOperationException("缺少目标主机 ID");
        RelayProfile active;
        lock (_storeLock) active = _store.ActiveProfile;

        var proxyExe = Path.Combine(AppContext.BaseDirectory, "TetherSshProxy.exe");
        var snap = _observer.Snapshot;
        var target = snap.Hosts.FirstOrDefault(h => h.HostId == hostId) ?? new OnlineHost(hostId, string.IsNullOrWhiteSpace(hostName) ? hostId : hostName);
        var alias = SshConfigManager.SyncHost(target, snap.Hosts, active.Id, proxyExe);

        var sshCmd = $"echo 正在通过 Tether SSH 隧道连接 {target.Name} ({alias})... && echo 提示：登录后可直接输入 herdr 进入远端终端 && ssh {alias}";
        bool launched = TryStartProcess("wt.exe", $"new-tab --title \"Tether SSH · {target.Name}\" cmd /k \"{sshCmd}\"")
            || TryStartProcess("powershell.exe", $"-NoExit -Command \"Write-Host 'Tether SSH · {target.Name} ({alias})'; ssh {alias}\"")
            || TryStartProcess("cmd.exe", $"/k \"{sshCmd}\"");

        if (!launched)
        {
            throw new InvalidOperationException($"已写入 %USERPROFILE%\\.ssh\\config（别名 {alias}），但未能拉起终端，请手动执行：ssh {alias}");
        }
        return new { alias, command = $"ssh {alias}" };
    }

    private static bool TryStartProcess(string fileName, string arguments)
    {
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = fileName,
                Arguments = arguments,
                UseShellExecute = true,
            });
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static async Task<object> CheckUpdateAsync(CancellationToken ct)
    {
        var info = await AppUpdater.CheckLatestAsync(ct);
        if (info == null)
        {
            return new { hasUpdate = false, currentVersion = AppUpdater.CurrentVersion };
        }
        return new
        {
            hasUpdate = true,
            currentVersion = AppUpdater.CurrentVersion,
            version = info.Version,
            tagName = info.TagName,
            releaseUrl = info.ReleaseUrl,
            downloadUrl = info.DownloadUrl,
            assetName = info.AssetName,
            sizeBytes = info.SizeBytes,
        };
    }

    private static object OpenExternalUrl(string url)
    {
        if (Uri.TryCreate(url, UriKind.Absolute, out var uri) &&
            (uri.Scheme == "https" || uri.Scheme == "http"))
        {
            Process.Start(new ProcessStartInfo { FileName = uri.ToString(), UseShellExecute = true });
            return new { opened = true };
        }
        throw new InvalidOperationException("无效的外部链接");
    }

    private async Task HandleDesktopWebSocketAsync(WebSocket ws, System.Collections.Specialized.NameValueCollection query, CancellationToken ct)
    {
        var hostId = query["hostId"] ?? string.Empty;
        var preset = query["preset"] ?? "hd";
        int maxWidth = int.TryParse(query["maxWidth"], out var mw) ? mw : 1920;
        int fps = int.TryParse(query["fps"], out var f) ? f : 30;
        int bitrate = int.TryParse(query["bitrate"], out var br) ? br : 2400;
        bool audio = query["audio"] != "0";
        bool clipboard = query["clipboard"] != "0";

        RelayProfile active;
        lock (_storeLock) active = _store.ActiveProfile;
        var resolvedUrl = _observer.Snapshot.ResolvedUrl;

        var proxy = new DesktopSessionProxy(
            active,
            string.IsNullOrWhiteSpace(resolvedUrl) ? null : resolvedUrl,
            hostId,
            preset,
            maxWidth,
            fps,
            bitrate,
            audio,
            clipboard,
            _dispatcher);
        await proxy.RunAsync(ws, ct);
    }

    private object BuildStatePayload()
    {
        var snap = _observer.Snapshot;
        lock (_storeLock)
        {
            return new
            {
                appVersion = AppUpdater.CurrentVersion,
                activeProfileId = _store.ActiveProfile.Id,
                profiles = _store.Profiles,
                status = snap.Status,
                detail = snap.Detail,
                hosts = snap.Hosts,
            };
        }
    }

    private string BuildStateEventJson() =>
        JsonSerializer.Serialize(new { type = "state", data = BuildStatePayload() });

    private async Task BroadcastControlTextAsync(string text)
    {
        var bytes = Encoding.UTF8.GetBytes(text);
        foreach (var kv in _controlClients)
        {
            try
            {
                if (kv.Value.State == WebSocketState.Open)
                {
                    await kv.Value.SendAsync(bytes, WebSocketMessageType.Text, endOfMessage: true, _cts.Token);
                }
            }
            catch
            {
                _controlClients.TryRemove(kv.Key, out _);
            }
        }
    }

    private static async Task SendTextAsync(WebSocket ws, string text, CancellationToken ct)
    {
        if (ws.State != WebSocketState.Open) return;
        var bytes = Encoding.UTF8.GetBytes(text);
        await ws.SendAsync(bytes, WebSocketMessageType.Text, endOfMessage: true, ct);
    }

    private static string ComputeWebSocketAccept(string key)
    {
        var combined = key.Trim() + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
        return Convert.ToBase64String(SHA1.HashData(Encoding.ASCII.GetBytes(combined)));
    }

    private static async Task<(string Path, System.Collections.Specialized.NameValueCollection Query, Dictionary<string, string> Headers)?> ReadHttpRequestAsync(
        NetworkStream stream,
        CancellationToken ct)
    {
        var buf = new byte[8192];
        int total = 0;
        while (total < buf.Length)
        {
            int n = await stream.ReadAsync(buf.AsMemory(total, buf.Length - total), ct);
            if (n <= 0) return null;
            total += n;
            var str = Encoding.ASCII.GetString(buf, 0, total);
            int headerEnd = str.IndexOf("\r\n\r\n", StringComparison.Ordinal);
            if (headerEnd >= 0)
            {
                var lines = str[..headerEnd].Split("\r\n");
                if (lines.Length == 0) return null;
                var parts = lines[0].Split(' ');
                if (parts.Length < 2) return null;
                var rawTarget = parts[1];
                var qIdx = rawTarget.IndexOf('?');
                var path = qIdx >= 0 ? rawTarget[..qIdx] : rawTarget;
                var query = HttpUtility.ParseQueryString(qIdx >= 0 ? rawTarget[(qIdx + 1)..] : string.Empty);

                var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                for (int i = 1; i < lines.Length; i++)
                {
                    int colon = lines[i].IndexOf(':');
                    if (colon > 0)
                    {
                        headers[lines[i][..colon].Trim()] = lines[i][(colon + 1)..].Trim();
                    }
                }
                return (path, query, headers);
            }
        }
        return null;
    }

    private static async Task WriteHttpResponseAsync(NetworkStream stream, int statusCode, string contentType, byte[] body, CancellationToken ct)
    {
        var reason = statusCode switch
        {
            200 => "OK",
            400 => "Bad Request",
            403 => "Forbidden",
            404 => "Not Found",
            _ => "Error",
        };
        var head =
            $"HTTP/1.1 {statusCode} {reason}\r\n" +
            $"Content-Type: {contentType}\r\n" +
            $"Content-Length: {body.Length}\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(head), ct);
        await stream.WriteAsync(body, ct);
        await stream.FlushAsync(ct);
    }

    public void Dispose()
    {
        _cts.Cancel();
        _observer.Dispose();
        try { _listener.Stop(); } catch { }
        foreach (var kv in _controlClients)
        {
            try { kv.Value.Abort(); } catch { }
        }
        _controlClients.Clear();
        _cts.Dispose();
    }
}
