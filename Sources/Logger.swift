import Foundation

/// Minimal, low-overhead rolling file logger.
/// Automatically truncates when exceeding maxBytes so logs never grow unbounded.
final class Logger: @unchecked Sendable {
    static let shared = Logger()

    private let lock = NSLock()
    private let maxBytes: UInt64 = 512 * 1024 // 512 KB cap
    private let isoFormatter: ISO8601DateFormatter

    private init() {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = fmt
    }

    func log(_ level: String, _ message: String) {
        let line = "[\(isoFormatter.string(from: Date()))] [\(level)] \(message)\n"
        let path = AppConfig.logFilePath

        lock.lock()
        defer { lock.unlock() }

        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: data)
            return
        }

        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64,
           size > maxBytes {
            // Keep the last 128 KB when rotating so recent history stays readable
            if let existing = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                let keep = min(existing.count, 128 * 1024)
                let tail = existing.suffix(keep)
                var rotated = Data()
                rotated.append(tail)
                rotated.append(data)
                try? rotated.write(to: URL(fileURLWithPath: path), options: .atomic)
                return
            }
        }

        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                // Best-effort logging; never throw on log errors
            }
        }
    }

    func info(_ message: String) { log("INFO", message) }
    func warn(_ message: String) { log("WARN", message) }
    func error(_ message: String) { log("ERROR", message) }
    func debug(_ message: String) {
        if ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_DEBUG"] == "1" {
            log("DEBUG", message)
        }
    }
}
