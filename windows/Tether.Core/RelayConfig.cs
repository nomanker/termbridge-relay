using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Web;

namespace Tether.Core;

public sealed class RelayProfile
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = Guid.NewGuid().ToString("D");

    [JsonPropertyName("profileName")]
    public string ProfileName { get; set; } = "默认";

    [JsonPropertyName("relayURL")]
    public string RelayUrl { get; set; } = string.Empty;

    [JsonPropertyName("discoveryURL")]
    public string DiscoveryUrl { get; set; } = string.Empty;

    [JsonPropertyName("discoveryToken")]
    public string DiscoveryToken { get; set; } = string.Empty;

    [JsonPropertyName("secret")]
    public string Secret { get; set; } = string.Empty;

    [JsonPropertyName("tlsPin")]
    public string TlsPin { get; set; } = string.Empty;

    [JsonIgnore]
    public string NormalizedPin
    {
        get
        {
            var s = (TlsPin ?? string.Empty).Trim().ToLowerInvariant();
            if (s.StartsWith("sha256:", StringComparison.Ordinal)) s = s[7..];
            else if (s.StartsWith("sha-256:", StringComparison.Ordinal)) s = s[8..];
            return s.Replace(":", string.Empty);
        }
    }

    [JsonIgnore]
    public string EffectiveRelayTemplate
    {
        get
        {
            var t = (RelayUrl ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(t)) return string.Empty;
            if (t.StartsWith("ws://", StringComparison.OrdinalIgnoreCase) ||
                t.StartsWith("wss://", StringComparison.OrdinalIgnoreCase))
            {
                return t;
            }
            if (t.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
            {
                return "wss://" + t[8..];
            }
            if (t.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
            {
                return "ws://" + t[7..];
            }
            return "wss://" + t;
        }
    }

    [JsonIgnore]
    public bool UsesDynamicDiscovery => !string.IsNullOrWhiteSpace(DiscoveryUrl);

    [JsonIgnore]
    public bool IsConfigured =>
        (!string.IsNullOrWhiteSpace(RelayUrl) || UsesDynamicDiscovery) &&
        !string.IsNullOrWhiteSpace(Secret);
}

public sealed class ProfileStoreData
{
    [JsonPropertyName("profiles")]
    public List<RelayProfile> Profiles { get; set; } = new();

    [JsonPropertyName("activeProfileID")]
    public string ActiveProfileId { get; set; } = string.Empty;

    public RelayProfile ActiveProfile
    {
        get
        {
            if (Profiles.Count == 0)
            {
                var def = new RelayProfile { ProfileName = "默认" };
                Profiles.Add(def);
                ActiveProfileId = def.Id;
                return def;
            }
            return Profiles.FirstOrDefault(p => p.Id == ActiveProfileId) ?? Profiles[0];
        }
    }
}

public sealed record ParsedPairingUri(
    string RelayUrl,
    string Secret,
    string TlsPin,
    string ProfileName,
    string DiscoveryUrl,
    string DiscoveryToken
);

public sealed record OnlineHost(
    [property: JsonPropertyName("hostId")] string HostId,
    [property: JsonPropertyName("name")] string Name
);

public static class ProfileStore
{
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    private static readonly Regex PlaceholderRegex = new(@"\{(ip|host)\}", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex PortPlaceholderRegex = new(@"\{port\}", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static string GetStoreFilePath()
    {
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (string.IsNullOrWhiteSpace(appData))
        {
            appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config");
        }
        return Path.Combine(appData, "Tether", "profiles.json");
    }

    public static ProfileStoreData Load(string? customPath = null)
    {
        var path = customPath ?? GetStoreFilePath();
        if (File.Exists(path))
        {
            try
            {
                var json = File.ReadAllText(path);
                var data = JsonSerializer.Deserialize<ProfileStoreData>(json, JsonOpts);
                if (data != null && data.Profiles.Count > 0)
                {
                    if (!data.Profiles.Any(p => p.Id == data.ActiveProfileId))
                    {
                        data.ActiveProfileId = data.Profiles[0].Id;
                    }
                    return data;
                }
            }
            catch
            {
                // Fall back to fresh store if corrupted
            }
        }
        var fresh = new ProfileStoreData();
        _ = fresh.ActiveProfile;
        return fresh;
    }

    public static void Save(ProfileStoreData store, string? customPath = null)
    {
        var path = customPath ?? GetStoreFilePath();
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }
        var tmp = path + ".tmp";
        File.WriteAllText(tmp, JsonSerializer.Serialize(store, JsonOpts));
        File.Move(tmp, path, overwrite: true);
    }

    public static ParsedPairingUri? ParsePairingUri(string raw)
    {
        var trimmed = (raw ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed)) return null;

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)) return null;
        if (!string.Equals(uri.Scheme, "termbridge", StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(uri.Host, "pair", StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        var query = HttpUtility.ParseQueryString(uri.Query);
        var relay = (query["relay"] ?? string.Empty).Trim();
        var secret = (query["secret"] ?? string.Empty).Trim();
        var pin = (query["pin"] ?? string.Empty).Trim();
        var profile = (query["profile"] ?? string.Empty).Trim();
        var discover = (query["discover"] ?? string.Empty).Trim();
        var dtoken = (query["dtoken"] ?? string.Empty).Trim();

        if (string.IsNullOrEmpty(secret) || (string.IsNullOrEmpty(relay) && string.IsNullOrEmpty(discover)))
        {
            return null;
        }
        return new ParsedPairingUri(relay, secret, pin, profile, discover, dtoken);
    }

    public static string ResolveDiscoveryBody(string body, string template)
    {
        var trimmed = (body ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            throw new InvalidOperationException("查询接口返回内容为空");
        }

        string? extracted = null;
        int? portHint = null;

        try
        {
            using var doc = JsonDocument.Parse(trimmed);
            var root = doc.RootElement;
            if (root.ValueKind == JsonValueKind.String)
            {
                extracted = root.GetString()?.Trim();
            }
            else if (root.ValueKind == JsonValueKind.Object)
            {
                var objs = new List<JsonElement> { root };
                foreach (var nested in new[] { "data", "result", "device" })
                {
                    if (root.TryGetProperty(nested, out var sub) && sub.ValueKind == JsonValueKind.Object)
                    {
                        objs.Add(sub);
                    }
                }

                foreach (var o in objs)
                {
                    if (portHint == null && o.TryGetProperty("port", out var pEl))
                    {
                        if (pEl.ValueKind == JsonValueKind.Number && pEl.TryGetInt32(out var pn) && pn is >= 1 and <= 65535)
                        {
                            portHint = pn;
                        }
                        else if (pEl.ValueKind == JsonValueKind.String && int.TryParse(pEl.GetString()?.Trim(), out var ps) && ps is >= 1 and <= 65535)
                        {
                            portHint = ps;
                        }
                    }
                }

                foreach (var o in objs)
                {
                    if (extracted != null) break;
                    foreach (var k in new[] { "relay_url", "relayUrl", "relay", "ws_url", "wsUrl", "url" })
                    {
                        if (o.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String)
                        {
                            var val = el.GetString()?.Trim() ?? string.Empty;
                            if (val.StartsWith("ws://", StringComparison.OrdinalIgnoreCase) ||
                                val.StartsWith("wss://", StringComparison.OrdinalIgnoreCase))
                            {
                                extracted = val;
                                break;
                            }
                        }
                    }
                }

                foreach (var o in objs)
                {
                    if (extracted != null) break;
                    foreach (var k in new[] { "ip", "host", "address", "ipv4", "public_ip", "private_ip", "lan_ip", "endpoint", "value" })
                    {
                        if (o.TryGetProperty(k, out var el) && el.ValueKind == JsonValueKind.String)
                        {
                            var val = el.GetString()?.Trim() ?? string.Empty;
                            if (!string.IsNullOrEmpty(val))
                            {
                                extracted = val;
                                break;
                            }
                        }
                    }
                }
            }
        }
        catch (JsonException)
        {
            var token = trimmed.Split(new[] { ' ', '\t', '\r', '\n', ',', ';' }, StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
            extracted = token?.Trim();
        }

        if (string.IsNullOrWhiteSpace(extracted))
        {
            throw new InvalidOperationException("响应中未找到 IP 或 Relay 地址");
        }

        if (extracted.StartsWith("ws://", StringComparison.OrdinalIgnoreCase) ||
            extracted.StartsWith("wss://", StringComparison.OrdinalIgnoreCase))
        {
            return extracted;
        }

        var formattedHost = extracted.Contains(':') && !extracted.StartsWith('[') ? $"[{extracted}]" : extracted;
        var cleanTemplate = (template ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(cleanTemplate))
        {
            return $"wss://{formattedHost}:{portHint ?? 8001}";
        }

        var normTemplate = new RelayProfile { RelayUrl = cleanTemplate }.EffectiveRelayTemplate;
        if (PlaceholderRegex.IsMatch(normTemplate))
        {
            var res = PlaceholderRegex.Replace(normTemplate, formattedHost);
            if (portHint.HasValue)
            {
                res = PortPlaceholderRegex.Replace(res, portHint.Value.ToString());
            }
            return res;
        }

        if (Uri.TryCreate(normTemplate, UriKind.Absolute, out var baseUri))
        {
            var ub = new UriBuilder(baseUri)
            {
                Host = extracted.Trim('[', ']'),
            };
            if (baseUri.IsDefaultPort && portHint.HasValue)
            {
                ub.Port = portHint.Value;
            }
            return ub.Uri.ToString().TrimEnd('/');
        }

        return $"wss://{formattedHost}:{portHint ?? 8001}";
    }

    public static async Task<string> ResolveRelayUrlAsync(RelayProfile profile, CancellationToken ct = default)
    {
        if (!profile.UsesDynamicDiscovery)
        {
            return profile.EffectiveRelayTemplate;
        }

        var disc = profile.DiscoveryUrl.Trim();
        if (!Uri.TryCreate(disc, UriKind.Absolute, out var uri) ||
            (uri.Scheme != "http" && uri.Scheme != "https"))
        {
            throw new InvalidOperationException("查询接口必须是 http:// 或 https:// 地址");
        }

        using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(8) };
        using var req = new HttpRequestMessage(HttpMethod.Get, uri);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/plain"));
        var tok = (profile.DiscoveryToken ?? string.Empty).Trim();
        if (!string.IsNullOrEmpty(tok))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", tok);
        }

        using var resp = await http.SendAsync(req, ct);
        if (!resp.IsSuccessStatusCode)
        {
            throw new InvalidOperationException($"查询接口返回 HTTP {(int)resp.StatusCode}");
        }
        var body = await resp.Content.ReadAsStringAsync(ct);
        return ResolveDiscoveryBody(body, profile.EffectiveRelayTemplate);
    }
}
