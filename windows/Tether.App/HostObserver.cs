using Tether.Core;

namespace Tether.App;

internal sealed record ObserverSnapshot(
    string Status,
    string Detail,
    string ResolvedUrl,
    List<OnlineHost> Hosts
);

/// <summary>
/// Maintains a persistent outbound observer WebSocket to the active Relay profile
/// and emits real-time online host lists (`host_list_result`) to the UI.
/// </summary>
internal sealed class HostObserver : IDisposable
{
    private readonly object _lock = new();
    private readonly Action<ObserverSnapshot> _onSnapshot;
    private CancellationTokenSource? _cts;
    private ObserverSnapshot _snapshot = new("idle", "未配置中继", string.Empty, new());

    public ObserverSnapshot Snapshot
    {
        get { lock (_lock) return _snapshot; }
    }

    public HostObserver(Action<ObserverSnapshot> onSnapshot)
    {
        _onSnapshot = onSnapshot;
    }

    public void Restart(RelayProfile profile)
    {
        Stop();
        if (!profile.IsConfigured)
        {
            Publish(new ObserverSnapshot("idle", "请先导入配对链接或配置中继", string.Empty, new()));
            return;
        }
        var cts = new CancellationTokenSource();
        _cts = cts;
        _ = Task.Run(() => RunLoopAsync(profile, cts.Token), cts.Token);
    }

    public void Stop()
    {
        var cts = _cts;
        _cts = null;
        if (cts != null)
        {
            try { cts.Cancel(); } catch { }
            cts.Dispose();
        }
    }

    private void Publish(ObserverSnapshot snap)
    {
        lock (_lock) _snapshot = snap;
        _onSnapshot(snap);
    }

    private async Task RunLoopAsync(RelayProfile profile, CancellationToken ct)
    {
        int attempt = 0;
        var instanceId = Guid.NewGuid().ToString("D");

        while (!ct.IsCancellationRequested)
        {
            string resolvedUrl = string.Empty;
            await using var conn = new RelayConnection();
            try
            {
                Publish(new ObserverSnapshot("connecting", "正在连接中继...", string.Empty, Snapshot.Hosts));
                resolvedUrl = await ProfileStore.ResolveRelayUrlAsync(profile, ct);
                await conn.ConnectAsync(profile, resolvedUrl, ct);

                while (!ct.IsCancellationRequested)
                {
                    var frame = await conn.ReceiveBinaryAsync(ct);
                    if (frame == null || frame.Length == 0) break;
                    if (frame[0] != RelayFrame.TypeControl) continue;

                    var map = MsgPackCodec.Decode(frame.AsSpan(1)) as Dictionary<string, object?>;
                    var kind = map?.TryGetValue("t", out var tObj) == true ? tObj as string : null;
                    switch (kind)
                    {
                        case "auth_challenge":
                        {
                            var nonce = map!.TryGetValue("nonce", out var nObj) ? nObj as string ?? string.Empty : string.Empty;
                            bool required = !map.TryGetValue("required", out var rObj) || rObj is not false;
                            if (required && !string.IsNullOrEmpty(nonce))
                            {
                                var mac = RelayFrame.ComputeAuthHmacHex(profile.Secret, nonce);
                                await conn.SendBinaryAsync(RelayFrame.EncodeControl(new Dictionary<string, object?>
                                {
                                    ["t"] = "auth_response",
                                    ["mac"] = mac,
                                }), ct);
                            }

                            await conn.SendBinaryAsync(RelayFrame.EncodeControl(new Dictionary<string, object?>
                            {
                                ["t"] = "hello",
                                ["role"] = "client",
                                ["hostId"] = string.Empty,
                                ["name"] = $"Tether Windows ({Environment.MachineName})",
                                ["wantsHosts"] = true,
                                ["wantsTopology"] = false,
                                ["clientInstanceId"] = instanceId,
                            }), ct);
                            break;
                        }

                        case "host_list_result":
                        {
                            attempt = 0;
                            var hosts = ParseHosts(map!);
                            Publish(new ObserverSnapshot("connected", $"已连接 · {hosts.Count} 台在线", resolvedUrl, hosts));
                            break;
                        }

                        case "error":
                        {
                            var detail = map!.TryGetValue("message", out var mObj) ? mObj as string : "Relay 错误";
                            Publish(new ObserverSnapshot("error", detail ?? "Relay 错误", resolvedUrl, new()));
                            break;
                        }
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return;
            }
            catch (Exception ex)
            {
                var reason = conn.LastTrustFailure ?? ex.Message;
                Publish(new ObserverSnapshot("error", $"连接断开：{reason}", resolvedUrl, new()));
            }

            if (ct.IsCancellationRequested) return;
            attempt++;
            int delayMs = Math.Min(12_000, 1_500 * attempt);
            try { await Task.Delay(delayMs, ct); } catch (OperationCanceledException) { return; }
        }
    }

    private static List<OnlineHost> ParseHosts(Dictionary<string, object?> map)
    {
        var result = new List<OnlineHost>();
        if (!map.TryGetValue("hosts", out var hObj) || hObj is not List<object?> list) return result;
        foreach (var item in list)
        {
            if (item is not Dictionary<string, object?> d) continue;
            var id = d.TryGetValue("hostId", out var idObj) ? idObj as string ?? string.Empty : string.Empty;
            var name = d.TryGetValue("name", out var nObj) ? nObj as string ?? id : id;
            if (!string.IsNullOrWhiteSpace(id))
            {
                result.Add(new OnlineHost(id, name));
            }
        }
        return result;
    }

    public void Dispose()
    {
        Stop();
    }
}
