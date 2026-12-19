using System.Net.Security;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.RegularExpressions;

namespace Tether.Core;

/// <summary>
/// TLS SHA-256 pinned ClientWebSocket helper for Termbridge Relay.
/// Supports self-signed wss://IP endpoints with leaf SHA-256 certificate pinning,
/// multi-tenant /r/<64-hex> room key headers, and serialized binary frame sending.
/// </summary>
public sealed class RelayConnection : IAsyncDisposable
{
    private static readonly Regex RoomPathRegex = new(@"^/r/[a-fA-F0-9]{64}$", RegexOptions.Compiled);

    private readonly ClientWebSocket _ws = new();
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private string? _lastTrustFailure;

    public string? LastTrustFailure => Volatile.Read(ref _lastTrustFailure);
    public WebSocketState State => _ws.State;

    public async Task ConnectAsync(
        RelayProfile profile,
        string? resolvedUrl = null,
        CancellationToken ct = default)
    {
        var urlString = string.IsNullOrWhiteSpace(resolvedUrl)
            ? await ProfileStore.ResolveRelayUrlAsync(profile, ct)
            : resolvedUrl.Trim();

        if (!Uri.TryCreate(urlString, UriKind.Absolute, out var uri))
        {
            throw new InvalidOperationException("无效的 Relay 地址");
        }

        _ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(25);

        if (RoomPathRegex.IsMatch(uri.AbsolutePath))
        {
            _ws.Options.SetRequestHeader("X-Termbridge-Room-Key", profile.Secret.Trim());
        }

        var expectedPin = profile.NormalizedPin;
        if (!string.IsNullOrEmpty(expectedPin))
        {
            _ws.Options.RemoteCertificateValidationCallback = (_, cert, _, _) =>
            {
                if (cert == null)
                {
                    Volatile.Write(ref _lastTrustFailure, "无法读取服务端 TLS 证书");
                    return false;
                }
                using var x509 = new X509Certificate2(cert);
                var der = x509.RawData;
                var actual = Convert.ToHexString(SHA256.HashData(der)).ToLowerInvariant();
                if (CryptographicOperations.FixedTimeEquals(
                        System.Text.Encoding.ASCII.GetBytes(actual),
                        System.Text.Encoding.ASCII.GetBytes(expectedPin)))
                {
                    Volatile.Write(ref _lastTrustFailure, null);
                    return true;
                }
                Volatile.Write(ref _lastTrustFailure, "TLS 证书指纹不匹配，请检查设置中的 TLS Pin");
                return false;
            };
        }

        await _ws.ConnectAsync(uri, ct);
    }

    public async Task SendBinaryAsync(ReadOnlyMemory<byte> frame, CancellationToken ct = default)
    {
        await _sendLock.WaitAsync(ct);
        try
        {
            if (_ws.State != WebSocketState.Open) return;
            await _ws.SendAsync(frame, WebSocketMessageType.Binary, endOfMessage: true, ct);
        }
        finally
        {
            _sendLock.Release();
        }
    }

    public async Task<byte[]?> ReceiveBinaryAsync(CancellationToken ct = default)
    {
        var buffer = new byte[64 * 1024];
        using var ms = new MemoryStream();
        while (true)
        {
            var res = await _ws.ReceiveAsync(buffer, ct);
            if (res.MessageType == WebSocketMessageType.Close)
            {
                return null;
            }
            if (res.Count > 0)
            {
                ms.Write(buffer, 0, res.Count);
            }
            if (res.EndOfMessage)
            {
                if (res.MessageType == WebSocketMessageType.Binary)
                {
                    return ms.ToArray();
                }
                ms.SetLength(0);
            }
        }
    }

    public async Task CloseAsync()
    {
        try
        {
            if (_ws.State is WebSocketState.Open or WebSocketState.CloseReceived)
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(1));
                await _ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "closed", cts.Token);
            }
        }
        catch
        {
            // Ignore close errors
        }
    }

    public async ValueTask DisposeAsync()
    {
        await CloseAsync();
        _ws.Dispose();
        _sendLock.Dispose();
    }
}
