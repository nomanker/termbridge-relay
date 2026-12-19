using System.Buffers.Binary;
using System.Text;

namespace Tether.Core;

/// <summary>
/// Minimal zero-dependency MessagePack encoder/decoder compatible with Termbridge Relay
/// control frames (maps, arrays, strings, ints, bools, nulls, binary).
/// </summary>
public static class MsgPackCodec
{
    public static byte[] Encode(object? value)
    {
        using var ms = new MemoryStream(128);
        WriteValue(ms, value);
        return ms.ToArray();
    }

    private static void WriteValue(Stream s, object? value)
    {
        switch (value)
        {
            case null:
                s.WriteByte(0xC0);
                return;
            case bool b:
                s.WriteByte(b ? (byte)0xC3 : (byte)0xC2);
                return;
            case int i:
                WriteInt64(s, i);
                return;
            case long l:
                WriteInt64(s, l);
                return;
            case string str:
                WriteString(s, str);
                return;
            case byte[] bytes:
                WriteBin(s, bytes);
                return;
            case IDictionary<string, object?> dict:
                WriteMap(s, dict);
                return;
            case IReadOnlyDictionary<string, object?> roDict:
                WriteMap(s, roDict);
                return;
            case IEnumerable<object?> seq:
                var list = seq as IList<object?> ?? seq.ToList();
                WriteArray(s, list);
                return;
            default:
                WriteString(s, value.ToString() ?? string.Empty);
                return;
        }
    }

    private static void WriteInt64(Stream s, long n)
    {
        if (n >= 0 && n <= 127)
        {
            s.WriteByte((byte)n);
        }
        else if (n >= -32 && n < 0)
        {
            s.WriteByte(unchecked((byte)(sbyte)n));
        }
        else
        {
            s.WriteByte(0xD3);
            Span<byte> buf = stackalloc byte[8];
            BinaryPrimitives.WriteInt64BigEndian(buf, n);
            s.Write(buf);
        }
    }

    private static void WriteString(Stream s, string str)
    {
        var utf8 = Encoding.UTF8.GetBytes(str);
        int len = utf8.Length;
        if (len <= 31)
        {
            s.WriteByte((byte)(0xA0 | len));
        }
        else if (len <= 0xFF)
        {
            s.WriteByte(0xD9);
            s.WriteByte((byte)len);
        }
        else if (len <= 0xFFFF)
        {
            s.WriteByte(0xDA);
            Span<byte> buf = stackalloc byte[2];
            BinaryPrimitives.WriteUInt16BigEndian(buf, (ushort)len);
            s.Write(buf);
        }
        else
        {
            s.WriteByte(0xDB);
            Span<byte> buf = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)len);
            s.Write(buf);
        }
        s.Write(utf8, 0, len);
    }

    private static void WriteBin(Stream s, byte[] bytes)
    {
        int len = bytes.Length;
        if (len <= 0xFF)
        {
            s.WriteByte(0xC4);
            s.WriteByte((byte)len);
        }
        else if (len <= 0xFFFF)
        {
            s.WriteByte(0xC5);
            Span<byte> buf = stackalloc byte[2];
            BinaryPrimitives.WriteUInt16BigEndian(buf, (ushort)len);
            s.Write(buf);
        }
        else
        {
            s.WriteByte(0xC6);
            Span<byte> buf = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)len);
            s.Write(buf);
        }
        s.Write(bytes, 0, len);
    }

    private static void WriteArray(Stream s, IList<object?> list)
    {
        int count = list.Count;
        if (count <= 15)
        {
            s.WriteByte((byte)(0x90 | count));
        }
        else if (count <= 0xFFFF)
        {
            s.WriteByte(0xDC);
            Span<byte> buf = stackalloc byte[2];
            BinaryPrimitives.WriteUInt16BigEndian(buf, (ushort)count);
            s.Write(buf);
        }
        else
        {
            s.WriteByte(0xDD);
            Span<byte> buf = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)count);
            s.Write(buf);
        }
        foreach (var item in list)
        {
            WriteValue(s, item);
        }
    }

    private static void WriteMap(Stream s, IEnumerable<KeyValuePair<string, object?>> entries)
    {
        var pairs = entries as ICollection<KeyValuePair<string, object?>> ?? entries.ToList();
        int count = pairs.Count;
        if (count <= 15)
        {
            s.WriteByte((byte)(0x80 | count));
        }
        else if (count <= 0xFFFF)
        {
            s.WriteByte(0xDE);
            Span<byte> buf = stackalloc byte[2];
            BinaryPrimitives.WriteUInt16BigEndian(buf, (ushort)count);
            s.Write(buf);
        }
        else
        {
            s.WriteByte(0xDF);
            Span<byte> buf = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)count);
            s.Write(buf);
        }
        foreach (var kv in pairs)
        {
            WriteString(s, kv.Key);
            WriteValue(s, kv.Value);
        }
    }

    public static object? Decode(ReadOnlySpan<byte> data)
    {
        int offset = 0;
        return ReadValue(data, ref offset);
    }

    private static object? ReadValue(ReadOnlySpan<byte> data, ref int idx)
    {
        if (idx >= data.Length) return null;
        byte b = data[idx++];

        if (b <= 0x7F) return (long)b;
        if (b >= 0xE0) return (long)(sbyte)b;
        if (b >= 0xA0 && b <= 0xBF) return ReadString(data, ref idx, b & 0x1F);
        if (b >= 0x90 && b <= 0x9F) return ReadArray(data, ref idx, b & 0x0F);
        if (b >= 0x80 && b <= 0x8F) return ReadMap(data, ref idx, b & 0x0F);

        switch (b)
        {
            case 0xC0: return null;
            case 0xC2: return false;
            case 0xC3: return true;
            case 0xC4: return ReadBytes(data, ref idx, ReadU8(data, ref idx));
            case 0xC5: return ReadBytes(data, ref idx, ReadU16(data, ref idx));
            case 0xC6: return ReadBytes(data, ref idx, checked((int)ReadU32(data, ref idx)));
            case 0xCA:
                if (idx + 4 > data.Length) return null;
                float f = BinaryPrimitives.ReadSingleBigEndian(data.Slice(idx, 4));
                idx += 4;
                return (double)f;
            case 0xCB:
                if (idx + 8 > data.Length) return null;
                double d = BinaryPrimitives.ReadDoubleBigEndian(data.Slice(idx, 8));
                idx += 8;
                return d;
            case 0xCC: return (long)ReadU8(data, ref idx);
            case 0xCD: return (long)ReadU16(data, ref idx);
            case 0xCE: return (long)ReadU32(data, ref idx);
            case 0xCF: return unchecked((long)ReadU64(data, ref idx));
            case 0xD0: return (long)(sbyte)ReadU8(data, ref idx);
            case 0xD1: return (long)(short)ReadU16(data, ref idx);
            case 0xD2: return (long)(int)ReadU32(data, ref idx);
            case 0xD3: return unchecked((long)ReadU64(data, ref idx));
            case 0xD9: return ReadString(data, ref idx, ReadU8(data, ref idx));
            case 0xDA: return ReadString(data, ref idx, ReadU16(data, ref idx));
            case 0xDB: return ReadString(data, ref idx, checked((int)ReadU32(data, ref idx)));
            case 0xDC: return ReadArray(data, ref idx, ReadU16(data, ref idx));
            case 0xDD: return ReadArray(data, ref idx, checked((int)ReadU32(data, ref idx)));
            case 0xDE: return ReadMap(data, ref idx, ReadU16(data, ref idx));
            case 0xDF: return ReadMap(data, ref idx, checked((int)ReadU32(data, ref idx)));
            default:
                return null;
        }
    }

    private static byte ReadU8(ReadOnlySpan<byte> data, ref int idx)
    {
        if (idx >= data.Length) return 0;
        return data[idx++];
    }

    private static ushort ReadU16(ReadOnlySpan<byte> data, ref int idx)
    {
        if (idx + 2 > data.Length) { idx = data.Length; return 0; }
        ushort v = BinaryPrimitives.ReadUInt16BigEndian(data.Slice(idx, 2));
        idx += 2;
        return v;
    }

    private static uint ReadU32(ReadOnlySpan<byte> data, ref int idx)
    {
        if (idx + 4 > data.Length) { idx = data.Length; return 0; }
        uint v = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(idx, 4));
        idx += 4;
        return v;
    }

    private static ulong ReadU64(ReadOnlySpan<byte> data, ref int idx)
    {
        if (idx + 8 > data.Length) { idx = data.Length; return 0; }
        ulong v = BinaryPrimitives.ReadUInt64BigEndian(data.Slice(idx, 8));
        idx += 8;
        return v;
    }

    private static string ReadString(ReadOnlySpan<byte> data, ref int idx, int len)
    {
        if (len <= 0 || idx + len > data.Length)
        {
            idx = Math.Min(data.Length, idx + Math.Max(0, len));
            return string.Empty;
        }
        string s = Encoding.UTF8.GetString(data.Slice(idx, len));
        idx += len;
        return s;
    }

    private static byte[] ReadBytes(ReadOnlySpan<byte> data, ref int idx, int len)
    {
        if (len <= 0 || idx + len > data.Length)
        {
            idx = Math.Min(data.Length, idx + Math.Max(0, len));
            return Array.Empty<byte>();
        }
        byte[] arr = data.Slice(idx, len).ToArray();
        idx += len;
        return arr;
    }

    private static List<object?> ReadArray(ReadOnlySpan<byte> data, ref int idx, int count)
    {
        var list = new List<object?>(Math.Min(count, 256));
        for (int i = 0; i < count && idx < data.Length; i++)
        {
            list.Add(ReadValue(data, ref idx));
        }
        return list;
    }

    private static Dictionary<string, object?> ReadMap(ReadOnlySpan<byte> data, ref int idx, int count)
    {
        var dict = new Dictionary<string, object?>(Math.Min(count, 128), StringComparer.Ordinal);
        for (int i = 0; i < count && idx < data.Length; i++)
        {
            var k = ReadValue(data, ref idx);
            var v = ReadValue(data, ref idx);
            if (k is string ks)
            {
                dict[ks] = v;
            }
        }
        return dict;
    }
}
