using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using PortBridge;

internal static class ConfigurationTests
{
    private static void Check(bool condition, string detail)
    {
        if (!condition) throw new Exception(detail);
    }

    private static void ExpectFailure(Action action)
    {
        try { action(); }
        catch (Exception) { return; }
        throw new Exception("Operation unexpectedly succeeded.");
    }

    private static void Test(string directory)
    {
        string path = Path.Combine(directory, "PortBridge", "Forwardings.json");
        var first = new ForwardingStore(path);
        var second = new ForwardingStore(path);
        var rule = new ForwardingRule();
        Check(rule.Host == "" && rule.Local == "" && rule.Remote == "" && rule.PagePath == "/", "Fresh rule");
        var rules = new List<ForwardingRule> { rule, new ForwardingRule("demo", "/viewer") };
        rule.Local = "18080";
        rule.Remote = "8080";
        Check(first.Load() == null && first.CanSave, "Fresh store");
        first.Save(rules, 1);

        var restored = second.Load();
        Check(restored.SelectedIndex == 1 && restored.Rules.Count == 2, "Restore selection");
        Check(restored.Rules[0].Local == "18080" && restored.Rules[1].Host == "demo", "Restore fields");
        rule.Local = "18081";
        using (var busy = new FileStream(path + ".lock", FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            ExpectFailure(() => first.Save(rules, 1));
            Check(first.CanSave, "Temporary lock contention must allow retry");
        }
        first.Save(rules, 1);
        restored.Rules[0].Local = "18082";
        ExpectFailure(() => second.Save(restored.Rules, 1));
        Check(!second.CanSave && first.Load().Rules[0].Local == "18081", "Preserve concurrent edits");

        const string legacy = "{\"rules\":[{\"host\":\"demo\",\"local\":\"1\",\"remote\":\"2\",\"pagePath\":\"/\"}],\"selectedIndex\":0}";
        File.WriteAllText(path, legacy);
        Check(second.Load().Rules[0].Host == "demo", "Read unversioned files");
        foreach (string bad in new[] {
            "{", "{}", "null", legacy + "garbage",
            legacy.Replace("\"rules\"", "\"version\":99,\"rules\""),
            legacy.Replace("\"demo\"", "null"), "{\"rules\":[],\"selectedIndex\":0}"
        })
        {
            byte[] original = Encoding.UTF8.GetBytes(bad);
            File.WriteAllBytes(path, original);
            ExpectFailure(() => second.Load());
            Check(!second.CanSave, "Block writes after failed load");
            ExpectFailure(() => second.Save(rules, 0));
            Check(File.ReadAllBytes(path).SequenceEqual(original), "Preserve unreadable configuration");
        }

        File.Delete(path);
        Directory.CreateDirectory(path);
        ExpectFailure(() => first.Load());
        ExpectFailure(() => first.Save(rules, 0));
        Check(Directory.Exists(path), "Preserve configuration path on read error");
        Directory.Delete(path);
        Check(first.Load() == null && first.CanSave, "Recover after moving broken configuration");
        first.Save(rules, 1);
    }

    private static void Main()
    {
        string directory = Path.Combine(Path.GetTempPath(), "PortBridge-config-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            Test(directory);
            Console.WriteLine("Configuration tests passed");
        }
        finally { Directory.Delete(directory, true); }
    }
}
