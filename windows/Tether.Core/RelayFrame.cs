using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Tether.Core;

public static class RelayFrame
{
    public const byte TypeControl = 0x00;
    public const byte TypeStreamOpen = 0x10;
    public const byte TypeStreamData = 0x11;
    public const byte TypeStreamClose = 0x12;
    public const byte TypeStreamError = 0x13;
    public const byte TypeStreamHalfClose = 0x14;
    public const byte TypeStreamOpenOk = 0x15;

    public static byte[] EncodeControl(IDictionary<string, object?> msg)
    {
        var payload = MsgPackCodec.Encode(msg);
        var outBuf = new byte[1 + payload.Length];
        outBuf[0] = TypeControl;
        Buffer.BlockCopy(payload, 0, outBuf, 1, payload.Length);
        return outBuf;
    }

    public static byte[] EncodeStreamOpen(uint streamId, string target)
    {
        var targetBytes = Encoding.UTF8.GetBytes(target);
        var outBuf = new byte[5 + targetBytes.Length];
        outBuf[0] = TypeStreamOpen;
        BinaryPrimitives.WriteUInt32BigEndian(outBuf.AsSpan(1, 4), streamId);
        Buffer.BlockCopy(targetBytes, 0, outBuf, 5, targetBytes.Length);
        return outBuf;
    }

    public static byte[] EncodeStreamData(uint streamId, ReadOnlySpan<byte> payload)
    {
        var outBuf = new byte[5 + payload.Length];
        outBuf[0] = TypeStreamData;
        BinaryPrimitives.WriteUInt32BigEndian(outBuf.AsSpan(1, 4), streamId);
        payload.CopyTo(outBuf.AsSpan(5));
        return outBuf;
    }

    public static byte[] EncodeStreamHalfClose(uint streamId)
    {
        var outBuf = new byte[5];
        outBuf[0] = TypeStreamHalfClose;
        BinaryPrimitives.WriteUInt32BigEndian(outBuf.AsSpan(1, 4), streamId);
        return outBuf;
    }

    public static byte[] EncodeStreamClose(uint streamId)
    {
        var outBuf = new byte[5];
        outBuf[0] = TypeStreamClose;
        BinaryPrimitives.WriteUInt32BigEndian(outBuf.AsSpan(1, 4), streamId);
        return outBuf;
    }

    public static uint ReadUInt32BigEndian(ReadOnlySpan<byte> data, int offset) =>
        BinaryPrimitives.ReadUInt32BigEndian(data.Slice(offset, 4));

    public static string ComputeAuthHmacHex(string secret, string nonce)
    {
        var key = Encoding.UTF8.GetBytes(secret.Trim());
        var msg = Encoding.UTF8.GetBytes(nonce);
        using var hmac = new HMACSHA256(key);
        return Convert.ToHexString(hmac.ComputeHash(msg)).ToLowerInvariant();
    }
}
