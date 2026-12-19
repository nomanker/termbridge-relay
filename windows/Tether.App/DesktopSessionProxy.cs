using System.Buffers.Binary;
using System.IO;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Windows.Threading;
using Tether.Core;

namespace Tether.App;

/// <summary>
/// Bridges one active Remote Desktop session between the local WebView2 binary WebSocket
/// and the remote Mac's `"desktop"` stream over Termbridge Relay.
/// Also handles bidirectional Windows <-> Mac clipboard sync directly via Win32 Clipboard API.
/// </summary>
internal sealed class DesktopSessionProxy
{
    private const byte MsgHello = 0x01;
    private const byte MsgStatus = 0x04;
    private const byte MsgClipboard = 0x05;

    private const byte CmdConfig = 0x10;
    private const byte CmdClipboard = 0x14;
    private const byte CmdLocalFlushClipboard = 0xFE;

    private const int MaxPacketBytes = 4 * 1024 * 1024;
    private const uint StreamId = 1;

    private readonly RelayProfile _profile;
    private readonly string? _resolvedUrl;
    private readonly string _hostId;
    private readonly string _preset;
    private readonly int _maxWidth;
    private readonly int _fps;
    private readonly int _bitrateKbps;
    private readonly bool _initialAudio;
    private readonly bool _initialClipboard;
    private readonly Dispatcher _dispatcher;

    public DesktopSessionProxy(
        RelayProfile profile,
        string? resolvedUrl,
        string hostId,
        string preset,
        int maxWidth,
        int fps,
        int bitrateKbps,
        bool initialAudio,
        bool initialClipboard,
        Dispatcher dispatcher)
    {
        _profile = profile;
        _resolvedUrl = resolvedUrl;
        _hostId = hostId;
        _preset = preset;
        _maxWidth = maxWidth;
        _fps = fps;
        _bitrateKbps = bitrateKbps;
        _initialAudio = initialAudio;
        _initialClipboard = initialClipboard;
        _dispatcher = dispatcher;
    }

    public async Task RunAsync(WebSocket browserWs, CancellationToken outerCt)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(outerCt);
        await using var relay = new RelayConnection();
        var browserSendLock = new SemaphoreSlim(1, 1);
        bool streamOpened = false;
        bool clipboardAllowed = _initialClipboard;
        bool remoteSupportsClipboard = false;

        async Task SendBrowserBinaryAsync(ReadOnlyMemory<byte> packet)
        {
            await browserSendLock.WaitAsync(cts.Token);
            try
            {
                if (browserWs.State == WebSocketState.Open)
                {
                    await browserWs.SendAsync(packet, WebSocketMessageType.Binary, endOfMessage: true, cts.Token);
                }
            }
            catch
            {
                cts.Cancel();
            }
            finally
            {
                browserSendLock.Release();
            }
        }

        async Task SendBrowserErrorStatusAsync(string message)
        {
            var json = JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object?>
            {
                ["t"] = "error",
                ["message"] = message,
            });
            var pkt = new byte[1 + json.Length];
            pkt[0] = MsgStatus;
            Buffer.BlockCopy(json, 0, pkt, 1, json.Length);
            await SendBrowserBinaryAsync(pkt);
        }

        async Task SendDesktopPacketToRelayAsync(byte type, ReadOnlyMemory<byte> payload)
        {
            if (!streamOpened) return;
            var framed = new byte[5 + payload.Length];
            BinaryPrimitives.WriteUInt32BigEndian(framed.AsSpan(0, 4), (uint)(1 + payload.Length));
            framed[4] = type;
            payload.Span.CopyTo(framed.AsSpan(5));

            const int chunkSize = 65_536;
            int offset = 0;
            while (offset < framed.Length)
            {
                int len = Math.Min(chunkSize, framed.Length - offset);
                var rf = RelayFrame.EncodeStreamData(StreamId, framed.AsSpan(offset, len));
                await relay.SendBinaryAsync(rf, cts.Token);
                offset += len;
            }
        }

        using var clipboard = new ClipboardSync(_dispatcher, (kind, data) =>
        {
            if (!clipboardAllowed || !remoteSupportsClipboard || !streamOpened) return;
            var body = new byte[1 + data.Length];
            body[0] = kind;
            Buffer.BlockCopy(data, 0, body, 1, data.Length);
            _ = Task.Run(async () =>
            {
                try { await SendDesktopPacketToRelayAsync(CmdClipboard, body); } catch { }
            });
        });

        try
        {
            await relay.ConnectAsync(_profile, _resolvedUrl, cts.Token);
        }
        catch (Exception ex)
        {
            await SendBrowserErrorStatusAsync(relay.LastTrustFailure ?? $"连接 Relay 失败: {ex.Message}");
            return;
        }

        var instanceId = Guid.NewGuid().ToString("D");

        // Task 1: Browser WebSocket -> Relay desktop stream
        var browserToRelay = Task.Run(async () =>
        {
            var buf = new byte[64 * 1024];
            using var ms = new MemoryStream();
            try
            {
                while (!cts.IsCancellationRequested && browserWs.State == WebSocketState.Open)
                {
                    var res = await browserWs.ReceiveAsync(buf, cts.Token);
                    if (res.MessageType == WebSocketMessageType.Close) break;
                    if (res.Count > 0) ms.Write(buf, 0, res.Count);
                    if (!res.EndOfMessage) continue;

                    var msg = ms.ToArray();
                    ms.SetLength(0);
                    if (msg.Length == 0 || res.MessageType != WebSocketMessageType.Binary) continue;

                    byte cmdType = msg[0];
                    if (cmdType == CmdLocalFlushClipboard)
                    {
                        clipboard.FlushNowIfChanged();
                        continue;
                    }
                    if (cmdType == CmdConfig && msg.Length > 1)
                    {
                        try
                        {
                            using var doc = JsonDocument.Parse(msg.AsMemory(1));
                            if (doc.RootElement.TryGetProperty("clipboardSync", out var clipEl) &&
                                clipEl.ValueKind is JsonValueKind.True or JsonValueKind.False)
                            {
                                clipboardAllowed = clipEl.GetBoolean();
                                clipboard.SetEnabled(clipboardAllowed && remoteSupportsClipboard, pushNow: clipboardAllowed && remoteSupportsClipboard);
                            }
                        }
                        catch { }
                    }

                    await SendDesktopPacketToRelayAsync(cmdType, msg.AsMemory(1));
                }
            }
            catch
            {
                // Browser closed
            }
            finally
            {
                cts.Cancel();
            }
        }, cts.Token);

        // Task 2: Relay desktop stream -> Browser WebSocket
        var rxBuf = new List<byte>(128 * 1024);
        try
        {
            while (!cts.IsCancellationRequested)
            {
                var frame = await relay.ReceiveBinaryAsync(cts.Token);
                if (frame == null || frame.Length == 0) break;

                switch (frame[0])
                {
                    case RelayFrame.TypeControl:
                    {
                        var map = MsgPackCodec.Decode(frame.AsSpan(1)) as Dictionary<string, object?>;
                        var kind = map?.TryGetValue("t", out var tObj) == true ? tObj as string : null;
                        if (kind == "auth_challenge")
                        {
                            var nonce = map!.TryGetValue("nonce", out var nObj) ? nObj as string ?? string.Empty : string.Empty;
                            bool required = !map.TryGetValue("required", out var rObj) || rObj is not false;
                            if (required && !string.IsNullOrEmpty(nonce))
                            {
                                var mac = RelayFrame.ComputeAuthHmacHex(_profile.Secret, nonce);
                                await relay.SendBinaryAsync(RelayFrame.EncodeControl(new Dictionary<string, object?>
                                {
                                    ["t"] = "auth_response",
                                    ["mac"] = mac,
                                }), cts.Token);
                            }

                            await relay.SendBinaryAsync(RelayFrame.EncodeControl(new Dictionary<string, object?>
                            {
                                ["t"] = "hello",
                                ["role"] = "client",
                                ["hostId"] = _hostId,
                                ["name"] = "Tether Windows Desktop",
                                ["wantsHosts"] = false,
                                ["wantsTopology"] = false,
                                ["clientInstanceId"] = instanceId,
                            }), cts.Token);

                            await relay.SendBinaryAsync(RelayFrame.EncodeStreamOpen(StreamId, "desktop"), cts.Token);
                        }
                        else if (kind == "error")
                        {
                            var detail = map!.TryGetValue("message", out var mObj) ? mObj as string : "Relay 错误";
                            await SendBrowserErrorStatusAsync(detail ?? "Relay 错误");
                            cts.Cancel();
                        }
                        break;
                    }

                    case RelayFrame.TypeStreamOpenOk when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == StreamId:
                    {
                        streamOpened = true;
                        var cfgBytes = JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object?>
                        {
                            ["preset"] = _preset,
                            ["maxWidth"] = _maxWidth,
                            ["fps"] = _fps,
                            ["bitrateKbps"] = _bitrateKbps,
                            ["clipboardSync"] = _initialClipboard,
                            ["audio"] = _initialAudio,
                        });
                        await SendDesktopPacketToRelayAsync(CmdConfig, cfgBytes);
                        break;
                    }

                    case RelayFrame.TypeStreamData when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == StreamId:
                    {
                        for (int i = 5; i < frame.Length; i++) rxBuf.Add(frame[i]);
                        int offset = 0;
                        int total = rxBuf.Count;
                        var raw = rxBuf.ToArray();

                        while (total - offset >= 4)
                        {
                            int pktLen = (int)BinaryPrimitives.ReadUInt32BigEndian(raw.AsSpan(offset, 4));
                            if (pktLen < 1 || pktLen > MaxPacketBytes)
                            {
                                await SendBrowserErrorStatusAsync("H.264 视频流帧头异常");
                                cts.Cancel();
                                break;
                            }
                            if (total - offset < 4 + pktLen) break;

                            byte pktType = raw[offset + 4];
                            int payloadOffset = offset + 5;
                            int payloadLen = pktLen - 1;

                            if (pktType == MsgClipboard)
                            {
                                if (payloadLen >= 2)
                                {
                                    byte clipKind = raw[payloadOffset];
                                    var clipData = new byte[payloadLen - 1];
                                    Buffer.BlockCopy(raw, payloadOffset + 1, clipData, 0, clipData.Length);
                                    clipboard.ApplyFromRemote(clipKind, clipData);
                                }
                            }
                            else
                            {
                                if (pktType == MsgHello && payloadLen > 0)
                                {
                                    try
                                    {
                                        using var doc = JsonDocument.Parse(raw.AsMemory(payloadOffset, payloadLen));
                                        remoteSupportsClipboard = doc.RootElement.TryGetProperty("clipboard", out var cEl) && cEl.ValueKind == JsonValueKind.True;
                                        clipboard.SetEnabled(clipboardAllowed && remoteSupportsClipboard, pushNow: clipboardAllowed && remoteSupportsClipboard);
                                    }
                                    catch { }
                                }
                                var outPkt = new byte[pktLen];
                                Buffer.BlockCopy(raw, offset + 4, outPkt, 0, pktLen);
                                await SendBrowserBinaryAsync(outPkt);
                            }

                            offset += 4 + pktLen;
                        }

                        if (offset > 0)
                        {
                            rxBuf.RemoveRange(0, offset);
                        }
                        break;
                    }

                    case RelayFrame.TypeStreamError when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == StreamId:
                    {
                        var reason = Encoding.UTF8.GetString(frame, 5, frame.Length - 5);
                        if (reason.Contains("unsupported tunnel target", StringComparison.OrdinalIgnoreCase))
                        {
                            reason = "远端 Mac 版本较旧，请升级至 v0.11.0+ 以支持硬件 H.264 远程桌面";
                        }
                        await SendBrowserErrorStatusAsync(reason);
                        cts.Cancel();
                        break;
                    }

                    case RelayFrame.TypeStreamClose when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == StreamId:
                    case RelayFrame.TypeStreamHalfClose when frame.Length >= 5 && RelayFrame.ReadUInt32BigEndian(frame, 1) == StreamId:
                    {
                        await SendBrowserErrorStatusAsync("远端关闭了桌面会话");
                        cts.Cancel();
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // Normal close
        }
        catch (Exception ex)
        {
            await SendBrowserErrorStatusAsync($"桌面流断开：{ex.Message}");
        }
        finally
        {
            cts.Cancel();
            try { await relay.SendBinaryAsync(RelayFrame.EncodeStreamClose(StreamId)); } catch { }
            try { await browserToRelay; } catch { }
            browserSendLock.Dispose();
        }
    }
}
