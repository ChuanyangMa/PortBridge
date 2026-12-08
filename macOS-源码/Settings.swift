import Darwin
import Foundation

enum BridgeSettings {
    static func defaults() -> (host: String, pagePath: String) {
        var result = (host: "", pagePath: "/")
        let bundle = Bundle.main.bundleURL
        let folder = bundle.pathExtension.lowercased() == "app"
            ? bundle.deletingLastPathComponent()
            : (Bundle.main.executableURL?.deletingLastPathComponent() ?? bundle)
        let ini = folder.appendingPathComponent("PortBridge.ini")
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else { return result }
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "host" where validHost(value): result.host = value
            case "pagepath" where !value.isEmpty && webURL(input: value, localPort: 80) != nil: result.pagePath = value
            default: continue
            }
        }
        return result
    }

    static func portNumber(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(value), (1...65535).contains(number) else { return nil }
        return number
    }

    static func validHost(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-") else { return false }
        let pieces = value.split(separator: "@", omittingEmptySubsequences: false)
        guard pieces.count <= 2, let host = pieces.last, !host.isEmpty,
              !host.hasPrefix("-") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.+-"))
        if pieces.count == 2 {
            let user = pieces[0]
            guard !user.isEmpty, user.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        }
        if host.contains(":") {
            var address = String(host)
            if address.hasPrefix("[") && address.hasSuffix("]") {
                address = String(address.dropFirst().dropLast())
            }
            let scoped = address.split(separator: "%", omittingEmptySubsequences: false)
            guard scoped.count <= 2, let ip = scoped.first else { return false }
            if scoped.count == 2 && (scoped[1].isEmpty || !scoped[1].unicodeScalars.allSatisfy(allowed.contains)) {
                return false
            }
            var binary = in6_addr()
            return String(ip).withCString { inet_pton(AF_INET6, $0, &binary) == 1 }
        }
        return host.unicodeScalars.allSatisfy(allowed.contains)
    }

    static func webURL(input: String, localPort: Int) -> URL? {
        guard (1...65535).contains(localPort),
              input == input.trimmingCharacters(in: .whitespacesAndNewlines),
              input.rangeOfCharacter(from: .controlCharacters) == nil,
              !input.hasPrefix("//"), !input.contains("\\") else { return nil }

        var scheme = "http"
        var suffix = input[...]
        if input.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil {
            guard let delimiter = input.range(of: "://"),
                  let components = URLComponents(string: input),
                  let remoteScheme = components.scheme?.lowercased(),
                  ["http", "https"].contains(remoteScheme),
                  let host = components.host, !host.isEmpty else { return nil }
            let remainder = input[delimiter.upperBound...]
            let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? remainder.endIndex
            guard !remainder[..<authorityEnd].contains("@"),
                  !host.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
                  components.port.map({ (0...65535).contains($0) }) ?? true else { return nil }
            scheme = remoteScheme
            suffix = remainder[authorityEnd...]
        }
        let path = suffix.hasPrefix("/") ? String(suffix) : "/" + suffix
        guard let url = URL(string: "\(scheme)://localhost:\(localPort)\(path)"),
              url.host == "localhost", url.port == localPort, url.scheme == scheme else { return nil }
        return url
    }

    static func hosts() -> [String] {
        let userRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        let systemRoot = URL(fileURLWithPath: "/etc/ssh", isDirectory: true)
        var aliases: [String] = []
        var seen = Set<String>()
        var visited = Set<String>()
        func read(_ file: URL, relativeTo root: URL, depth: Int) {
            let canonical = file.standardizedFileURL.resolvingSymlinksInPath()
            let key = root.path + "|" + canonical.path
            guard depth <= 16, visited.insert(key).inserted,
                  let attributes = try? canonical.resourceValues(forKeys: [.isRegularFileKey]),
                  attributes.isRegularFile == true else { return }
            let name = canonical.lastPathComponent.lowercased()
            guard !["authorized_keys", "known_hosts", "known_hosts.old"].contains(name),
                  !["pem", "key", "pub", "p12", "pfx"].contains(canonical.pathExtension.lowercased()),
                  !(name.hasPrefix("id_") && canonical.pathExtension.isEmpty),
                  let contents = configText(at: canonical) else { return }
            for line in contents.split(whereSeparator: \.isNewline) {
                let parts = configWords(line)
                switch parts.first?.lowercased() {
                case "host":
                    for alias in parts.dropFirst() where !alias.contains("[") && validHost(alias) && seen.insert(alias.lowercased()).inserted {
                        aliases.append(alias)
                    }
                case "include":
                    for pattern in parts.dropFirst() {
                        let expanded = NSString(string: pattern).expandingTildeInPath
                        let fullPath = expanded.hasPrefix("/") ? expanded : root.appendingPathComponent(expanded).path
                        var result = glob_t()
                        let status = Darwin.glob(fullPath, GLOB_NOSORT, nil, &result)
                        defer { globfree(&result) }
                        guard status == 0, let paths = result.gl_pathv else { continue }
                        let matches = (0..<Int(result.gl_pathc)).compactMap { paths[$0].map { String(cString: $0) } }.sorted()
                        for path in matches { read(URL(fileURLWithPath: path), relativeTo: root, depth: depth + 1) }
                    }
                default: continue
                }
            }
        }
        read(userRoot.appendingPathComponent("config"), relativeTo: userRoot, depth: 0)
        read(systemRoot.appendingPathComponent("ssh_config"), relativeTo: systemRoot, depth: 0)
        return aliases
    }

    private static func configText(at url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        do {
            // A broad Include can match a key with an unconventional filename.
            // Inspect only the format prefix before considering the rest as config.
            var data = try file.read(upToCount: 10) ?? Data()
            guard !data.starts(with: "-----BEGIN".utf8),
                  !data.starts(with: "PuTTY-User".utf8) else { return nil }
            data.append(try file.readToEnd() ?? Data())
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private static func configWords(_ line: Substring) -> [String] {
        var words: [String] = []
        var word = ""
        var quote: Character?
        var escaped = false
        for char in line {
            if escaped {
                word.append(char)
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if let delimiter = quote {
                if char == delimiter { quote = nil } else { word.append(char) }
            } else if char == "\"" || char == "'" {
                quote = char
            } else if char == "#" && word.isEmpty {
                break
            } else if char.isWhitespace || (char == "=" && words.isEmpty) {
                if !word.isEmpty { words.append(word); word = "" }
            } else if char == "=" && words.count == 1 && word.isEmpty {
                continue
            } else {
                word.append(char)
            }
        }
        guard quote == nil, !escaped else { return [] }
        if !word.isEmpty { words.append(word) }
        return words
    }
}
