using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security;
using System.Text;
using System.Text.RegularExpressions;

namespace PortBridge;

internal static class SshHosts
{
    private static readonly Regex Directive = new Regex(@"^\s*(Host|Include)(?:\s*=\s*|\s+)(.*)$",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex Name = new Regex(@"\A[\p{L}\p{N}_.+\-]+\z", RegexOptions.CultureInvariant);
    private static readonly char[] Wildcards = { '*', '?', '[' };
    private static readonly HashSet<string> ExcludedNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        { "authorized_keys", "known_hosts", "known_hosts.old" };
    private static readonly HashSet<string> KeyExtensions = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        { ".pem", ".key", ".pub", ".p12", ".pfx" };

    internal static bool IsTarget(string value)
    {
        if (string.IsNullOrEmpty(value) || value.StartsWith("-", StringComparison.Ordinal)) return false;
        string host = value;
        int at = value.IndexOf('@');
        if (at >= 0)
        {
            if (!Name.IsMatch(value.Substring(0, at))) return false;
            host = value.Substring(at + 1);
        }
        if (host.Length == 0 || host.StartsWith("-", StringComparison.Ordinal)) return false;
        if (!host.Contains(":")) return Name.IsMatch(host);
        if (host.StartsWith("[") && host.EndsWith("]"))
            host = host.Substring(1, host.Length - 2);
        if (host.Contains("[") || host.Contains("]") || host.Contains("@")) return false;
        int zone = host.IndexOf('%');
        if (zone >= 0)
        {
            if (!Name.IsMatch(host.Substring(zone + 1))) return false;
            host = host.Substring(0, zone);
        }
        return IPAddress.TryParse(host, out var ip) && ip.AddressFamily == AddressFamily.InterNetworkV6;
    }

    internal static string[] Discover() => Discover(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "ssh"));

    internal static string[] Discover(string home, string systemDirectory)
    {
        var aliases = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var visited = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void Read(string path, string root, int depth)
        {
            if (depth > 16) return;
            try
            {
                string fullPath = Path.GetFullPath(path);
                string fileName = Path.GetFileName(fullPath);
                string extension = Path.GetExtension(fullPath);
                if (!visited.Add(root + "|" + fullPath) || ExcludedNames.Contains(fileName) ||
                    KeyExtensions.Contains(extension) ||
                    (fileName.StartsWith("id_", StringComparison.OrdinalIgnoreCase) && extension.Length == 0))
                    return;

                using (var file = new FileStream(fullPath, FileMode.Open, FileAccess.Read,
                                                  FileShare.ReadWrite | FileShare.Delete))
                {
                    // A broad Include can also match a private key with a custom name.
                    var prefix = new byte[10];
                    string header = Encoding.ASCII.GetString(prefix, 0, file.Read(prefix, 0, prefix.Length));
                    if (header.StartsWith("-----BEGIN", StringComparison.Ordinal) ||
                        header.StartsWith("PuTTY-User", StringComparison.Ordinal)) return;
                    file.Position = 0;
                    using (var reader = new StreamReader(file, Encoding.UTF8, true))
                    {
                        string line;
                        while ((line = reader.ReadLine()) != null)
                        {
                            var directive = Directive.Match(line);
                            if (!directive.Success) continue;
                            bool hosts = directive.Groups[1].Value.Equals("Host", StringComparison.OrdinalIgnoreCase);
                            foreach (string word in Words(directive.Groups[2].Value))
                            {
                                if (hosts)
                                {
                                    if (!word.Contains("[") && IsTarget(word) && seen.Add(word)) aliases.Add(word);
                                }
                                else
                                {
                                    foreach (string match in IncludeFiles(word, root, home))
                                        Read(match, root, depth + 1);
                                }
                            }
                        }
                    }
                }
            }
            catch (Exception error) when (IsInvalidConfigPath(error)) { }
        }

        string userRoot = Path.Combine(home, ".ssh");
        Read(Path.Combine(userRoot, "config"), userRoot, 0);
        Read(Path.Combine(systemDirectory, "ssh_config"), systemDirectory, 0);
        return aliases.ToArray();
    }

    private static bool IsInvalidConfigPath(Exception error) =>
        error is IOException || error is UnauthorizedAccessException || error is SecurityException ||
        error is ArgumentException || error is NotSupportedException || error is RegexMatchTimeoutException;

    internal static IEnumerable<string> Words(string line)
    {
        var result = new List<string>();
        var word = new StringBuilder();
        char quote = '\0';
        for (int index = 0; index < line.Length; index++)
        {
            char c = line[index];
            if (c == '\\' && index + 1 < line.Length &&
                (char.IsWhiteSpace(line[index + 1]) || "\"'#".IndexOf(line[index + 1]) >= 0))
                word.Append(line[++index]);
            else if (quote != '\0')
            {
                if (c == quote) quote = '\0'; else word.Append(c);
            }
            else if (c == '"' || c == '\'') quote = c;
            else if (c == '#' && word.Length == 0) break;
            else if (char.IsWhiteSpace(c))
            {
                if (word.Length == 0) continue;
                result.Add(word.ToString());
                word.Clear();
            }
            else word.Append(c);
        }
        if (quote != '\0') return Array.Empty<string>();
        if (word.Length > 0) result.Add(word.ToString());
        return result;
    }

    internal static string[] IncludeFiles(string word, string root, string home)
    {
        try
        {
            string path = word.StartsWith("~/", StringComparison.Ordinal) || word.StartsWith("~\\", StringComparison.Ordinal)
                ? Path.Combine(home, word.Substring(2)) : Path.Combine(root, word);
            path = path.Replace('/', Path.DirectorySeparatorChar);
            int wildcard = path.IndexOfAny(Wildcards);
            if (wildcard < 0) return new[] { path };
            int separator = path.LastIndexOf(Path.DirectorySeparatorChar, wildcard);
            if (separator < 0) return Array.Empty<string>();
            IEnumerable<string> dirs = new[] { Path.GetFullPath(path.Substring(0, separator + 1)) };
            foreach (string part in path.Substring(separator + 1).Split(Path.DirectorySeparatorChar))
            {
                if (part.Length == 0) continue;
                if (part.IndexOfAny(Wildcards) < 0)
                    dirs = dirs.Select(parent => Path.Combine(parent, part)).ToArray();
                else
                {
                    Regex mask = Glob(part);
                    dirs = dirs.Where(Directory.Exists).SelectMany(Directory.EnumerateFileSystemEntries)
                        .Where(entry => mask.IsMatch(Path.GetFileName(entry))).ToArray();
                }
            }
            return dirs.OrderBy(pathName => pathName, StringComparer.Ordinal).ToArray();
        }
        catch (Exception error) when (IsInvalidConfigPath(error)) { return Array.Empty<string>(); }
    }

    private static Regex Glob(string pattern)
    {
        var regex = new StringBuilder(@"\A");
        for (int i = 0; i < pattern.Length; i++)
        {
            char c = pattern[i];
            if (c == '*') regex.Append(".*");
            else if (c == '?') regex.Append('.');
            else if (c == '[' && pattern.IndexOf(']', i + 1) > i + 1)
            {
                int end = pattern.IndexOf(']', i + 1);
                string members = pattern.Substring(i + 1, end - i - 1);
                bool negate = members[0] == '!' || members[0] == '^';
                regex.Append(negate ? "[^" : "[").Append(Regex.Escape(negate ? members.Substring(1) : members))
                     .Append(']');
                i = end;
            }
            else regex.Append(Regex.Escape(c.ToString()));
        }
        return new Regex(regex.Append(@"\z").ToString(),
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, TimeSpan.FromMilliseconds(100));
    }
}
