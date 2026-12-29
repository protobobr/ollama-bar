import Foundation

struct OllamaVersionResponse: Decodable {
    let version: String
}

struct OllamaTagsResponse: Decodable {
    let models: [OllamaInstalledModel]
}

struct OllamaInstalledModel: Decodable, Equatable {
    let name: String
    let size: Int64
    let details: Details?

    struct Details: Decodable, Equatable {
        let parameterSize: String?
        let quantizationLevel: String?
        let runner: String?

        enum CodingKeys: String, CodingKey {
            case parameterSize = "parameter_size"
            case quantizationLevel = "quantization_level"
            case runner
        }
    }
}

struct OllamaPsResponse: Decodable {
    let models: [OllamaRunningModel]
}

struct OllamaRunningModel: Decodable, Equatable {
    let name: String
    let size: Int64
    let sizeVRAM: Int64?
    let contextLength: Int?
    let expiresAt: String?
    let runner: String?

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case sizeVRAM = "size_vram"
        case contextLength = "context_length"
        case expiresAt = "expires_at"
        case runner
    }

    var gpuPercent: Int {
        guard size > 0, let vram = sizeVRAM else { return 0 }
        return min(100, max(0, Int((Double(vram) / Double(size) * 100.0).rounded())))
    }
}

struct OllamaSnapshot: Equatable {
    var isRunning: Bool = false
    var version: String?
    var installedModels: [OllamaInstalledModel] = []
    var runningModels: [OllamaRunningModel] = []

    var totalLoadedBytes: Int64 {
        runningModels.reduce(0) { $0 + $1.size }
    }

    func runningModel(named name: String) -> OllamaRunningModel? {
        runningModels.first { $0.name == name }
    }
}

enum ByteFormat {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        return formatter.string(fromByteCount: bytes)
    }

    static func context(_ tokens: Int) -> String {
        if tokens >= 1_048_576 {
            return String(format: "%.0fM ctx", Double(tokens) / 1_048_576.0)
        } else if tokens >= 1024 {
            return "\(tokens / 1024)K ctx"
        }
        return "\(tokens) ctx"
    }

    static func relativeExpiry(_ isoString: String?) -> String? {
        guard let isoString, !isoString.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: isoString)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: isoString)
        }
        guard let expiry = date else { return nil }
        // Ollama uses year >= 2100 (or far future) for keep_alive: -1
        let remaining = expiry.timeIntervalSinceNow
        if remaining > 60 * 60 * 24 * 365 {
            return "pinned"
        }
        if remaining <= 0 {
            return "expiring"
        }
        let minutes = Int(ceil(remaining / 60.0))
        if minutes >= 60 {
            let hours = minutes / 60
            return "unloads in ~\(hours)h"
        }
        return "unloads in ~\(minutes)m"
    }
}
