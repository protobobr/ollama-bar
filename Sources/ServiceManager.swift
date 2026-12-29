import Foundation
import Darwin

struct ManagedServiceConfig: Equatable {
    var isInstalled: Bool = false
    var allowLAN: Bool = true
    var keepLoadedForever: Bool = true
    var warmupModel: String? = nil
    var usesHomebrewAgent: Bool = false
}

enum ServiceError: LocalizedError {
    case ollamaBinaryNotFound
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .ollamaBinaryNotFound:
            return "Could not find the ollama binary (is Ollama installed via Homebrew?)."
        case let .commandFailed(message):
            return message
        }
    }
}

final class ServiceManager: @unchecked Sendable {
    static let serviceLabel = "com.ollamabar.ollama"
    static let warmupLabel = "com.ollamabar.ollama-warmup"
    private static let legacyLabels = ["sh.brew.ollama", "com.mturilin.ollama", "com.mturilin.ollama-warmup"]

    private static var homeDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    static var launchAgentsDir: URL {
        homeDir.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    static var servicePlistURL: URL {
        launchAgentsDir.appendingPathComponent("\(serviceLabel).plist")
    }

    static var warmupPlistURL: URL {
        launchAgentsDir.appendingPathComponent("\(warmupLabel).plist")
    }

    static var supportDir: URL {
        homeDir.appendingPathComponent("Library/Application Support/OllamaBar", isDirectory: true)
    }

    static var warmupScriptURL: URL {
        supportDir.appendingPathComponent("ollama-warmup.sh")
    }

    static var ollamaBinaryPath: String? {
        let candidates = [
            "/opt/homebrew/opt/ollama/bin/ollama",
            "/opt/homebrew/bin/ollama",
            "/usr/local/opt/ollama/bin/ollama",
            "/usr/local/bin/ollama",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var workingDirectoryPath: String {
        for path in ["/opt/homebrew/var", "/usr/local/var"] {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return homeDir.path
    }

    static var logPath: String {
        for path in ["/opt/homebrew/var/log/ollama.log", "/usr/local/var/log/ollama.log"] {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        for dir in ["/opt/homebrew/var/log", "/usr/local/var/log"] {
            if FileManager.default.fileExists(atPath: dir) {
                return dir + "/ollama.log"
            }
        }
        return homeDir.appendingPathComponent("Library/Logs/ollama.log").path
    }

    static var warmupLogPath: String {
        let dir = (logPath as NSString).deletingLastPathComponent
        return (dir as NSString).appendingPathComponent("ollama-warmup.log")
    }

    static var brewPath: String {
        for path in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return "/opt/homebrew/bin/brew"
    }

    static func localLANIP() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: current.pointee.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if result == 0 {
                let ip = String(cString: hostname)
                if name == "en0" { return ip }
                if name.hasPrefix("en") && fallback == nil { fallback = ip }
            }
        }
        return fallback
    }

    func readConfig() -> ManagedServiceConfig {
        let fm = FileManager.default
        let brewPlist = Self.launchAgentsDir.appendingPathComponent("sh.brew.ollama.plist")
        var config = ManagedServiceConfig(
            isInstalled: fm.fileExists(atPath: Self.servicePlistURL.path),
            allowLAN: UserDefaults.standard.object(forKey: "allowLAN") as? Bool ?? true,
            keepLoadedForever: UserDefaults.standard.object(forKey: "keepLoadedForever") as? Bool ?? true,
            warmupModel: UserDefaults.standard.string(forKey: "warmupModel"),
            usesHomebrewAgent: fm.fileExists(atPath: brewPlist.path)
        )

        if config.isInstalled,
           let data = try? Data(contentsOf: Self.servicePlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let env = plist["EnvironmentVariables"] as? [String: String]
        {
            if let host = env["OLLAMA_HOST"] {
                config.allowLAN = host.hasPrefix("0.0.0.0") || host.hasPrefix("[::]")
            }
            if let keepAlive = env["OLLAMA_KEEP_ALIVE"] {
                config.keepLoadedForever = (keepAlive == "-1")
            }
        }

        if fm.fileExists(atPath: Self.warmupPlistURL.path),
           let data = try? Data(contentsOf: Self.warmupPlistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let env = plist["EnvironmentVariables"] as? [String: String],
           let model = env["OLLAMA_WARMUP_MODEL"], !model.isEmpty
        {
            config.warmupModel = model
        }

        return config
    }

    private func saveDefaults(_ config: ManagedServiceConfig) {
        UserDefaults.standard.set(config.allowLAN, forKey: "allowLAN")
        UserDefaults.standard.set(config.keepLoadedForever, forKey: "keepLoadedForever")
        if let model = config.warmupModel, !model.isEmpty {
            UserDefaults.standard.set(model, forKey: "warmupModel")
        } else {
            UserDefaults.standard.removeObject(forKey: "warmupModel")
        }
    }

    func installService(_ config: ManagedServiceConfig, runWarmupNow: Bool = true) async throws {
        guard let binary = Self.ollamaBinaryPath else {
            throw ServiceError.ollamaBinaryNotFound
        }

        var updated = config
        updated.isInstalled = true
        saveDefaults(updated)

        try await runBackground {
            let fm = FileManager.default
            try fm.createDirectory(at: Self.launchAgentsDir, withIntermediateDirectories: true)
            let logDir = (Self.logPath as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)

            // Unload and remove any conflicting legacy/Homebrew LaunchAgents.
            for label in Self.legacyLabels {
                let legacyURL = Self.launchAgentsDir.appendingPathComponent("\(label).plist")
                if fm.fileExists(atPath: legacyURL.path) {
                    _ = Self.exec("/bin/launchctl", ["unload", "-w", legacyURL.path])
                    try? fm.removeItem(at: legacyURL)
                }
            }

            // Unload existing managed service before rewriting.
            if fm.fileExists(atPath: Self.servicePlistURL.path) {
                _ = Self.exec("/bin/launchctl", ["unload", Self.servicePlistURL.path])
                Thread.sleep(forTimeInterval: 0.4)
            }

            let env: [String: String] = [
                "OLLAMA_FLASH_ATTENTION": "1",
                "OLLAMA_HOST": updated.allowLAN ? "0.0.0.0:11434" : "127.0.0.1:11434",
                "OLLAMA_KEEP_ALIVE": updated.keepLoadedForever ? "-1" : "5m",
                "OLLAMA_KV_CACHE_TYPE": "q8_0",
            ]

            let servicePlist: [String: Any] = [
                "Label": Self.serviceLabel,
                "EnvironmentVariables": env,
                "KeepAlive": true,
                "RunAtLoad": true,
                "ProcessType": "Interactive",
                "ProgramArguments": [binary, "serve"],
                "WorkingDirectory": Self.workingDirectoryPath,
                "StandardOutPath": Self.logPath,
                "StandardErrorPath": Self.logPath,
            ]

            let plistData = try PropertyListSerialization.data(
                fromPropertyList: servicePlist,
                format: .xml,
                options: 0
            )
            try plistData.write(to: Self.servicePlistURL, options: .atomic)

            let loadRes = Self.exec("/bin/launchctl", ["load", "-w", Self.servicePlistURL.path])
            if loadRes.status != 0 {
                throw ServiceError.commandFailed(
                    loadRes.output.isEmpty ? "launchctl load exited with status \(loadRes.status)" : loadRes.output
                )
            }

            try self.syncWarmupAgent(model: updated.warmupModel, runNow: runWarmupNow)
        }
    }

    func uninstallService() async throws {
        try await runBackground {
            let fm = FileManager.default
            if fm.fileExists(atPath: Self.warmupPlistURL.path) {
                _ = Self.exec("/bin/launchctl", ["unload", "-w", Self.warmupPlistURL.path])
                try? fm.removeItem(at: Self.warmupPlistURL)
            }
            if fm.fileExists(atPath: Self.warmupScriptURL.path) {
                try? fm.removeItem(at: Self.warmupScriptURL)
            }
            if fm.fileExists(atPath: Self.servicePlistURL.path) {
                _ = Self.exec("/bin/launchctl", ["unload", "-w", Self.servicePlistURL.path])
                try? fm.removeItem(at: Self.servicePlistURL)
            }
        }
    }

    func updateWarmupModel(_ model: String?, runNow: Bool = false) async throws {
        var config = readConfig()
        config.warmupModel = model
        saveDefaults(config)

        if config.isInstalled {
            try await runBackground {
                try self.syncWarmupAgent(model: model, runNow: runNow)
            }
        }
    }

    private func syncWarmupAgent(model: String?, runNow: Bool) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.warmupPlistURL.path) {
            _ = Self.exec("/bin/launchctl", ["unload", "-w", Self.warmupPlistURL.path])
            try? fm.removeItem(at: Self.warmupPlistURL)
        }

        guard let model, !model.isEmpty else {
            try? fm.removeItem(at: Self.warmupScriptURL)
            return
        }

        try fm.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
        let script = """
        #!/usr/bin/env bash
        set -euo pipefail

        MODEL="${OLLAMA_WARMUP_MODEL:-}"
        API="http://127.0.0.1:11434"

        if [[ -z "$MODEL" ]]; then
          exit 0
        fi

        echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] Waiting for Ollama at $API..."
        for _ in $(seq 1 60); do
          if /usr/bin/curl -sf "$API/api/version" >/dev/null 2>&1; then
            break
          fi
          sleep 1
        done

        if ! /usr/bin/curl -sf "$API/api/version" >/dev/null 2>&1; then
          echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] Ollama did not respond within 60s."
          exit 1
        fi

        echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] Preloading $MODEL (keep_alive: -1)..."
        /usr/bin/curl -sf -X POST "$API/api/generate" \\
          -H "Content-Type: application/json" \\
          -d "{\\"model\\":\\"$MODEL\\",\\"keep_alive\\":-1}"
        echo ""
        echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] Warmup complete."
        """
        try script.write(to: Self.warmupScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.warmupScriptURL.path)

        let warmupPlist: [String: Any] = [
            "Label": Self.warmupLabel,
            "EnvironmentVariables": [
                "OLLAMA_WARMUP_MODEL": model,
            ],
            "ProgramArguments": [Self.warmupScriptURL.path],
            "RunAtLoad": runNow,
            "StandardOutPath": Self.warmupLogPath,
            "StandardErrorPath": Self.warmupLogPath,
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: warmupPlist,
            format: .xml,
            options: 0
        )
        try data.write(to: Self.warmupPlistURL, options: .atomic)
        _ = Self.exec("/bin/launchctl", ["load", "-w", Self.warmupPlistURL.path])
    }

    func controlOllama(_ action: String) async throws {
        try await runBackground {
            let fm = FileManager.default
            let executable: String
            let arguments: [String]

            if fm.fileExists(atPath: Self.servicePlistURL.path) {
                executable = "/bin/launchctl"
                let uid = getuid()
                switch action {
                case "start":
                    arguments = ["load", "-w", Self.servicePlistURL.path]
                case "stop":
                    arguments = ["unload", Self.servicePlistURL.path]
                case "restart":
                    arguments = ["kickstart", "-k", "gui/\(uid)/\(Self.serviceLabel)"]
                default:
                    throw ServiceError.commandFailed("Unknown action: \(action)")
                }
            } else {
                executable = Self.brewPath
                arguments = ["services", action, "ollama"]
            }

            let res = Self.exec(executable, arguments)
            if res.status != 0 {
                throw ServiceError.commandFailed(
                    res.output.isEmpty ? "\(executable) exited with status \(res.status)" : res.output
                )
            }
        }
    }

    private func runBackground(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try work()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func exec(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            process.waitUntilExit()
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (process.terminationStatus, (err + out).trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
