using System.Text;
using Tether.Core;

namespace TetherSshProxy;

/// <summary>
/// Lightweight OpenSSH ProxyCommand helper for Windows (`stdin` <-> Relay `"ssh"` stream <-> `stdout`).
/// Reads Relay credentials directly from `%APPDATA%\Tether\profiles.json` so zero secrets are written
/// into `%USERPROFILE%\.ssh\config`.
/// </summary>
internal static class Program
{
    public static async Task<int> Main(string[] args)
    {
        string? hostId = null;
        string? profileId = null;
        string target = "ssh";

        for (int i = 0; i < args.Length; i++)
        {
            switch (args[i])
            {
                case "--host" when i + 1 < args.Length:
                    hostId = args[++i];
                    break;
                case "--profile" when i + 1 < args.Length:
                    profileId = args[++i];
                    break;
                case "--target" when i + 1 < args.Length:
                    target = args[++i];
                    break;
                case "-h":
                case "--help":
                    Console.Error.WriteLine("Usage: TetherSshProxy --host <hostID> [--profile <profileID>] [--target ssh]");
                    return 0;
            }
        }

        if (string.IsNullOrWhiteSpace(hostId))
        {
            Console.Error.WriteLine("[TetherSshProxy] 缺少 --host <hostID> 参数");
            return 2;
        }

        var profile = LoadProfile(profileId);
        if (profile == null || !profile.IsConfigured)
        {
            Console.Error.WriteLine("[TetherSshProxy] 未找到 Tether 中继配置，请先打开 Tether 完成配对");
            return 2;
        }

        using var cts = new CancellationTokenSource();
        await using var conn = new RelayConnection();
        try
        {
            await conn.ConnectAsync(profile, ct: cts.Token);
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[TetherSshProxy] {conn.LastTrustFailure ?? ex.Message}");
            return 1;
        }

        const uint streamId = 1;
        var instanceId = Guid.NewGuid().ToString("D");
        Task? stdinTask = null;

        void StartStdinPump()
        {
            if (stdinTask != null) return;
            stdinTask = Task.Run(async () =>
            {
                using var stdin = Console.OpenStandardInput();
                var buf = new byte[32 * 1024];
                try
                {
                    while (!cts.IsCancellationRequested)
                    {
                        int n = await stdin.ReadAsync(buf, cts.Token);
                        if (n <= 0)
                        {
                            await conn.SendBinaryAsync(RelayFrame.EncodeStreamHalfClose(streamId), cts.Token);
                            break;
                        }
                        await conn.SendBinaryAsync(RelayFrame.EncodeStreamData(streamId, buf.AsSpan(0, n)), cts.Token);
                    }
                }
                catch
                {
                    // Stream closed or cancelled
                }
            }, cts.Token);
        }

        using var stdout = Console.OpenStandardOutput();
        try
        {
            while (!cts.IsCancellationRequested)
            {
                var frame = await conn.ReceiveBinaryAsync(cts.Token);
                if (frame == null || frame.Length == 0) break;

                byte fType = frame[0];
                switch (fType)
                {
                    case RelayFrame.TypeControl:
                    {
                        var decoded = MsgPackCodec.Decode(frame.AsSpan(1)) as Dictionary<string, object?>;
                        var kind = decoded?.TryGetValue("t", out var tObj) == true ? tObj as string : null;
                        if (kind == "auth_challenge")
                        {
                            var nonce = decoded!.TryGetValue("nonce", out var nObj) ? nObj as string ?? string.Empty : string.Empty;
                            bool required = !decoded.TryGetValue("required", out var rObj) || rObj is not false;
                            if (required && !string.IsNullOrEmpty(nonce))
                            {
                                var mac = RelayFrame.ComputeAuthHmacHex(profile.Secret, nonce);
                                await conn.SendBinaryAsync(RelayFrame.EncodeControl(new Dictionary<string, object?>
                                {
                                    ["t"] = "auth_response",
                                    ["mac"] = mac,
                                }), cts.Token);
                            }

                            await conn.SendBinaryAsync(RelayFrame.EncodeControl(new Dictionary<string, object?>
                            {
                                ["t"] = "hello",
                                ["role"] = "client",
                                ["hostId"] = hostId.Trim(),
                                ["name"] = "Tether Windows SSH Proxy",
                                ["wantsHosts"] = false,
                                ["wantsTopology"] = false,
                                ["clientInstanceId"] = instanceId,
                            }), cts.Token);

                            await conn.SendBinaryAsync(RelayFrame.EncodeStreamOpen(streamId, target), cts.Token);
                        }
                        else if (kind == "error")
                        {
                            var detail = decoded!.TryGetValue("message", out var mObj) ? mObj as string : null;
                            Console.Error.WriteLine($"[TetherSshProxy] {detail ?? "Relay 错误"}");
                            return 1;
                        }
                        break;
                    }

                    case RelayFrame.TypeStreamOpenOk when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == streamId:
                        StartStdinPump();
                        break;

                    case RelayFrame.TypeStreamData when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == streamId:
                        StartStdinPump();
                        if (frame.Length > 5)
                        {
                            await stdout.WriteAsync(frame.AsMemory(5), cts.Token);
                            await stdout.FlushAsync(cts.Token);
                        }
                        break;

                    case RelayFrame.TypeStreamHalfClose when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == streamId:
                    case RelayFrame.TypeStreamClose when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == streamId:
                        cts.Cancel();
                        return 0;

                    case RelayFrame.TypeStreamError when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == streamId:
                    {
                        var reason = Encoding.UTF8.GetString(frame, 5, frame.Length - 5);
                        if (reason.Contains("unsupported tunnel target", StringComparison.OrdinalIgnoreCase))
                        {
                            Console.Error.WriteLine("[TetherSshProxy] 远端 Mac 版本较旧，请先将远端 Mac 的 Tether 升级至 v0.12.0+ 以支持原生 SSH 隧道");
                        }
                        else
                        {
                            Console.Error.WriteLine($"[TetherSshProxy] {reason}");
                        }
                        return 1;
                    }
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[TetherSshProxy] 连接中断: {ex.Message}");
            return 1;
        }
    }

    private static RelayProfile? LoadProfile(string? profileId)
    {
        var envUrl = Environment.GetEnvironmentVariable("TB_RELAY_URL");
        if (!string.IsNullOrWhiteSpace(envUrl))
        {
            return new RelayProfile
            {
                Id = "env",
                ProfileName = "env",
                RelayUrl = envUrl,
                DiscoveryUrl = Environment.GetEnvironmentVariable("TB_DISCOVERY_URL") ?? string.Empty,
                DiscoveryToken = Environment.GetEnvironmentVariable("TB_DISCOVERY_TOKEN") ?? string.Empty,
                Secret = Environment.GetEnvironmentVariable("TB_SECRET") ?? string.Empty,
                TlsPin = Environment.GetEnvironmentVariable("TB_TLS_PIN") ?? string.Empty,
            };
        }
        var store = ProfileStore.Load();
        if (!string.IsNullOrWhiteSpace(profileId))
        {
            var match = store.Profiles.FirstOrDefault(p => p.Id == profileId);
            if (match != null) return match;
        }
        return store.ActiveProfile;
    }
}
