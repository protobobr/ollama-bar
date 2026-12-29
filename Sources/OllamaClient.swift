import Foundation

enum OllamaClientError: LocalizedError {
    case httpError(Int, String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case let .httpError(code, body):
            return "Ollama HTTP \(code): \(body)"
        case let .commandFailed(message):
            return message
        }
    }
}

final class OllamaClient: @unchecked Sendable {
    let baseURL = URL(string: "http://127.0.0.1:11434")!

    private let shortSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 3.0
        return URLSession(configuration: config)
    }()

    private let modelActionSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180.0
        config.timeoutIntervalForResource = 180.0
        return URLSession(configuration: config)
    }()

    static var brewPath: String {
        for path in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return "/opt/homebrew/bin/brew"
    }

    static var logPath: String {
        for path in ["/opt/homebrew/var/log/ollama.log", "/usr/local/var/log/ollama.log"] {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return "/opt/homebrew/var/log/ollama.log"
    }

    func fetchSnapshot() async -> OllamaSnapshot {
        do {
            let versionResp: OllamaVersionResponse = try await get("/api/version")
            async let tagsTask: OllamaTagsResponse = get("/api/tags")
            async let psTask: OllamaPsResponse = get("/api/ps")

            let tags = (try? await tagsTask)?.models ?? []
            let running = (try? await psTask)?.models ?? []

            return OllamaSnapshot(
                isRunning: true,
                version: versionResp.version,
                installedModels: tags.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
                runningModels: running.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            )
        } catch {
            return OllamaSnapshot(isRunning: false)
        }
    }

    func loadModel(_ name: String) async throws {
        // keep_alive: -1 keeps the model pinned in GPU memory until manually unloaded or Ollama stops.
        try await postGenerate(body: [
            "model": name,
            "keep_alive": -1,
        ])
    }

    func unloadModel(_ name: String) async throws {
        try await postGenerate(body: [
            "model": name,
            "keep_alive": 0,
        ])
    }

    func runBrewService(_ action: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: Self.brewPath)
                process.arguments = ["services", action, "ollama"]

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        let msg = (String(data: errData, encoding: .utf8) ?? "")
                            + (String(data: outData, encoding: .utf8) ?? "")
                        continuation.resume(throwing: OllamaClientError.commandFailed(
                            msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "brew services \(action) ollama exited with status \(process.terminationStatus)"
                                : msg.trimmingCharacters(in: .whitespacesAndNewlines)
                        ))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let url = baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await shortSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OllamaClientError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func postGenerate(body: [String: Any]) async throws {
        let url = baseURL.appendingPathComponent("api/generate")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await modelActionSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OllamaClientError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
    }
}
