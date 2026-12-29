import Foundation

enum OllamaClientError: LocalizedError {
    case httpError(Int, String)

    var errorDescription: String? {
        switch self {
        case let .httpError(code, body):
            return "Ollama HTTP \(code): \(body)"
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
