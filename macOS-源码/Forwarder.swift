import Darwin
import Foundation

private struct ExternalSSH: Equatable, Sendable {
    let pid: pid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64

    private static func identity(_ pid: pid_t) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_ruid == getuid() else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) == "/usr/bin/ssh"
        else { return nil }
        return Self(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    private struct Listener {
        let pid: pid_t
        let name: String?
        let loopbackOnly: Bool

        func conflictMessage(port: Int, fallback: String) -> String {
            guard let name, !name.isEmpty else { return fallback }
            let owner = "本地端口 \(port) 已被 \(name)（PID \(pid)）占用。"
            if name == "Cursor Helper (Plugin)" {
                return owner + "请在 Cursor 的「端口」面板停止对应转发，或更换本地端口。"
            }
            return owner + "请关闭占用它的服务，或更换本地端口。"
        }
    }

    private static func listener(_ port: Int) -> Listener? {
        let tool = Process(), out = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        tool.arguments = ["-nP", "-a", "-i4TCP:\(port)", "-sTCP:LISTEN", "-Fpcn"]
        tool.standardOutput = out
        tool.standardError = FileHandle.nullDevice
        tool.standardInput = FileHandle.nullDevice
        do { try tool.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { return nil }
        return parseListener(data, port: port)
    }

    private static func parseListener(_ data: Data, port: Int) -> Listener? {
        var candidate: Listener?, current: pid_t?, name: String?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            switch line.first {
            case "p":
                current = pid_t(line.dropFirst())
                name = nil
            case "c":
                name = String(line.dropFirst())
            case "n":
                let wildcard = line == "n*:\(port)" || line == "n0.0.0.0:\(port)"
                guard wildcard || line == "n127.0.0.1:\(port)" else { continue }
                guard let current, candidate == nil || candidate?.pid == current else { return nil }
                candidate = Listener(pid: current, name: name, loopbackOnly: !wildcard && candidate?.loopbackOnly != false)
            default:
                continue
            }
        }
        return candidate
    }

    private static func argv(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 2*1024*1024 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard (3...128).contains(argc) else { return nil }
        // Darwin prefixes the argument vector with the executable path and padding.
        // Decode exactly argc strings. Anything after the last argument is ignored.
        var index = 4
        while index < size && bytes[index] != 0 { index += 1 }
        while index < size && bytes[index] == 0 { index += 1 }
        var args: [String] = []
        for _ in 0..<argc {
            let begin = index
            while index < size && bytes[index] != 0 { index += 1 }
            guard index < size, let arg = String(bytes: bytes[begin..<index], encoding: .utf8) else { return nil }
            args.append(arg)
            index += 1
        }
        return args
    }

    // Narrow whitelist: other options can change the endpoint, user, config,
    // command, or forwarding. Verify both the actual listener and original argv.
    static func matches(_ args: [String], host: String, local: Int, remote: Int) -> Bool {
        guard args.first == "ssh" || args.first == "/usr/bin/ssh", args.last == host else { return false }
        var options = Array(args.dropFirst().dropLast())[...]
        var hasNoCommand = false, hasMapping = false
        let target = "\(local):127.0.0.1:\(remote)"
        while let arg = options.popFirst() {
            if arg == "--" { return options.isEmpty && hasNoCommand && hasMapping }
            guard arg.count >= 2, arg.first == "-" else { return false }
            var flags = arg.dropFirst()
            while let flag = flags.popFirst() {
                switch flag {
                case "N": hasNoCommand = true
                case "T", "n", "f": break
                case "S", "o", "L":
                    guard let value = flags.isEmpty ? options.popFirst() : String(flags) else { return false }
                    flags = ""
                    if flag == "S" {
                        guard value == "none" else { return false }
                    } else if flag == "o" {
                        let fields = value.lowercased().split(separator: "=", maxSplits: 1)
                        guard fields.count == 2 else { return false }
                        let key = fields[0], value = fields[1]
                        switch key {
                        case "batchmode", "exitonforwardfailure": guard value == "yes" else { return false }
                        case "controlmaster", "controlpersist", "gatewayports": guard value == "no" else { return false }
                        case "controlpath": guard value == "none" else { return false }
                        case "connecttimeout", "serveraliveinterval", "serveralivecountmax":
                            guard let number = Int(value), number >= 0 else { return false }
                        default: return false
                        }
                    } else {
                        guard !hasMapping, value == target || value == "127.0.0.1:"+target else { return false }
                        hasMapping = true
                    }
                default: return false
                }
            }
        }
        return hasNoCommand && hasMapping
    }

    enum Inspection: Sendable {
        case reusable(ExternalSSH)
        case occupied(String)
    }

    static func inspect(host: String, local: Int, remote: Int, fallback: String) -> Inspection {
        guard let owner = listener(local) else { return .occupied(fallback) }
        if owner.loopbackOnly, let before = identity(owner.pid), let args = argv(owner.pid),
           matches(args, host: host, local: local, remote: remote), identity(owner.pid) == before {
            return .reusable(before)
        }
        return .occupied(owner.conflictMessage(port: local, fallback: fallback))
    }

    func stillListens(_ port: Int) -> Bool {
        guard let owner = Self.listener(port), owner.loopbackOnly, owner.pid == pid else { return false }
        return Self.identity(pid) == self
    }
}

private final class SSHChild: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private let terminated = DispatchGroup()
    private var lifetimeWriter: FileHandle?
    private var tail = Data()

    func launch(_ arguments: [String], controlID: UUID? = nil,
                exited: @escaping @MainActor @Sendable (Int32) -> Void) throws {
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PortBridgeSSH")
        let mode = controlID.map { ["master", $0.uuidString] } ?? ["client"]
        process.arguments = mode + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        process.environment = environment
        let lifetime = Pipe()
        let writer = lifetime.fileHandleForWriting
        let fd = writer.fileDescriptor
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.standardInput = lifetime.fileHandleForReading
        defer { try? lifetime.fileHandleForReading.close() }
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe.fileHandleForWriting
        let drain = DispatchGroup()
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { drain.leave() }
            let reader = pipe.fileHandleForReading
            while let chunk = try? reader.read(upToCount: 4096), !chunk.isEmpty {
                self.lock.lock()
                self.tail.append(chunk)
                if self.tail.count > 4096 { self.tail.removeFirst(self.tail.count - 4096) }
                self.lock.unlock()
            }
        }
        process.terminationHandler = { [terminated] child in
            terminated.leave()
            _ = drain.wait(timeout: .now() + .milliseconds(250))
            let code = child.terminationStatus
            DispatchQueue.main.async { exited(code) }
        }
        defer { try? pipe.fileHandleForWriting.close() }
        terminated.enter()
        do {
            try process.run()
            lifetimeWriter = writer
        } catch {
            terminated.leave()
            throw error
        }
    }

    var errorText: String {
        lock.lock()
        let bytes = tail
        lock.unlock()
        let text = String(decoding: bytes, as: UTF8.self)
        return text.components(separatedBy: .newlines)
            .map { $0.components(separatedBy: .controlCharacters).joined() }
            .filter { !$0.isEmpty }.suffix(5).joined(separator: "\n")
    }

    func stop() {
        try? lifetimeWriter?.close()
        lifetimeWriter = nil
    }

    func trackExit(in group: DispatchGroup) {
        group.enter()
        terminated.notify(queue: .global(qos: .utility)) { group.leave() }
    }

    func waitForExit(until deadline: DispatchTime) { _ = terminated.wait(timeout: deadline) }
}

@MainActor
final class Forwarder {
    private final class Session {
        let master = SSHChild()
        let host: String
        let localPort: Int
        let remotePort: Int
        let controlID = UUID()
        let status: (Bool, String) -> Void
        let deadline = DispatchTime.now() + .seconds(30)
        var request: SSHChild?
        var observed: ExternalSSH?
        var waitingForForward = true
        var socket: String { "/tmp/PortBridge-\(controlID.uuidString)/ctl" }
        var hasRunningChildren: Bool { master.process.isRunning || request?.process.isRunning == true }

        init(_ host: String, _ localPort: Int, _ remotePort: Int,
             _ status: @escaping (Bool, String) -> Void) {
            self.host = host
            self.localPort = localPort
            self.remotePort = remotePort
            self.status = status
        }
    }

    private var active: [Int: Session] = [:]
    private var retiring: [Session] = []

    func usingExternalForward(localPort: Int) -> Bool { active[localPort]?.observed != nil }

    func start(host: String, localPort: Int, remotePort: Int, status: @escaping (Bool, String) -> Void) {
        let name = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BridgeSettings.validHost(name) else {
            status(false, "请输入有效的 SSH 主机名、别名或 用户@主机。")
            return
        }
        guard (1...65535).contains(localPort), (1...65535).contains(remotePort) else {
            status(false, "端口号须在 1 至 65535 之间。")
            return
        }
        if let existing = active[localPort] {
            status(false, "本地端口 \(localPort) 已用于转发到 \(existing.host) 的 \(existing.remotePort) 端口。")
            return
        }
        let session = Session(name, localPort, remotePort, status)
        active[localPort] = session
        beginWhenAvailable(session)
    }

    private func beginWhenAvailable(_ session: Session) {
        guard active[session.localPort] === session else { return }
        // Don't race a just-cancelled master for its previous listening port.
        if retiring.contains(where: { $0.localPort == session.localPort && $0.master.process.isRunning }) {
            guard DispatchTime.now() < session.deadline else {
                finish(session, message: "上一次 SSH 连接尚未退出，请稍后重试。")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                self?.beginWhenAvailable(session)
            }
            return
        }
        if let (code, reason) = localBindError(session.localPort) {
            if code == EADDRINUSE { inspectOccupiedPort(session, reason: reason) }
            else { finish(session, message: reason) }
            return
        }
        do {
            // Clear forwards inherited from a Host stanza. Add only this mapping
            // after authentication, through the private control socket below.
            let args = ["-M", "-N", "-T", "-S", session.socket,
                        "-o", "ControlPersist=no", "-o", "ForkAfterAuthentication=no",
                        "-o", "BatchMode=yes",
                        "-o", "ClearAllForwardings=yes", "-o", "ExitOnForwardFailure=yes",
                        "-o", "GatewayPorts=no", "-o", "PermitLocalCommand=no",
                        "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "Tunnel=no",
                        "-o", "ConnectTimeout=15", "-o", "ConnectionAttempts=1",
                        "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                        "--", session.host]
            try session.master.launch(args, controlID: session.controlID) { [weak self, weak session] code in
                guard let self, let session else { return }
                if self.active[session.localPort] === session {
                    self.finish(session, message: self.diagnostic("SSH 连接已退出（\(code)）。", session))
                } else {
                    self.cleanRetired()
                }
            }
            waitForControlSocket(session)
        } catch {
            finish(session, message: "无法启动系统 SSH。\n" + error.localizedDescription)
        }
    }

    private func inspectOccupiedPort(_ session: Session, reason: String) {
        let host = session.host, local = session.localPort, remote = session.remotePort
        Task { [weak self] in
            let inspection = await Task.detached(priority: .utility) {
                ExternalSSH.inspect(host: host, local: local, remote: remote, fallback: reason)
            }.value
            guard let self, self.active[local] === session else { return }
            switch inspection {
            case .occupied(let message):
                self.finish(session, message: message)
            case .reusable(let match):
                session.observed = match
                session.waitingForForward = false
                session.status(true, "已复用已有 SSH 转发（只读），监听 127.0.0.1:\(local)")
                self.monitor(match, session: session)
            }
        }
    }

    private func monitor(_ external: ExternalSSH, session: Session) {
        let port = session.localPort
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            guard let self, self.active[port] === session else { return }
            Task {
                let alive = await Task.detached(priority: .utility) { external.stillListens(port) }.value
                guard self.active[port] === session else { return }
                if alive { self.monitor(external, session: session) }
                else { self.finish(session, message: "已复用的外部 SSH 转发已停止或无法继续确认。") }
            }
        }
    }

    private func waitForControlSocket(_ session: Session) {
        guard active[session.localPort] === session else { return }
        if DispatchTime.now() >= session.deadline {
            finish(session, message: diagnostic("等待 SSH 建立转发超时。", session))
            return
        }
        if session.request == nil && FileManager.default.fileExists(atPath: session.socket) {
            let request = SSHChild()
            session.request = request
            let mapping = "127.0.0.1:\(session.localPort):127.0.0.1:\(session.remotePort)"
            do {
                // This client talks exclusively to our master, without consulting
                // other SSH configs or opening a second network connection.
                try request.launch(["-F", "/dev/null", "-S", session.socket, "-O", "forward",
                                    "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
                                    "-L", mapping, "--", session.host]) { [weak self, weak session] code in
                    guard let self, let session else { return }
                    guard self.active[session.localPort] === session else {
                        self.cleanRetired()
                        return
                    }
                    if code == 0 && session.master.process.isRunning {
                        session.waitingForForward = false
                        session.status(true, "正在监听 127.0.0.1:\(session.localPort)")
                    } else {
                        self.finish(session, message: self.diagnostic("SSH 未能监听本地端口 \(session.localPort)。", session))
                    }
                }
            } catch {
                finish(session, message: "无法向 SSH 请求转发。\n" + error.localizedDescription)
                return
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            if session.waitingForForward { self?.waitForControlSocket(session) }
        }
    }

    private func diagnostic(_ message: String, _ session: Session) -> String {
        [message, session.master.errorText, session.request?.errorText ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func finish(_ session: Session, message: String) {
        guard active[session.localPort] === session else { return }
        stop(localPort: session.localPort)
        session.status(false, message)
    }

    func stop(localPort: Int, onStopped: (() -> Void)? = nil) {
        if let session = active.removeValue(forKey: localPort) {
            session.waitingForForward = false
            if session.observed == nil {
                session.request?.stop()
                session.master.stop()
                if session.hasRunningChildren { retiring.append(session) }
            }
        }
        guard let onStopped else { return }
        // A replacement session can be cancelled while the previous owner is still exiting.
        let stopping = retiring.filter { $0.localPort == localPort && $0.hasRunningChildren }
        guard !stopping.isEmpty else { onStopped(); return }
        let exits = DispatchGroup()
        for session in stopping {
            session.master.trackExit(in: exits)
            session.request?.trackExit(in: exits)
        }
        exits.notify(queue: .main) { onStopped() }
    }

    func stopAll() {
        let stopping = Array(active.values) + retiring
        for port in Array(active.keys) { stop(localPort: port) }
        // Notify every helper first. Allow cleanup before system sleep without
        // waiting indefinitely on a stalled process or a blocked filesystem.
        let deadline = DispatchTime.now() + .seconds(1)
        for session in stopping {
            session.master.waitForExit(until: deadline)
            session.request?.waitForExit(until: deadline)
        }
        cleanRetired()
    }

    private func cleanRetired() {
        retiring.removeAll { !$0.hasRunningChildren }
    }

    private func localBindError(_ port: Int) -> (Int32, String)? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (errno, "无法创建本地套接字。") }
        defer { Darwin.close(fd) }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return nil }
        let code = errno
        if code == EADDRINUSE {
            return (code, "本机 127.0.0.1:\(port) 已被占用。请选择其他本地端口，或关闭占用它的连接。")
        }
        return (code, "无法使用本机端口 \(port)。\n" + String(cString: strerror(code)))
    }
}
