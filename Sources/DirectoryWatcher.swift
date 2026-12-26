import Foundation
import CoreServices

/// Represents a normalized filesystem notification emitted by kernel FSEvents.
struct FSEventNotification: Sendable {
    let path: String
    let flags: FSEventStreamEventFlags

    var isRemoved: Bool { (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)) != 0 }
    var isRenamed: Bool { (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)) != 0 }
    var isModified: Bool { (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)) != 0 }
    var isCreated: Bool { (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)) != 0 }
    var isInodeMetaMod: Bool { (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod)) != 0 }
    var isMustScanSubDirs: Bool { (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0 }
}

/// Ultra-low-power kernel FSEvents directory watcher.
/// Watches parent directories of tracked Excel files so atomic rename/replace (e.g., openpyxl/pandas/safe-save)
/// and in-place truncates are BOTH caught reliably with 0% idle CPU usage.
final class DirectoryWatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let callback: @Sendable ([FSEventNotification]) -> Void
    private var stream: FSEventStreamRef?
    private var watchedDirectories: Set<String> = []
    private let lock = NSLock()

    init(
        queue: DispatchQueue = DispatchQueue(label: "com.autoload-excel.fsevents", qos: .utility),
        callback: @escaping @Sendable ([FSEventNotification]) -> Void
    ) {
        self.queue = queue
        self.callback = callback
    }

    deinit {
        stop()
    }

    /// Adding a workbook in an existing directory needs no rebuild or scan of other entries.
    func addDirectory(_ directory: String) {
        lock.lock()
        defer { lock.unlock() }
        guard watchedDirectories.insert(directory).inserted || stream == nil else { return }
        stopLocked()
        startLocked(paths: Array(watchedDirectories).sorted())
    }

    /// Updates the set of watched parent directories.
    /// Rebuilds the FSEvents stream ONLY if the directory set actually changed.
    func updateDirectories(_ directories: Set<String>) {
        lock.lock()
        defer { lock.unlock() }

        // Derived from canonical workbook paths, already resolved by realpath().
        if directories == watchedDirectories {
            return
        }

        stopLocked()
        watchedDirectories = directories

        guard !watchedDirectories.isEmpty else {
            Logger.shared.info("DirectoryWatcher: no directories left to watch; FSEvents stream stopped.")
            return
        }

        startLocked(paths: Array(watchedDirectories).sorted())
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
        watchedDirectories.removeAll()
    }

    private func stopLocked() {
        guard let existing = stream else { return }
        FSEventStreamStop(existing)
        FSEventStreamInvalidate(existing)
        FSEventStreamRelease(existing)
        stream = nil
    }

    private func startLocked(paths: [String]) {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let cfPaths = paths as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )

        let eventCallback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
            guard let info = clientCallBackInfo else { return }
            let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let pathStrings = cfArray as? [String] else { return }

            var batch: [FSEventNotification] = []
            batch.reserveCapacity(numEvents)
            for i in 0..<min(numEvents, pathStrings.count) {
                batch.append(FSEventNotification(path: pathStrings[i], flags: eventFlags[i]))
            }
            if !batch.isEmpty {
                watcher.callback(batch)
            }
        }

        guard let newStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            eventCallback,
            &context,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            AppConfig.fsEventsLatency,
            flags
        ) else {
            Logger.shared.error("DirectoryWatcher: failed to create FSEventStream for \(paths)")
            return
        }

        FSEventStreamSetDispatchQueue(newStream, queue)
        if FSEventStreamStart(newStream) {
            stream = newStream
            Logger.shared.info("DirectoryWatcher: FSEvents active on \(paths.count) dir(s): \(paths.joined(separator: ", "))")
        } else {
            FSEventStreamInvalidate(newStream)
            FSEventStreamRelease(newStream)
            Logger.shared.error("DirectoryWatcher: FSEventStreamStart failed")
        }
    }
}
