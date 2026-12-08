using System;
using System.Globalization;
using System.IO;
using System.Security;
using System.Text;
using System.Text.RegularExpressions;

namespace PortBridge;

internal sealed class Profile
{
    internal string Host { get; private set; } = string.Empty;
    internal string PagePath { get; private set; } = "/";

    internal static Profile Load()
    {
        string directory = Path.GetDirectoryName(typeof(Profile).Assembly.Location);
        return Load(Path.Combine(directory, "PortBridge.ini"));
    }

    internal static Profile Load(string path)
    {
        var profile = new Profile();
        string[] lines;
        try
        {
            lines = File.ReadAllLines(path, Encoding.UTF8);
        }
        catch (Exception error) when (error is IOException || error is UnauthorizedAccessException || error is SecurityException)
        {
            return profile;
        }

        foreach (string line in lines)
        {
            int separator = line.IndexOf('=');
            if (separator < 1) continue;
            string key = line.Substring(0, separator).Trim();
            string value = line.Substring(separator + 1).Trim();
            if (key.Equals("Host", StringComparison.OrdinalIgnoreCase) && ValidHost(value))
                profile.Host = value;
            else if (key.Equals("PagePath", StringComparison.OrdinalIgnoreCase) && value.Length > 0 && ValidPage(value))
                profile.PagePath = value;
        }
        return profile;
    }

    internal static bool ValidHost(string host) => SshHosts.IsTarget(host);

    private static bool TryPageUri(int localPort, string input, out Uri page)
    {
        page = null;
        if (localPort < 1 || localPort > 65535 || input == null ||
            input.StartsWith("//", StringComparison.Ordinal) || input != input.Trim())
            return false;
        foreach (char character in input)
        {
            if (character == '\\' || char.IsControl(character)) return false;
        }

        string scheme = Uri.UriSchemeHttp;
        string suffix = input;
        if (Regex.IsMatch(input, @"\A[A-Za-z][A-Za-z0-9+.-]*:"))
        {
            if (!input.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
                !input.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                return false;
            if (!Uri.TryCreate(input, UriKind.Absolute, out Uri uri) || uri.Host.Length == 0)
                return false;
            int authorityStart = input.IndexOf("://", StringComparison.Ordinal) + 3;
            int authorityEnd = input.IndexOfAny(new[] { '/', '?', '#' }, authorityStart);
            if (authorityEnd < 0) authorityEnd = input.Length;
            if (authorityEnd == authorityStart || input.IndexOf('@', authorityStart, authorityEnd - authorityStart) >= 0)
                return false;
            scheme = uri.Scheme;
            suffix = input.Substring(authorityEnd);
        }

        if (!suffix.StartsWith("/", StringComparison.Ordinal)) suffix = "/" + suffix;
        string origin = scheme + "://localhost:" + localPort.ToString(CultureInfo.InvariantCulture);
        return Uri.TryCreate(origin + suffix, UriKind.Absolute, out page) &&
               page.Host == "localhost" && page.Port == localPort && page.Scheme == scheme;
    }

    internal static bool ValidPage(string path) => TryPageUri(80, path, out _);

    internal static string BrowserUrl(int localPort, string path)
    {
        if (!TryPageUri(localPort, path, out Uri page))
            throw new ArgumentException("请输入 HTTP 或 HTTPS 完整网址，或以 / 开头的网页路径。");
        return page.AbsoluteUri;
    }
}
