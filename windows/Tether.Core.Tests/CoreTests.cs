using Tether.Core;
using Xunit;

namespace Tether.Core.Tests;

public class CoreTests
{
    [Fact]
    public void MsgPackRoundTripControlMap()
    {
        var input = new Dictionary<string, object?>
        {
            ["t"] = "hello",
            ["role"] = "client",
            ["hostId"] = "herdr-mac-mini",
            ["wantsHosts"] = true,
            ["wantsTopology"] = false,
            ["count"] = 42L,
            ["neg"] = -7L,
            ["items"] = new List<object?> { "a", "中文", 123L },
        };

        var encoded = MsgPackCodec.Encode(input);
        var decoded = Assert.IsType<Dictionary<string, object?>>(MsgPackCodec.Decode(encoded));

        Assert.Equal("hello", decoded["t"]);
        Assert.Equal("client", decoded["role"]);
        Assert.Equal("herdr-mac-mini", decoded["hostId"]);
        Assert.Equal(true, decoded["wantsHosts"]);
        Assert.Equal(false, decoded["wantsTopology"]);
        Assert.Equal(42L, decoded["count"]);
        Assert.Equal(-7L, decoded["neg"]);
        var items = Assert.IsType<List<object?>>(decoded["items"]);
        Assert.Equal("中文", items[1]);
        Assert.Equal(123L, items[2]);
    }

    [Fact]
    public void RelayFrameEncodesStreamOpenAndData()
    {
        var open = RelayFrame.EncodeStreamOpen(7, "desktop");
        Assert.Equal(RelayFrame.TypeStreamOpen, open[0]);
        Assert.Equal(7u, RelayFrame.ReadUInt32BigEndian(open, 1));
        Assert.Equal("desktop", System.Text.Encoding.UTF8.GetString(open, 5, open.Length - 5));

        var mac = RelayFrame.ComputeAuthHmacHex("secret123", "nonce456");
        Assert.Equal(64, mac.Length);
    }

    [Fact]
    public void PairingUriParsesAllFields()
    {
        var uri = "termbridge://pair?v=1&relay=wss%3A%2F%2Fexample.com%3A8001%2Fr%2Fabc&secret=mySecret&pin=SHA256:AA:BB:CC&profile=Office&discover=https%3A%2F%2Fapi.example.com%2Fip&dtoken=tok1";
        var parsed = ProfileStore.ParsePairingUri(uri);
        Assert.NotNull(parsed);
        Assert.Equal("wss://example.com:8001/r/abc", parsed!.RelayUrl);
        Assert.Equal("mySecret", parsed.Secret);
        Assert.Equal("SHA256:AA:BB:CC", parsed.TlsPin);
        Assert.Equal("Office", parsed.ProfileName);
        Assert.Equal("https://api.example.com/ip", parsed.DiscoveryUrl);
        Assert.Equal("tok1", parsed.DiscoveryToken);

        var prof = new RelayProfile { TlsPin = parsed.TlsPin };
        Assert.Equal("aabbcc", prof.NormalizedPin);
    }

    [Fact]
    public void DiscoveryBodyResolvesTemplate()
    {
        var resolved = ProfileStore.ResolveDiscoveryBody("""{"data":{"ip":"198.51.100.25","port":9443}}""", "wss://{ip}:{port}/r/room1");
        Assert.Equal("wss://198.51.100.25:9443/r/room1", resolved);
    }

    [Fact]
    public void SshConfigManagerPreservesUserEntriesAndUpsertsBlock()
    {
        var tmp = Path.Combine(Path.GetTempPath(), $"tether-ssh-test-{Guid.NewGuid():N}");
        try
        {
            File.WriteAllText(tmp, "Host my-vps\n  HostName 203.0.113.10\n  User root\n");
            var host = new OnlineHost("herdr-macbook-pro", "MacBook Pro");
            var alias = SshConfigManager.SyncHost(host, new[] { host }, "prof-1", @"C:\Tether\TetherSshProxy.exe", tmp);

            Assert.Equal("tether-macbook-pro", alias);
            var content = File.ReadAllText(tmp);
            Assert.Contains("Host my-vps", content);
            Assert.Contains("Host tether-macbook-pro", content);
            Assert.Contains("Compression yes", content);
            Assert.Contains("--host herdr-macbook-pro --profile prof-1", content);
        }
        finally
        {
            if (File.Exists(tmp)) File.Delete(tmp);
        }
    }
}
