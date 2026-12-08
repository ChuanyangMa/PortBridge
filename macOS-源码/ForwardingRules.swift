import AppKit
import Darwin

final class ForwardingRule: Codable {
    private enum CodingKeys: String, CodingKey {
        case host, local, remote, pagePath
    }

    enum Phase {
        case idle, starting, connected, removing, failed

        var title: String {
            switch self {
            case .idle: return "未连接"
            case .starting: return "连接中"
            case .connected: return "已连接"
            case .removing: return "正在移除"
            case .failed: return "连接失败"
            }
        }

        var color: NSColor {
            switch self {
            case .idle: return .secondaryLabelColor
            case .starting, .removing: return .systemOrange
            case .connected: return .systemGreen
            case .failed: return .systemRed
            }
        }

        var isActive: Bool { self == .starting || self == .connected }
    }

    var host: String
    var local = ""
    var remote = ""
    var pagePath: String
    var phase: Phase = .idle
    var detail = "填写本地和远端端口即可连接。"

    func canRemove(from count: Int) -> Bool {
        phase != .removing && (count > 1 || phase != .idle || !host.isEmpty ||
                               !local.isEmpty || !remote.isEmpty || pagePath != "/")
    }

    var idleHint: String {
        guard BridgeSettings.portNumber(local) != nil, BridgeSettings.portNumber(remote) != nil else {
            return "填写本地和远端端口即可连接。"
        }
        return BridgeSettings.validHost(host) ? "按回车键连接转发。" : "填写 SSH 主机即可连接。"
    }

    init(host: String, pagePath: String) {
        self.host = host
        self.pagePath = pagePath
    }
}

struct SavedForwardings: Codable {
    let rules: [ForwardingRule]
    let selectedIndex: Int
    let version: Int?

    init(rules: [ForwardingRule], selectedIndex: Int) {
        self.rules = rules
        self.selectedIndex = selectedIndex
        version = 1
    }

    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PortBridge", isDirectory: true)
            .appendingPathComponent("Forwardings.json")
    }
}

final class ForwardingStore {
    private let url: URL
    private var lastRead: Data?
    private(set) var writable = false

    init(url: URL) {
        self.url = url
    }

    private func readIfPresent() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            var attributes = stat()
            if lstat(url.path, &attributes) == -1 && errno == ENOENT { return nil }
            throw error
        }
    }

    func load() throws -> SavedForwardings? {
        writable = false
        let data = try readIfPresent()
        let saved = try data.map { try JSONDecoder().decode(SavedForwardings.self, from: $0) }
        if let saved, (saved.version ?? 1) != 1 || saved.rules.isEmpty {
            throw CocoaError(.fileReadCorruptFile)
        }
        lastRead = data
        writable = true
        return saved
    }

    func save(_ settings: SavedForwardings) throws {
        guard writable else { throw CocoaError(.fileWriteNoPermission) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(settings)
        guard data != lastRead else { return }

        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Serialize the comparison and atomic replacement across app instances.
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard try readIfPresent() == lastRead else {
            writable = false
            throw CocoaError(.fileWriteFileExists)
        }
        try data.write(to: url, options: .atomic)
        lastRead = data
    }
}
