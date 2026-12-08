import Foundation

private func check(_ condition: Bool, _ message: String) {
    precondition(condition, message)
}

private func fails(_ operation: () throws -> Void) -> Bool {
    do {
        try operation()
        return false
    } catch {
        return true
    }
}

@main
struct ConfigurationTests {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let url = folder.appendingPathComponent("nested/Forwardings.json")
        let first = ForwardingStore(url: url)
        let rule = ForwardingRule(host: "demo", pagePath: "/dashboard")
        rule.local = "18080"
        rule.remote = "8080"
        rule.phase = .connected
        let settings = SavedForwardings(rules: [rule], selectedIndex: 0)

        check(BridgeSettings.defaults() == ("", "/"), "First run must have an empty host")
        let ini = folder.appendingPathComponent("PortBridge.ini")
        try "Host=example\nPagePath=/viewer\n".write(to: ini, atomically: true, encoding: .utf8)
        check(BridgeSettings.defaults() == ("example", "/viewer"), "Explicit defaults must still work")

        check(try first.load() == nil && first.writable, "Missing configuration is a fresh installation")
        try first.save(settings)
        let second = ForwardingStore(url: url)
        let restored = try second.load()!
        check(restored.rules[0].phase == .idle && restored.rules[0].host == "demo", "Restore rules disconnected")
        check(restored.rules[0].remote == "8080" && restored.rules[0].pagePath == "/dashboard", "Restore fields")

        rule.local = "18081"
        try first.save(settings)
        restored.rules[0].local = "18082"
        check(fails { try second.save(restored) } && !second.writable, "Do not replace a newer configuration")
        let current = try ForwardingStore(url: url).load()!
        check(current.rules[0].local == "18081", "A conflicting writer must preserve the first save")

        let previous = #"{"rules":[{"host":"work","local":"1000","remote":"1001","pagePath":"/"}],"selectedIndex":0}"#
        try Data(previous.utf8).write(to: url)
        let migrated = try first.load()!
        check(migrated.rules[0].host == "work", "Restore a configuration from before the schema version existed")
        for bad in ["{", "{}", #"{"version":1,"rules":[],"selectedIndex":0}"#,
                    previous.replacingOccurrences(of: "{\"rules\"", with: "{\"version\":99,\"rules\"")] {
            let original = Data(bad.utf8)
            try original.write(to: url)
            check(fails { _ = try first.load() } && !first.writable, "Refuse an incompatible configuration")
            check(fails { try first.save(settings) }, "A failed load must disable writes")
            check(try Data(contentsOf: url) == original, "Keep the original bytes")
        }

        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        check(fails { _ = try first.load() } && fails { try first.save(settings) }, "Preserve unreadable input")
        try FileManager.default.removeItem(at: url)
        check(try first.load() == nil && first.writable, "Resume saving after explicit recovery")
        print("Configuration tests passed")
    }
}
