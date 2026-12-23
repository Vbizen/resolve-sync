import Foundation

public struct ResolveDetectResponse: Codable, Sendable {
    public let ok: Bool
    public let connected: Bool?
    public let version: String?
    public let isStudio: Bool?
    public let projectName: String?
    public let currentTimeline: String?
    public let availableTimelines: [String]?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, connected, version, error
        case isStudio = "is_studio"
        case projectName = "project_name"
        case currentTimeline = "current_timeline"
        case availableTimelines = "available_timelines"
    }
}

public struct ResolvePullResponse: Codable, Sendable {
    public let ok: Bool
    public let projectName: String?
    public let timelineName: String?
    public let exportFormat: String?
    public let fcpxmlPath: String?
    public let bytes: Int?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, bytes, error
        case projectName = "project_name"
        case timelineName = "timeline_name"
        case exportFormat = "export_format"
        case fcpxmlPath = "fcpxml_path"
    }
}

public struct ResolvePushResponse: Codable, Sendable {
    public let ok: Bool
    public let projectName: String?
    public let timelineName: String?
    public let isNewTimeline: Bool?
    public let videoTracks: Int?
    public let audioTracks: Int?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, error
        case projectName = "project_name"
        case timelineName = "timeline_name"
        case isNewTimeline = "is_new_timeline"
        case videoTracks = "video_tracks"
        case audioTracks = "audio_tracks"
    }
}

public enum ResolveBridgeError: LocalizedError {
    case bridgeScriptMissing
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .bridgeScriptMissing:
            return "Bundled resolve_bridge.py script not found."
        case .executionFailed(let msg):
            return msg
        }
    }
}

/// Async Swift service invoking `scripts/resolve_bridge.py` via DaVinci Resolve Studio's
/// embedded ResolvePython (preferred on Resolve 21.1+) or system `python3`.
public final class ResolveBridgeService: Sendable {
    private let scriptURL: URL?

    public init(scriptURL: URL? = nil) {
        if let custom = scriptURL {
            self.scriptURL = custom
        } else if let bundled = Bundle.main.url(forResource: "resolve_bridge", withExtension: "py") {
            self.scriptURL = bundled
        } else {
            let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("scripts/resolve_bridge.py")
            self.scriptURL = FileManager.default.fileExists(atPath: devPath.path) ? devPath : nil
        }
    }

    public func detect() async throws -> ResolveDetectResponse {
        try await runBridge(arguments: ["detect"], as: ResolveDetectResponse.self)
    }

    public func pullTimeline(to outURL: URL, timelineName: String? = nil) async throws -> ResolvePullResponse {
        var args = ["pull", "--out", outURL.path]
        if let name = timelineName, !name.isEmpty {
            args.append(contentsOf: ["--timeline", name])
        }
        return try await runBridge(arguments: args, as: ResolvePullResponse.self)
    }

    public func pushTimeline(
        fcpxmlURL: URL,
        timelineName: String,
        sourceDirs: [URL] = []
    ) async throws -> ResolvePushResponse {
        var args = ["push", "--fcpxml", fcpxmlURL.path, "--name", timelineName]
        for dir in sourceDirs {
            args.append(contentsOf: ["--source-dir", dir.path])
        }
        return try await runBridge(arguments: args, as: ResolvePushResponse.self)
    }

    private func runBridge<T: Decodable>(arguments: [String], as type: T.Type) async throws -> T {
        guard let script = scriptURL else {
            throw ResolveBridgeError.bridgeScriptMissing
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                let resolvePython = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolvePython"
                if FileManager.default.isExecutableFile(atPath: resolvePython) {
                    proc.executableURL = URL(fileURLWithPath: resolvePython)
                    proc.arguments = [script.path] + arguments
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    proc.arguments = ["python3", script.path] + arguments
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                    proc.waitUntilExit()

                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                    if let decoded = try? JSONDecoder().decode(T.self, from: outData) {
                        continuation.resume(returning: decoded)
                        return
                    }

                    let stderrStr = String(data: errData, encoding: .utf8) ?? ""
                    let stdoutStr = String(data: outData, encoding: .utf8) ?? ""
                    continuation.resume(
                        throwing: ResolveBridgeError.executionFailed(
                            "Resolve bridge failed (exit \(proc.terminationStatus)): \(stderrStr) \(stdoutStr)"
                        )
                    )
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
