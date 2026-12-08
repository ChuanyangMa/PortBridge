using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;

namespace PortBridge;

// Windows OpenSSH cannot add a forward to a control master. Only configurations that
// inherit extra forwards need a scoped copy. Keep the original options and quoting intact.
internal sealed class SshForwardConfig : IDisposable
{
    private readonly string directory;
    internal string FileName => Path.Combine(directory, "config");
    private static readonly Regex Directive = new(@"^\s*([^\s=#]+)(?:\s*=\s*|\s+)(.*)$",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Encoding Utf8 = new UTF8Encoding(false, true);

    private SshForwardConfig(string directory) { this.directory = directory; }

    private static bool IsMapping(string key) =>
        key.Equals("LocalForward", StringComparison.OrdinalIgnoreCase) ||
        key.Equals("RemoteForward", StringComparison.OrdinalIgnoreCase) ||
        key.Equals("DynamicForward", StringComparison.OrdinalIgnoreCase);

    private static IEnumerable<string> Lines(string text) =>
        text.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);

    private static bool IsMappingLine(string line) => IsMapping(line.Split(new[] { ' ', '\t' }, 2)[0]);

    internal static bool HasMappings(string effective) => Lines(effective).Any(IsMappingLine);

    internal static bool EquivalentWithoutMappings(string original, string projected) =>
        !HasMappings(projected) && Lines(original).Where(l => !IsMappingLine(l)).SequenceEqual(Lines(projected));

    internal static SshForwardConfig Create()
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string user = Path.Combine(home, ".ssh");
        string system = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "ssh");
        string directory = Path.Combine(Path.GetTempPath(), "PortBridge-" + Guid.NewGuid().ToString("N"));
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(true, false);
        using (var identity = WindowsIdentity.GetCurrent())
        {
            security.AddAccessRule(new FileSystemAccessRule(identity.User, FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        }
        Directory.CreateDirectory(directory, security);
        var result = new SshForwardConfig(directory);
        try { result.WriteConfig(home, user, system); return result; }
        catch { result.Dispose(); throw; }
    }

    private void WriteConfig(string home, string user, string system)
    {
        var copies = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var active = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        string Copy(string path, string root, int depth)
        {
            string canonical = Path.GetFullPath(path);
            string key = root + "|" + canonical;
            if (depth > 16 || active.Contains(key)) throw new IOException("SSH 配置的 Include 存在循环或层级过多。");
            if (copies.TryGetValue(key, out string existing)) return existing;
            if (copies.Count >= 512 || new FileInfo(canonical).Length > 1024 * 1024)
                throw new IOException("SSH 配置过大，无法隔离已有转发。");
            string target = Path.Combine(directory, "part-" + copies.Count);
            copies.Add(key, target);
            active.Add(key);
            using (var reader = new StreamReader(canonical, Utf8, true))
            using (var writer = new StreamWriter(target, false, Utf8))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    if (line.StartsWith("-----BEGIN", StringComparison.Ordinal) || line.StartsWith("PuTTY-User-Key-", StringComparison.Ordinal))
                        throw new IOException("SSH 的 Include 匹配到密钥文件。请检查配置。");
                    var directive = Directive.Match(line);
                    if (!directive.Success) { writer.WriteLine(line); continue; }
                    string name = directive.Groups[1].Value;
                    if (IsMapping(name)) continue;
                    if (!name.Equals("Include", StringComparison.OrdinalIgnoreCase))
                    {
                        writer.WriteLine(line);
                        continue;
                    }
                    foreach (string pattern in SshHosts.Words(directive.Groups[2].Value))
                    {
                        if (pattern.IndexOfAny(new[] { '%', '$' }) >= 0 || pattern.StartsWith("__PROGRAMDATA__", StringComparison.OrdinalIgnoreCase))
                            throw new IOException("此 SSH Include 使用动态路径，无法隔离已有转发。请使用独立的主机别名。");
                        foreach (string child in SshHosts.IncludeFiles(pattern, root, home).Where(File.Exists))
                            writer.WriteLine(Include(Copy(child, root, depth + 1)));
                    }
                }
            }
            active.Remove(key);
            return target;
        }

        var top = new List<string>();
        foreach (var pair in new[] { (user, "config"), (system, "ssh_config") })
        {
            string path = Path.Combine(pair.Item1, pair.Item2);
            if (File.Exists(path)) top.Add(Include(Copy(path, pair.Item1, 0)));
        }
        File.WriteAllLines(FileName, top, Utf8);
    }

    private static string Include(string path) => "Include \"" + path.Replace('\\', '/') + "\"";

    public void Dispose()
    {
        try { Directory.Delete(directory, true); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}
