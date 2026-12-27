import Foundation

public struct AafExportSummary: Codable, Sendable {
    public let outPath: String
    public let timelineName: String
    public let tracks: Int
    public let clips: Int
    public let bytes: Int

    enum CodingKeys: String, CodingKey {
        case tracks, clips, bytes
        case outPath = "out_path"
        case timelineName = "timeline_name"
    }
}

public enum AafExportServiceError: LocalizedError {
    case exporterScriptMissing
    case importerScriptMissing
    case pythonNotFound
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .exporterScriptMissing:
            return "Bundled aaf_exporter.py script was not found inside ResolveSync.app."
        case .importerScriptMissing:
            return "Bundled aaf_importer.py script was not found inside ResolveSync.app."
        case .pythonNotFound:
            return "No Python 3 runtime found for AAF support. Install DaVinci Resolve or run 'xcode-select --install'."
        case .executionFailed(let message):
            return message
        }
    }
}

/// Reads and writes real SMPTE ST 377-1 binary linked-media `.aaf` files using the
/// bundled pure-Python `pyaaf2` scripts (`aaf_importer.py`, `aaf_exporter.py`, `aaf_vendor/`).
public final class AafExportService: Sendable {
    private let exporterScriptURL: URL?
    private let importerScriptURL: URL?

    public init(scriptURL: URL? = nil, importerURL: URL? = nil) {
        if let custom = scriptURL {
            self.exporterScriptURL = custom
        } else if let bundled = Bundle.main.url(forResource: "aaf_exporter", withExtension: "py") {
            self.exporterScriptURL = bundled
        } else {
            let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("scripts/aaf_exporter.py")
            self.exporterScriptURL = FileManager.default.fileExists(atPath: devPath.path) ? devPath : nil
        }

        if let customImp = importerURL {
            self.importerScriptURL = customImp
        } else if let bundledImp = Bundle.main.url(forResource: "aaf_importer", withExtension: "py") {
            self.importerScriptURL = bundledImp
        } else {
            let devImp = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("scripts/aaf_importer.py")
            self.importerScriptURL = FileManager.default.fileExists(atPath: devImp.path) ? devImp : nil
        }
    }

    public var isAvailable: Bool {
        exporterScriptURL != nil && Self.resolvePythonExecutable() != nil
    }

    /// Reads a binary `.aaf` timeline file and returns an `AafExportPlan` JSON string
    /// ready for `SyncSession.importAafJson(aafPlanJson:cacheDir:)`.
    public func importAafPlanJson(from aafURL: URL) throws -> String {
        guard let script = importerScriptURL else {
            throw AafExportServiceError.importerScriptMissing
        }
        guard let pythonPath = Self.resolvePythonExecutable() else {
            throw AafExportServiceError.pythonNotFound
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [script.path, "--in", aafURL.path]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        proc.waitUntilExit()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        if proc.terminationStatus == 0,
           let jsonStr = String(data: outData, encoding: .utf8),
           !jsonStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return jsonStr
        }

        let stderrText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        throw AafExportServiceError.executionFailed(
            "AAF import failed (exit \(proc.terminationStatus)): \(stderrText.isEmpty ? "unknown error" : stderrText)"
        )
    }

    /// Synchronously converts a ResolveSync AAF plan JSON file into a binary `.aaf` file.
    /// Safe to call from a background queue or MainActor (completes in ~50–250 ms).
    public func exportLinkedAaf(fromPlanFile planURL: URL, to outURL: URL) throws -> AafExportSummary {
        guard let script = exporterScriptURL else {
            throw AafExportServiceError.exporterScriptMissing
        }
        guard let pythonPath = Self.resolvePythonExecutable() else {
            throw AafExportServiceError.pythonNotFound
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [
            script.path,
            "--plan", planURL.path,
            "--out", outURL.path,
            "--json",
        ]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        proc.waitUntilExit()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        if proc.terminationStatus == 0,
           let summary = try? JSONDecoder().decode(AafExportSummary.self, from: outData)
        {
            return summary
        }

        let stderrText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdoutText = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let details = [stderrText, stdoutText].filter { !$0.isEmpty }.joined(separator: " ")
        throw AafExportServiceError.executionFailed(
            "AAF export failed (exit \(proc.terminationStatus)): \(details.isEmpty ? "unknown error" : details)"
        )
    }

    private static func resolvePythonExecutable() -> String? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolvePython",
            "/usr/bin/python3",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
