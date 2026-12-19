using System.Text;

namespace Tether.Core;

/// <summary>
/// Manages a delimited block inside `%USERPROFILE%\.ssh\config` so Windows OpenSSH
/// (`ssh tether-<alias>`) connects directly through `TetherSshProxy.exe` over Tether's
/// encrypted Relay with SSH compression (`Compression yes`) and zero secrets stored in
/// the SSH config file.
/// </summary>
public static class SshConfigManager
{
    private const string BeginMarker = "# >>> Tether Managed SSH Hosts (auto-updated by Tether) >>>";
    private const string EndMarker = "# <<< Tether Managed SSH Hosts <<<";

    public sealed record ManagedEntry(string Alias, string HostId, string ProfileId, string ProxyPath);

    public static string BuildAlias(OnlineHost host)
    {
        var sb = new StringBuilder();
        bool lastDash = false;
        foreach (char c in (host.Name ?? string.Empty).ToLowerInvariant())
        {
            if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))
            {
                sb.Append(c);
                lastDash = false;
            }
            else if (!lastDash && sb.Length > 0)
            {
                sb.Append('-');
                lastDash = true;
            }
        }
        var slug = sb.ToString().Trim('-');
        if (string.IsNullOrEmpty(slug))
        {
            var idClean = new string((host.HostId ?? string.Empty)
                .Replace("herdr-", "", StringComparison.OrdinalIgnoreCase)
                .ToLowerInvariant()
                .Where(char.IsLetterOrDigit)
                .Take(6)
                .ToArray());
            return $"tether-{(string.IsNullOrEmpty(idClean) ? "mac" : idClean)}";
        }
        if (slug.Length > 24) slug = slug[..24].Trim('-');
        return $"tether-{slug}";
    }

    public static string SyncHost(
        OnlineHost target,
        IEnumerable<OnlineHost> allHosts,
        string profileId,
        string proxyExePath,
        string? customConfigPath = null)
    {
        var configPath = customConfigPath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".ssh",
            "config");

        var sshDir = Path.GetDirectoryName(configPath);
        if (!string.IsNullOrEmpty(sshDir))
        {
            Directory.CreateDirectory(sshDir);
        }

        var existing = File.Exists(configPath) ? File.ReadAllText(configPath, Encoding.UTF8) : string.Empty;
        var entries = ParseExisting(existing, proxyExePath);

        var hosts = allHosts.Where(h => h.HostId.StartsWith("herdr-", StringComparison.Ordinal)).ToList();
        if (!hosts.Any(h => h.HostId == target.HostId))
        {
            hosts.Add(target);
        }

        var usedAliases = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var targetAlias = BuildAlias(target);
        foreach (var h in hosts)
        {
            var alias = BuildAlias(h);
            if (usedAliases.Contains(alias))
            {
                var tail = new string(h.HostId.TakeLast(4).Where(char.IsLetterOrDigit).ToArray()).ToLowerInvariant();
                alias = $"{alias}-{tail}";
            }
            usedAliases.Add(alias);
            entries.RemoveAll(e => e.HostId == h.HostId || e.Alias.Equals(alias, StringComparison.OrdinalIgnoreCase));
            entries.Add(new ManagedEntry(alias, h.HostId, profileId, proxyExePath));
            if (h.HostId == target.HostId)
            {
                targetAlias = alias;
            }
        }

        entries.Sort((a, b) => string.CompareOrdinal(a.Alias, b.Alias));
        var block = RenderBlock(entries);
        var updated = UpsertBlock(block, existing);
        File.WriteAllText(configPath, updated, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
        return targetAlias;
    }

    private static string RenderBlock(List<ManagedEntry> entries)
    {
        var sb = new StringBuilder();
        sb.AppendLine(BeginMarker);
        foreach (var e in entries)
        {
            var escapedProxy = e.ProxyPath.Replace("\"", "\\\"");
            var profileArg = string.IsNullOrWhiteSpace(e.ProfileId) ? string.Empty : $" --profile {e.ProfileId}";
            sb.AppendLine($"Host {e.Alias}");
            sb.AppendLine($"  HostName {e.HostId}.tether.local");
            sb.AppendLine($"  HostKeyAlias {e.HostId}.tether.local");
            sb.AppendLine("  Compression yes");
            sb.AppendLine("  ServerAliveInterval 15");
            sb.AppendLine("  ServerAliveCountMax 3");
            sb.AppendLine("  StrictHostKeyChecking accept-new");
            sb.AppendLine($"  ProxyCommand \"{escapedProxy}\" --host {e.HostId}{profileArg}");
            sb.AppendLine();
        }
        sb.Append(EndMarker);
        return sb.ToString();
    }

    private static List<ManagedEntry> ParseExisting(string content, string defaultProxy)
    {
        var list = new List<ManagedEntry>();
        int start = content.IndexOf(BeginMarker, StringComparison.Ordinal);
        if (start < 0) return list;
        int bodyStart = start + BeginMarker.Length;
        int end = content.IndexOf(EndMarker, bodyStart, StringComparison.Ordinal);
        if (end < 0) return list;

        var body = content[bodyStart..end];
        string? curAlias = null;
        string? curHostId = null;
        string curProfileId = string.Empty;
        string curProxy = defaultProxy;

        void Flush()
        {
            if (!string.IsNullOrEmpty(curAlias) && !string.IsNullOrEmpty(curHostId))
            {
                list.Add(new ManagedEntry(curAlias, curHostId, curProfileId, curProxy));
            }
            curAlias = null;
            curHostId = null;
            curProfileId = string.Empty;
            curProxy = defaultProxy;
        }

        foreach (var raw in body.Split(new[] { "\r\n", "\n" }, StringSplitOptions.None))
        {
            var line = raw.Trim();
            if (line.StartsWith("Host ", StringComparison.Ordinal))
            {
                Flush();
                curAlias = line[5..].Trim();
            }
            else if (line.StartsWith("ProxyCommand ", StringComparison.Ordinal))
            {
                int hostIdx = line.IndexOf("--host ", StringComparison.Ordinal);
                if (hostIdx >= 0)
                {
                    var rest = line[(hostIdx + 7)..].Trim();
                    curHostId = rest.Split(' ', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
                }
                int profIdx = line.IndexOf("--profile ", StringComparison.Ordinal);
                if (profIdx >= 0)
                {
                    var rest = line[(profIdx + 10)..].Trim();
                    curProfileId = rest.Split(' ', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? string.Empty;
                }
                int q1 = line.IndexOf('"');
                if (q1 >= 0)
                {
                    int q2 = line.IndexOf('"', q1 + 1);
                    if (q2 > q1) curProxy = line[(q1 + 1)..q2];
                }
            }
        }
        Flush();
        return list;
    }

    private static string UpsertBlock(string block, string existing)
    {
        int start = existing.IndexOf(BeginMarker, StringComparison.Ordinal);
        if (start >= 0)
        {
            int end = existing.IndexOf(EndMarker, start + BeginMarker.Length, StringComparison.Ordinal);
            if (end >= 0)
            {
                var updated = existing[..start] + block + existing[(end + EndMarker.Length)..];
                return updated.EndsWith('\n') ? updated : updated + "\n";
            }
        }
        if (string.IsNullOrWhiteSpace(existing))
        {
            return block + "\n";
        }
        return block + "\n\n" + existing + (existing.EndsWith('\n') ? string.Empty : "\n");
    }
}
