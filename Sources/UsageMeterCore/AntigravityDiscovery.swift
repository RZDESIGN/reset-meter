import Darwin
import Foundation

extension AntigravityUsageReader {
    struct ServerTarget: Equatable, Sendable {
        let pid: String
        let csrfToken: String
        let ports: [Int]
        let httpsPort: Int?
        let httpPort: Int?

        init(
            pid: String,
            csrfToken: String,
            ports: [Int],
            httpsPort: Int? = nil,
            httpPort: Int? = nil
        ) {
            self.pid = pid
            self.csrfToken = csrfToken
            self.ports = ports
            self.httpsPort = httpsPort
            self.httpPort = httpPort
        }

        var candidateEndpoints: [(scheme: String, port: Int)] {
            var endpoints: [(String, Int)] = []
            var seen = Set<String>()
            func append(_ scheme: String, _ port: Int) {
                guard (1...65_535).contains(port) else { return }
                if seen.insert("\(scheme):\(port)").inserted {
                    endpoints.append((scheme, port))
                }
            }
            if let httpsPort { append("https", httpsPort) }
            if let httpPort { append("http", httpPort) }
            for port in ports where port != httpsPort && port != httpPort {
                append("https", port)
                append("http", port)
            }
            return endpoints
        }
    }

    // MARK: - CLI Discovery & Environment

    public static func findAgyExecutable(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        systemDirectories: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
        ]
    ) -> URL? {
        let fileManager = FileManager.default
        var candidates: [URL] = [
            home.appending(path: ".local/bin/agy"),
        ]
        candidates += systemDirectories.map { $0.appending(path: "agy") }
        candidates += [
            home.appending(path: ".bun/bin/agy"),
            home.appending(path: ".gemini/antigravity/bin/agy"),
            home.appending(path: ".gemini/antigravity-cli/bin/agy"),
        ]
        candidates += (environment["PATH"] ?? "")
            .split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0)).appending(path: "agy") }

        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    static func cliEnvironment(
        executable: URL,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = inherited
        environment["PATH"] = executable.deletingLastPathComponent().path
            + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        // Strip ambient API keys so `agy usage` reads the signed-in Google account instead of disabling quota checks.
        for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY"] {
            environment.removeValue(forKey: key)
        }
        return environment
    }

    // MARK: - Local language_server Process & Daemon Discovery

    static func discoverTargets(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [ServerTarget] {
        var targetsByPID: [String: ServerTarget] = [:]
        var pidOrder: [String] = []

        func merge(_ target: ServerTarget) {
            if let existing = targetsByPID[target.pid] {
                var mergedPorts = existing.ports
                for port in target.ports where !mergedPorts.contains(port) {
                    mergedPorts.append(port)
                }
                targetsByPID[target.pid] = ServerTarget(
                    pid: target.pid,
                    csrfToken: existing.csrfToken,
                    ports: mergedPorts,
                    httpsPort: existing.httpsPort ?? target.httpsPort,
                    httpPort: existing.httpPort ?? target.httpPort
                )
            } else {
                pidOrder.append(target.pid)
                targetsByPID[target.pid] = target
            }
        }

        let daemonDir = home.appending(path: ".gemini/antigravity/daemon", directoryHint: .isDirectory)
        for target in discoverDaemonTargets(directory: daemonDir, isLiveLanguageServer: isLiveLanguageServerPID) {
            merge(target)
        }

        if let psOutput = SubprocessRunner.runString(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid,command"],
            timeout: 3
        ) {
            let processTargets = parseTargets(
                psOutput: psOutput,
                envProvider: { pid in
                    SubprocessRunner.runString(
                        executable: URL(fileURLWithPath: "/bin/ps"),
                        arguments: ["eww", "-p", pid],
                        timeout: 2
                    )
                },
                portsProvider: { pid in
                    guard let lsofOutput = SubprocessRunner.runString(
                        executable: URL(fileURLWithPath: "/usr/sbin/lsof"),
                        arguments: ["-Pan", "-p", pid, "-iTCP", "-sTCP:LISTEN"],
                        timeout: 3
                    ) else { return [] }
                    return parseListeningPorts(lsofOutput: lsofOutput)
                }
            )
            for target in processTargets {
                merge(target)
            }
        }

        return pidOrder.compactMap { targetsByPID[$0] }
    }

    static func discoverDaemonTargets(
        directory: URL,
        isLiveLanguageServer: (String) -> Bool
    ) -> [ServerTarget] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let sortedFiles = files
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { lhs, rhs in
                let leftDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rightDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return leftDate > rightDate
            }

        var targets: [ServerTarget] = []
        for file in sortedFiles {
            guard let data = try? Data(contentsOf: file),
                  let target = parseDaemonFile(data: data),
                  isLiveLanguageServer(target.pid) else { continue }
            targets.append(target)
        }
        return targets
    }

    static func parseDaemonFile(data: Data) -> ServerTarget? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pidInt = parseNonNegativeInt(object["pid"]), pidInt > 0,
              let csrf = (object["csrfToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !csrf.isEmpty else {
            return nil
        }

        let httpsPort = parseNonNegativeInt(object["httpsPort"]).flatMap { (1...65_535).contains($0) ? $0 : nil }
        let httpPort = parseNonNegativeInt(object["httpPort"]).flatMap { (1...65_535).contains($0) ? $0 : nil }
        var ports: [Int] = []
        if let httpsPort { ports.append(httpsPort) }
        if let httpPort, !ports.contains(httpPort) { ports.append(httpPort) }
        guard !ports.isEmpty else { return nil }

        return ServerTarget(
            pid: String(pidInt),
            csrfToken: csrf,
            ports: ports,
            httpsPort: httpsPort,
            httpPort: httpPort
        )
    }

    private static func isLiveLanguageServerPID(_ pid: String) -> Bool {
        guard let pidValue = pid_t(pid), pidValue > 0 else { return false }
        if kill(pidValue, 0) != 0 && errno != EPERM {
            return false
        }
        guard let cmd = SubprocessRunner.runString(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-p", pid, "-o", "command="],
            timeout: 2
        ) else {
            return false
        }
        return cmd.contains("language_server")
    }

    static func parseTargets(
        psOutput: String,
        envProvider: (String) -> String? = { _ in nil },
        portsProvider: (String) -> [Int]
    ) -> [ServerTarget] {
        var targets: [ServerTarget] = []
        for rawLine in psOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("language_server"),
                  line.localizedCaseInsensitiveContains("antigravity") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let pid = parts.first.map(String.init), !pid.isEmpty else { continue }

            let csrf = extractFlag("--csrf_token", from: line)
                ?? envProvider(pid).flatMap { ClaudeCredentials.extractEnv("ANTIGRAVITY_SERVER_CSRF_TOKEN", from: $0) }
            guard let csrf, !csrf.isEmpty else { continue }

            let ports = portsProvider(pid)
            guard !ports.isEmpty else { continue }
            targets.append(ServerTarget(pid: pid, csrfToken: csrf, ports: ports))
        }
        return targets
    }

    static func parseListeningPorts(lsofOutput: String) -> [Int] {
        var ports: [Int] = []
        var seen = Set<Int>()
        let markers = ["127.0.0.1:", "[::1]:"]
        for line in lsofOutput.split(whereSeparator: \.isNewline) {
            for marker in markers {
                guard let range = line.range(of: marker) else { continue }
                let digits = line[range.upperBound...].prefix(while: \.isNumber)
                if let port = Int(digits), port > 0, seen.insert(port).inserted {
                    ports.append(port)
                }
            }
        }
        return ports
    }

    private static func extractFlag(_ flag: String, from commandLine: String) -> String? {
        let tokens = commandLine.split(whereSeparator: \.isWhitespace).map(String.init)
        for (index, token) in tokens.enumerated() {
            if token == flag, index + 1 < tokens.count {
                return tokens[index + 1]
            }
            if token.hasPrefix(flag + "=") {
                return String(token.dropFirst(flag.count + 1))
            }
        }
        return nil
    }
}
