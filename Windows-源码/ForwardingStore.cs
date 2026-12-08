using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;

namespace PortBridge;

[DataContract]
internal sealed class ForwardingRule
{
    [DataMember(Name = "host", IsRequired = true)]
    public string Host { get; set; } = "";

    [DataMember(Name = "local", IsRequired = true)]
    public string Local { get; set; } = "";

    [DataMember(Name = "remote", IsRequired = true)]
    public string Remote { get; set; } = "";

    [DataMember(Name = "pagePath", IsRequired = true)]
    public string PagePath { get; set; } = "/";

    public ForwardingRule() { }

    public ForwardingRule(string host, string pagePath)
    {
        Host = host;
        PagePath = pagePath;
    }
}

[DataContract]
internal sealed class SavedForwardings
{
    [DataMember(Name = "rules", IsRequired = true)]
    public List<ForwardingRule> Rules { get; private set; }

    [DataMember(Name = "selectedIndex", IsRequired = true)]
    public int SelectedIndex { get; private set; }

    [DataMember(Name = "version", EmitDefaultValue = false)]
    private int? Version { get; set; }

    public SavedForwardings(IList<ForwardingRule> rules, int selectedIndex)
    {
        Version = 1;
        Rules = new List<ForwardingRule>(rules);
        SelectedIndex = selectedIndex;
    }

    public void Validate()
    {
        if (Version.HasValue && Version.Value != 1)
            throw new InvalidDataException("此版本无法读取该转发配置。");
        if (Rules == null || Rules.Count == 0 || Rules.Any(rule =>
            rule == null || rule.Host == null || rule.Local == null ||
            rule.Remote == null || rule.PagePath == null))
            throw new InvalidDataException("转发配置中的规则不完整。");
        if (SelectedIndex < 0 || SelectedIndex >= Rules.Count)
            SelectedIndex = 0;
    }
}

internal sealed class ForwardingStore
{
    public static string DefaultPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "PortBridge", "Forwardings.json");

    private readonly string path;
    private readonly DataContractJsonSerializer serializer = new DataContractJsonSerializer(typeof(SavedForwardings));
    private byte[] lastRead;
    public bool CanSave { get; private set; }

    public ForwardingStore(string path)
    {
        this.path = Path.GetFullPath(path);
    }

    private byte[] ReadIfPresent()
    {
        try { return File.ReadAllBytes(path); }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
    }

    private static bool SameBytes(byte[] left, byte[] right)
    {
        return left == right || (left != null && right != null && left.SequenceEqual(right));
    }

    public SavedForwardings Load()
    {
        CanSave = false;
        byte[] data = ReadIfPresent();
        SavedForwardings saved = null;
        if (data != null)
        {
            using var input = new MemoryStream(data);
            saved = (SavedForwardings)serializer.ReadObject(input);
            if (saved == null)
                throw new InvalidDataException("转发配置为空。");
            saved.Validate();
        }
        lastRead = data;
        CanSave = true;
        return saved;
    }

    public void Save(IList<ForwardingRule> rules, int selectedIndex)
    {
        if (!CanSave)
            throw new IOException("已暂停保存，请检查配置并重新打开 PortBridge。");

        var settings = new SavedForwardings(rules, selectedIndex);
        settings.Validate();
        using var memory = new MemoryStream();
        serializer.WriteObject(memory, settings);
        byte[] next = memory.ToArray();
        if (SameBytes(next, lastRead))
            return;

        string directory = Path.GetDirectoryName(path);
        Directory.CreateDirectory(directory);
        // A separate lock keeps the comparison and replacement together across writers.
        using var fileLock = new FileStream(path + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        byte[] current = ReadIfPresent();
        if (!SameBytes(current, lastRead))
        {
            CanSave = false;
            throw new IOException("转发配置已在外部更改。请重新打开以载入最新配置。");
        }

        string temporary = Path.Combine(directory, Guid.NewGuid().ToString("N") + ".tmp");
        try
        {
            using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                output.Write(next, 0, next.Length);
                output.Flush(true);
            }
            if (lastRead == null)
                File.Move(temporary, path);
            else
                File.Replace(temporary, path, null);
            lastRead = next;
        }
        finally
        {
            if (File.Exists(temporary))
                File.Delete(temporary);
        }
    }
}
