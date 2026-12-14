import Foundation

/// Shared constants, configuration, and IPC protocol types for AutoLoad Excel.
enum AppConfig {
    static let appName = "AutoLoad Excel"
    static let bundleIdentifier = "com.autoload-excel.agent"

    static let supportedExtensions: Set<String> = [
        "xlsx", "xlsm", "xls", "xlsb", "xltx", "xltm", "csv", "tsv", "ods"
    ]

    static let zipBasedExtensions: Set<String> = [
        "xlsx", "xlsm", "xlsb", "xltx", "xltm", "ods"
    ]

    /// Base runtime directory inside user's temporary or caches folder.
    /// Uses ~/Library/Caches/com.autoload-excel if writable, otherwise /tmp/autoload-excel-<uid>.
    static var runtimeDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_RUNTIME_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let fm = FileManager.default
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent(bundleIdentifier, isDirectory: true)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                // Fall back to /tmp (e.g., under restricted environments)
            }
        }
        let uid = getuid()
        let fallback = URL(fileURLWithPath: "/tmp/autoload-excel-\(uid)", isDirectory: true)
        try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    static var socketPath: String {
        let candidate = runtimeDirectory.appendingPathComponent("daemon.sock").path
        // macOS sockaddr_un.sun_path max length is 104 bytes (including NUL terminator).
        if candidate.utf8.count <= 95 {
            return candidate
        }
        return "/tmp/autoload-excel-\(getuid()).sock"
    }

    static var pidFilePath: String {
        runtimeDirectory.appendingPathComponent("daemon.pid").path
    }

    static var logFilePath: String {
        if let override = ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_LOG_PATH"], !override.isEmpty {
            return override
        }
        let fm = FileManager.default
        if let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let logsDir = library.appendingPathComponent("Logs", isDirectory: true)
            if (try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)) != nil {
                let candidate = logsDir.appendingPathComponent("AutoLoadExcel.log").path
                if fm.isWritableFile(atPath: logsDir.path) {
                    return candidate
                }
            }
        }
        return runtimeDirectory.appendingPathComponent("AutoLoadExcel.log").path
    }

    /// Default debounce after filesystem write bursts settle (seconds).
    static var debounceSeconds: TimeInterval {
        if let s = ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_DEBOUNCE_MS"],
           let ms = Double(s), ms >= 50, ms <= 10_000 {
            return ms / 1000.0
        }
        return 0.45
    }

    /// Kernel FSEvents coalescing latency (seconds). Reduces wakeups and battery drain.
    static var fsEventsLatency: CFTimeInterval {
        if let s = ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_FS_LATENCY_MS"],
           let ms = Double(s), ms >= 20, ms <= 5_000 {
            return ms / 1000.0
        }
        return 0.15
    }

    /// Fallback check interval (seconds) ONLY for files that do not emit Excel ~$ lock files (e.g. CSV).
    /// Runs with wide timer leeway so macOS coalesces wakeups for near-zero energy impact.
    static var locklessSweepInterval: TimeInterval {
        if let s = ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_SWEEP_SECONDS"],
           let sec = Double(s), sec >= 5, sec <= 3600 {
            return sec
        }
        return 300.0 // 5 minutes
    }

    static var isDryRun: Bool {
        ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_DRY_RUN"] == "1"
    }

    static func canonicalPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        // Use POSIX realpath() so /tmp -> /private/tmp and /var -> /private/var match kernel FSEvents paths exactly!
        if let resolved = realpath(expanded, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let parentPath = url.deletingLastPathComponent().path
        if let resolvedParent = realpath(parentPath, nil) {
            defer { free(resolvedParent) }
            let parentStr = String(cString: resolvedParent)
            return URL(fileURLWithPath: parentStr, isDirectory: true)
                .appendingPathComponent(url.lastPathComponent).path
        }
        return url.resolvingSymlinksInPath().path
    }

    static func isSupportedExcelFile(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    /// Candidate Microsoft Excel lock filenames for a workbook.
    /// Office uses `~$<name>` for short names, and can replace the first 1-2 characters with `~$` for longer stems.
    static func excelLockFilenameCandidates(for filePath: String) -> [String] {
        let name = URL(fileURLWithPath: filePath).lastPathComponent
        var candidates = ["~$\(name)"]
        if name.count > 6 {
            candidates.append("~$" + String(name.dropFirst(2)))
            candidates.append("~$" + String(name.dropFirst(1)))
        }
        return candidates
    }

    static func matchesExcelLockFilename(_ eventFilename: String, for filePath: String) -> Bool {
        guard eventFilename.hasPrefix("~$") else { return false }
        return excelLockFilenameCandidates(for: filePath).contains(eventFilename)
    }
}

// MARK: - File Fingerprint

struct FileFingerprint: Codable, Equatable, Sendable {
    let size: UInt64
    let mtimeNanoseconds: Int64
    let inode: UInt64
    let sha256: String?

    func quickMatches(_ other: FileFingerprint) -> Bool {
        size == other.size && mtimeNanoseconds == other.mtimeNanoseconds && inode == other.inode
    }
}

// MARK: - IPC Protocol

enum IPCAction: String, Codable, Sendable {
    case open
    case watchOnly
    case unwatch
    case list
    case status
    case stop
    case ping
}

struct IPCRequest: Codable, Sendable {
    let action: IPCAction
    let paths: [String]
    let readOnly: Bool

    init(action: IPCAction, paths: [String] = [], readOnly: Bool = false) {
        self.action = action
        self.paths = paths
        self.readOnly = readOnly
    }
}

struct WatchedFileStatus: Codable, Sendable {
    let path: String
    let reloadCount: Int
    let lastReloadISO: String?
    let hasLockFileObserved: Bool
    let pausedDueToUnsaved: Bool
    let readOnly: Bool
}

struct IPCResponse: Codable, Sendable {
    let ok: Bool
    let message: String
    let pid: Int32?
    let watchedFiles: [WatchedFileStatus]?
    let memoryMB: Double?

    init(
        ok: Bool,
        message: String,
        pid: Int32? = nil,
        watchedFiles: [WatchedFileStatus]? = nil,
        memoryMB: Double? = nil
    ) {
        self.ok = ok
        self.message = message
        self.pid = pid
        self.watchedFiles = watchedFiles
        self.memoryMB = memoryMB
    }
}

// MARK: - Excel Workbook View State

struct WorkbookViewState: Sendable {
    let sheetName: String?
    let cellAddress: String?
    let scrollRow: Int?
    let scrollColumn: Int?
    let bounds: [Int]? // [left, top, right, bottom]
    let zoom: Int?
    let miniaturized: Bool
    let wasActiveWorkbook: Bool
}

enum PrepareReloadResult: Sendable {
    case closedAndCaptured(WorkbookViewState)
    case notOpenInExcel
    case skippedUnsavedChanges
    case excelNotRunning
    case busyOrError(String)
}
