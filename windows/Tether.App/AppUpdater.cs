using System.Net.Http;
using System.Reflection;
using System.Text.Json;

namespace Tether.App;

internal sealed record WindowsReleaseInfo(
    string Version,
    string TagName,
    string ReleaseUrl,
    string DownloadUrl,
    string AssetName,
    long SizeBytes
);

internal static class AppUpdater
{
    private const string LatestApiUrl = "https://api.github.com/repos/nomanker/termbridge-relay/releases/latest";
    private const string WindowsAssetName = "Tether-windows-x64.zip";

    public static string CurrentVersion
    {
        get
        {
            var v = Assembly.GetExecutingAssembly().GetName().Version;
            return v == null ? "0.13.0" : $"{v.Major}.{v.Minor}.{Math.Max(0, v.Build)}";
        }
    }

    public static async Task<WindowsReleaseInfo?> CheckLatestAsync(CancellationToken ct = default)
    {
        using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(12) };
        http.DefaultRequestHeaders.UserAgent.ParseAdd($"Tether-Windows/{CurrentVersion}");
        http.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");

        using var resp = await http.GetAsync(LatestApiUrl, ct);
        if ((int)resp.StatusCode == 403)
        {
            throw new InvalidOperationException("GitHub API 限流，请稍后再试");
        }
        resp.EnsureSuccessStatusCode();

        var json = await resp.Content.ReadAsStringAsync(ct);
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        var tag = root.GetProperty("tag_name").GetString()?.Trim() ?? string.Empty;
        var remoteVer = tag.TrimStart('v', 'V');
        if (!IsNewer(remoteVer, CurrentVersion))
        {
            return null;
        }

        var htmlUrl = root.TryGetProperty("html_url", out var hEl) ? hEl.GetString() ?? string.Empty : string.Empty;
        string downloadUrl = htmlUrl;
        string assetName = WindowsAssetName;
        long size = -1;

        if (root.TryGetProperty("assets", out var assets) && assets.ValueKind == JsonValueKind.Array)
        {
            foreach (var a in assets.EnumerateArray())
            {
                var name = a.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? string.Empty : string.Empty;
                if (name.Equals(WindowsAssetName, StringComparison.OrdinalIgnoreCase) ||
                    (name.Contains("windows", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)))
                {
                    assetName = name;
                    downloadUrl = a.TryGetProperty("browser_download_url", out var dEl) ? dEl.GetString() ?? htmlUrl : htmlUrl;
                    size = a.TryGetProperty("size", out var sEl) ? sEl.GetInt64() : -1;
                    break;
                }
            }
        }

        return new WindowsReleaseInfo(remoteVer, tag, htmlUrl, downloadUrl, assetName, size);
    }

    private static bool IsNewer(string remote, string current)
    {
        var r = remote.Split('.').Select(s => int.TryParse(s, out var n) ? n : 0).ToArray();
        var c = current.Split('.').Select(s => int.TryParse(s, out var n) ? n : 0).ToArray();
        int len = Math.Max(r.Length, c.Length);
        for (int i = 0; i < len; i++)
        {
            int rv = i < r.Length ? r[i] : 0;
            int cv = i < c.Length ? c[i] : 0;
            if (rv != cv) return rv > cv;
        }
        return false;
    }
}
