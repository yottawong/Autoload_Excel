import Foundation

/// Minimal, low-overhead rolling file logger.
/// Automatically truncates when exceeding maxBytes so logs never grow unbounded.
final class Logger: @unchecked Sendable {
    static let shared = Logger()

    private let lock = NSLock()
    private let debugEnabled = ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_DEBUG"] == "1"
    private let maxBytes: UInt64 = 512 * 1024 // 512 KB cap
    private let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private init() {}

    func log(_ level: String, _ message: String) {
        let line = "[\(timestamp.format(Date()))] [\(level)] \(message)\n"
        let path = AppConfig.logFilePath

        lock.lock()
        defer { lock.unlock() }

        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        guard let handle = FileHandle(forWritingAtPath: path) else {
            guard !fm.fileExists(atPath: path) else { return }
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: data)
            return
        }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            if size > maxBytes, let reader = FileHandle(forReadingAtPath: path) {
                defer { try? reader.close() }
                let keep = 128 * 1024
                try reader.seek(toOffset: size - UInt64(keep))
                if var tail = try reader.read(upToCount: keep) {
                    tail.append(data)
                    try tail.write(to: URL(fileURLWithPath: path), options: .atomic)
                    return
                }
            }
            try handle.write(contentsOf: data)
        } catch {
            // Best-effort logging.
        }
    }

    func info(_ message: String) { log("INFO", message) }
    func warn(_ message: String) { log("WARN", message) }
    func error(_ message: String) { log("ERROR", message) }
    func debug(_ message: @autoclosure () -> String) {
        if debugEnabled {
            log("DEBUG", message())
        }
    }
}
