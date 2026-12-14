import Foundation
import AppKit

/// Central event-driven coordinator for AutoLoad Excel.
/// Maintains watched files, FSEvents stream, write-stability debouncing, zero-polling close detection,
/// and automatic self-termination when no watched workbooks remain.
final class DaemonController: @unchecked Sendable {
    private final class WatchedEntry {
        let canonicalPath: String
        let parentDirectory: String
        let filename: String
        var observedLockFilePath: String?
        let readOnly: Bool

        var lastLoadedFingerprint: FileFingerprint?
        var lastSkippedUnsavedHash: String?
        var reloadCount: Int = 0
        var lastReloadDate: Date?
        var hasLockFileObserved: Bool { observedLockFilePath != nil }
        var isReloading: Bool = false
        var ignoreEventsUntil: Date = .distantPast
        var retryAttempt: Int = 0
        var pendingDebounce: DispatchWorkItem?
        var pendingCloseCheck: DispatchWorkItem?
        var activePowerToken: NSObjectProtocol?

        init(canonicalPath: String, readOnly: Bool) {
            self.canonicalPath = canonicalPath
            let url = URL(fileURLWithPath: canonicalPath)
            self.parentDirectory = url.deletingLastPathComponent().path
            self.filename = url.lastPathComponent
            self.readOnly = readOnly
            self.observedLockFilePath = Self.detectExistingLockFile(parentDir: self.parentDirectory, canonicalPath: canonicalPath)
        }

        static func detectExistingLockFile(parentDir: String, canonicalPath: String) -> String? {
            let parentURL = URL(fileURLWithPath: parentDir, isDirectory: true)
            for candidate in AppConfig.excelLockFilenameCandidates(for: canonicalPath) {
                let p = parentURL.appendingPathComponent(candidate).path
                if FileManager.default.fileExists(atPath: p) {
                    return p
                }
            }
            return nil
        }

        func currentLockFileExists() -> Bool {
            if let existing = observedLockFilePath, FileManager.default.fileExists(atPath: existing) {
                return true
            }
            if let detected = Self.detectExistingLockFile(parentDir: parentDirectory, canonicalPath: canonicalPath) {
                observedLockFilePath = detected
                return true
            }
            return false
        }

        func beginShortReloadActivity() {
            guard activePowerToken == nil else { return }
            // Allows full macOS system idle sleep, only prevents App Nap from deferring the 450ms debounce timer.
            activePowerToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Reloading modified Excel workbook"
            )
        }

        func endShortReloadActivity() {
            if let token = activePowerToken {
                ProcessInfo.processInfo.endActivity(token)
                activePowerToken = nil
            }
        }

        func cancelPendingWork() {
            pendingDebounce?.cancel()
            pendingDebounce = nil
            pendingCloseCheck?.cancel()
            pendingCloseCheck = nil
            endShortReloadActivity()
        }
    }

    private let stateQueue = DispatchQueue(label: "com.autoload-excel.state", qos: .utility)
    private let excelBridge = ExcelBridge()
    private var directoryWatcher: DirectoryWatcher?
    private var ipcServer: IPCServer?

    private var entries: [String: WatchedEntry] = [:] // key: canonicalPath
    private var lastExcelSafeSaveByFile: [String: Date] = [:] // key: canonicalPath
    private var locklessSweepTimer: DispatchSourceTimer?
    private var idleStartupTimer: DispatchSourceTimer?
    private var workspaceObserver: NSObjectProtocol?
    private var isShuttingDown = false

    private let isoFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()

    func start() throws {
        directoryWatcher = DirectoryWatcher { [weak self] events in
            self?.handleFSEvents(events)
        }

        let server = IPCServer { [weak self] req in
            guard let self else {
                return IPCResponse(ok: false, message: "Daemon shutting down")
            }
            return self.handleIPCRequest(req)
        }
        try server.start()
        self.ipcServer = server

        // Pure event-driven detection when Microsoft Excel quits (0% CPU)
        if !AppConfig.isDryRun {
            workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    return
                }
                if app.bundleIdentifier == ExcelBridge.excelBundleID {
                    Logger.shared.info("Microsoft Excel terminated; releasing all watches and exiting cleanly.")
                    self?.shutdown(reason: "Excel quit")
                }
            }
        }

        // Guard against orphan startup: if no watch command arrives within 20s, exit cleanly
        armIdleStartupTimer()
        Logger.shared.info("AutoLoad Excel daemon started (pid=\(getpid()), dryRun=\(AppConfig.isDryRun)).")
    }

    func shutdown(reason: String) {
        stateQueue.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            self.isShuttingDown = true
            Logger.shared.info("Shutting down daemon (reason: \(reason)).")

            self.idleStartupTimer?.cancel()
            self.idleStartupTimer = nil
            self.locklessSweepTimer?.cancel()
            self.locklessSweepTimer = nil

            for entry in self.entries.values {
                entry.cancelPendingWork()
            }
            self.entries.removeAll()
            self.directoryWatcher?.stop()
            self.ipcServer?.stop()

            if let obs = self.workspaceObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(obs)
                self.workspaceObserver = nil
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NSApp.terminate(nil)
                exit(0)
            }
        }
    }

    /// Directly opens and watches files delivered via Finder "Open With" (`application(_:open:)`).
    func handleOpenURLsFromFinder(_ urls: [URL]) {
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let resp = self.handleOpenOrWatch(paths: paths, openInExcel: true, readOnly: false)
            Logger.shared.info("Finder Open With handled \(paths.count) file(s): \(resp.message)")
        }
    }

    // MARK: - IPC Handling

    private func handleIPCRequest(_ req: IPCRequest) -> IPCResponse {
        switch req.action {
        case .ping:
            return IPCResponse(
                ok: true,
                message: "pong",
                pid: getpid(),
                memoryMB: FileStability.currentMemoryMB()
            )

        case .status, .list:
            return stateQueue.sync {
                IPCResponse(
                    ok: true,
                    message: "Watching \(entries.count) file(s)",
                    pid: getpid(),
                    watchedFiles: currentStatusesLocked(),
                    memoryMB: FileStability.currentMemoryMB()
                )
            }

        case .stop:
            let count = stateQueue.sync { entries.count }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.shutdown(reason: "CLI stop command")
            }
            return IPCResponse(ok: true, message: "Stopping daemon (was watching \(count) file(s))", pid: getpid())

        case .unwatch:
            return stateQueue.sync {
                var removed = 0
                for rawPath in req.paths {
                    let canon = AppConfig.canonicalPath(rawPath)
                    if let entry = entries.removeValue(forKey: canon) {
                        entry.cancelPendingWork()
                        removed += 1
                        Logger.shared.info("Unwatched: \(canon)")
                    }
                }
                refreshWatchersLocked()
                let remaining = entries.count
                if remaining == 0 {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.1) { [weak self] in
                        self?.shutdown(reason: "All files unwatched")
                    }
                }
                return IPCResponse(
                    ok: true,
                    message: "Unwatched \(removed) file(s); \(remaining) remaining",
                    pid: getpid(),
                    watchedFiles: currentStatusesLocked()
                )
            }

        case .open, .watchOnly:
            return handleOpenOrWatch(paths: req.paths, openInExcel: req.action == .open, readOnly: req.readOnly)
        }
    }

    private func handleOpenOrWatch(paths: [String], openInExcel: Bool, readOnly: Bool) -> IPCResponse {
        var added: [String] = []
        var skipped: [String] = []
        var errors: [String] = []

        for rawPath in paths {
            let canon = AppConfig.canonicalPath(rawPath)
            guard FileManager.default.fileExists(atPath: canon) else {
                skipped.append("\(rawPath) (文件不存在)")
                continue
            }
            guard AppConfig.isSupportedExcelFile(canon) else {
                skipped.append("\(URL(fileURLWithPath: canon).lastPathComponent) (非支持表格格式)")
                continue
            }

            if openInExcel {
                switch excelBridge.openWorkbookInitially(path: canon, readOnly: readOnly) {
                case .success:
                    break
                case .failure(let err):
                    errors.append("\(URL(fileURLWithPath: canon).lastPathComponent): \(err.localizedDescription)")
                    continue
                }
            }

            let fp = FileStability.fingerprint(path: canon)
            stateQueue.sync {
                idleStartupTimer?.cancel()
                idleStartupTimer = nil

                if let existing = entries[canon] {
                    existing.lastLoadedFingerprint = fp ?? existing.lastLoadedFingerprint
                    existing.lastSkippedUnsavedHash = nil
                    existing.ignoreEventsUntil = Date().addingTimeInterval(1.5)
                    Logger.shared.info("Refreshed watch on already-tracked file: \(canon)")
                } else {
                    let entry = WatchedEntry(canonicalPath: canon, readOnly: readOnly)
                    entry.lastLoadedFingerprint = fp
                    entry.ignoreEventsUntil = Date().addingTimeInterval(2.0)
                    entries[canon] = entry
                    Logger.shared.info("Started watching: \(canon) (lockObserved=\(entry.hasLockFileObserved))")
                }
                refreshWatchersLocked()
                // Re-probe lock file after Excel finishes initial open (closes startup race window)
                let canonCopy = canon
                stateQueue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    guard let self, let e = self.entries[canonCopy] else { return }
                    if !e.hasLockFileObserved && e.currentLockFileExists() {
                        Logger.shared.debug("Observed Excel lock file after open for \(e.filename)")
                        self.updateLocklessSweepTimerLocked()
                    }
                }
            }
            added.append(canon)
        }

        let statuses = stateQueue.sync { currentStatusesLocked() }
        if statuses.isEmpty {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.shutdown(reason: "No valid files added")
            }
        }

        var parts: [String] = []
        if !added.isEmpty { parts.append("正在自动监听 \(added.count) 个表格") }
        if !skipped.isEmpty { parts.append("已忽略: \(skipped.joined(separator: ", "))") }
        if !errors.isEmpty { parts.append("错误: \(errors.joined(separator: "; "))") }

        let ok = !added.isEmpty || errors.isEmpty
        return IPCResponse(
            ok: ok,
            message: parts.isEmpty ? "未传入表格文件" : parts.joined(separator: " | "),
            pid: getpid(),
            watchedFiles: statuses,
            memoryMB: FileStability.currentMemoryMB()
        )
    }

    // MARK: - FSEvents Handling

    private func handleFSEvents(_ events: [FSEventNotification]) {
        stateQueue.async { [weak self] in
            guard let self, !self.isShuttingDown, !self.entries.isEmpty else { return }

            let now = Date()
            var candidateReloadPaths = Set<String>()
            var lockRemovedPaths = Set<String>()

            for event in events {
                let evPath = event.path
                let evURL = URL(fileURLWithPath: evPath)
                let evName = evURL.lastPathComponent
                let evDir = evURL.deletingLastPathComponent().path

                // 1. Detect Microsoft Excel's own macOS sandbox safe-save sibling (e.g. "report.xlsx.sb-a1b2c3d4-xyz")
                //    so pressing Cmd+S in Excel does NOT trigger an unnecessary self-reload.
                for (canon, entry) in self.entries where entry.parentDirectory == evDir {
                    if evName.hasPrefix(entry.filename + ".sb-") {
                        self.lastExcelSafeSaveByFile[canon] = now
                        Logger.shared.debug("Detected Excel safe-save artifact for \(entry.filename): \(evName)")
                    }
                }

                // 2. Direct target file match (or directory rescan requested by kernel)
                if event.isMustScanSubDirs {
                    for (canon, entry) in self.entries {
                        if entry.parentDirectory == evPath || canon.hasPrefix(evPath + "/") {
                            candidateReloadPaths.insert(canon)
                        }
                    }
                    continue
                }

                if self.entries[evPath] != nil {
                    candidateReloadPaths.insert(evPath)
                    continue
                }

                // 3. Excel lock-file (~$filename) lifecycle tracking for zero-polling close detection
                if evName.hasPrefix("~$") {
                    for (canon, entry) in self.entries where entry.parentDirectory == evDir {
                        let matchesLock =
                            (entry.observedLockFilePath == evPath) ||
                            AppConfig.matchesExcelLockFilename(evName, for: canon)
                        guard matchesLock else { continue }

                        if FileManager.default.fileExists(atPath: evPath) {
                            let wasObserved = entry.hasLockFileObserved
                            entry.observedLockFilePath = evPath
                            if !wasObserved {
                                Logger.shared.debug("Observed Excel lock file for \(entry.filename): \(evName)")
                                self.updateLocklessSweepTimerLocked()
                            }
                            // Cancel any pending close check if lock file reappeared
                            entry.pendingCloseCheck?.cancel()
                            entry.pendingCloseCheck = nil
                        } else if event.isRemoved || event.isRenamed {
                            lockRemovedPaths.insert(canon)
                        }
                    }
                }
            }

            // Trigger debounced reload evaluation for modified targets
            for canon in candidateReloadPaths {
                guard let entry = self.entries[canon] else { continue }
                if entry.isReloading || now < entry.ignoreEventsUntil {
                    continue
                }
                self.scheduleReloadCheckLocked(for: entry, delay: AppConfig.debounceSeconds)
            }

            // Trigger zero-polling close check when Excel deletes ~$filename lock file
            for canon in lockRemovedPaths {
                guard let entry = self.entries[canon] else { continue }
                if entry.isReloading || now < entry.ignoreEventsUntil {
                    continue
                }
                self.scheduleLockCloseCheckLocked(for: entry)
            }
        }
    }

    private func scheduleReloadCheckLocked(for entry: WatchedEntry, delay: TimeInterval) {
        entry.pendingDebounce?.cancel()
        entry.beginShortReloadActivity()

        let path = entry.canonicalPath
        let work = DispatchWorkItem { [weak self] in
            self?.evaluateAndReload(canonicalPath: path)
        }
        entry.pendingDebounce = work
        stateQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleLockCloseCheckLocked(for entry: WatchedEntry) {
        entry.pendingCloseCheck?.cancel()
        let path = entry.canonicalPath
        let work = DispatchWorkItem { [weak self] in
            self?.verifyClosedAfterLockRemoval(canonicalPath: path)
        }
        entry.pendingCloseCheck = work
        // Wait 1.5s in case Excel temporarily toggled the lock file during save
        stateQueue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: - Reload Evaluation & Execution

    private func evaluateAndReload(canonicalPath: String) {
        guard let entry = entries[canonicalPath], !isShuttingDown else { return }
        entry.pendingDebounce = nil

        // 1. Check file exists and stat()
        guard let st = FileStability.quickStat(path: canonicalPath) else {
            // File might be mid atomic-rename (briefly missing between unlink and rename)
            retryOrGiveUpLocked(entry: entry, reason: "file temporarily missing during atomic replace")
            return
        }

        // 2. Fast-path skip if (size, mtime_ns, inode) is identical to last loaded state (zero disk read!)
        if let prev = entry.lastLoadedFingerprint,
           prev.size == st.size,
           prev.mtimeNanoseconds == st.mtimeNanoseconds,
           prev.inode == st.inode {
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
            return
        }

        // 3. Structural completeness check (ZIP EOCD for .xlsx/.xlsm/.xlsb/.ods, OLE2 for .xls)
        if !FileStability.isStructurallyComplete(path: canonicalPath) {
            retryOrGiveUpLocked(entry: entry, reason: "file write incomplete (ZIP EOCD / header not ready)")
            return
        }

        // 4. Re-stat quiescence check (ensures non-ZIP files like CSV aren't still actively growing)
        let ext = URL(fileURLWithPath: canonicalPath).pathExtension.lowercased()
        if !AppConfig.zipBasedExtensions.contains(ext) {
            usleep(120_000) // 120ms quiescence check for streaming CSV/XLS writes
            if let st2 = FileStability.quickStat(path: canonicalPath), st2 != st {
                retryOrGiveUpLocked(entry: entry, reason: "file still growing")
                return
            }
        }

        // 5. Compute streaming SHA-256 to deduplicate metadata-only touches or identical rewrites
        guard let newHash = FileStability.sha256(path: canonicalPath) else {
            retryOrGiveUpLocked(entry: entry, reason: "unable to hash file")
            return
        }

        let newFingerprint = FileFingerprint(
            size: st.size,
            mtimeNanoseconds: st.mtimeNanoseconds,
            inode: st.inode,
            sha256: newHash
        )

        if let prevHash = entry.lastLoadedFingerprint?.sha256, prevHash == newHash {
            entry.lastLoadedFingerprint = newFingerprint
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
            Logger.shared.debug("Skipping reload for \(entry.filename): content SHA-256 unchanged.")
            return
        }

        // 6. Filter out Microsoft Excel's own Cmd+S safe-save
        if let safeSaveTime = lastExcelSafeSaveByFile[canonicalPath],
           Date().timeIntervalSince(safeSaveTime) < 3.0 {
            entry.lastLoadedFingerprint = newFingerprint
            entry.lastSkippedUnsavedHash = nil
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
            Logger.shared.info("Ignored self-save from Microsoft Excel for \(entry.filename); updated baseline fingerprint.")
            return
        }

        // 7. Execute reload on a background queue so FSEvents / IPC stay responsive
        // Note: do NOT reset retryAttempt here — only reset on confirmed success so failures back off cleanly!
        entry.isReloading = true
        let filename = entry.filename

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            Logger.shared.info("Reloading modified workbook: \(filename) (size=\(st.size) bytes)")
            let result = self.excelBridge.reloadWorkbook(path: canonicalPath)

            self.stateQueue.async {
                guard let currentEntry = self.entries[canonicalPath] else { return }
                currentEntry.isReloading = false
                currentEntry.endShortReloadActivity()

                switch result {
                case .closedAndCaptured(let state):
                    currentEntry.lastLoadedFingerprint = newFingerprint
                    currentEntry.lastSkippedUnsavedHash = nil
                    currentEntry.retryAttempt = 0
                    currentEntry.reloadCount += 1
                    currentEntry.lastReloadDate = Date()
                    currentEntry.ignoreEventsUntil = Date().addingTimeInterval(1.5)
                    if currentEntry.currentLockFileExists() {
                        self.updateLocklessSweepTimerLocked()
                    }
                    Logger.shared.info(
                        "Reload #\(currentEntry.reloadCount) complete for \(filename) " +
                        "(sheet=\(state.sheetName ?? "-"), cell=\(state.cellAddress ?? "-"))"
                    )

                case .skippedUnsavedChanges:
                    currentEntry.retryAttempt = 0
                    if currentEntry.lastSkippedUnsavedHash != newHash {
                        currentEntry.lastSkippedUnsavedHash = newHash
                        Logger.shared.warn("Skipped reload for \(filename): workbook has unsaved edits in Excel.")
                        self.excelBridge.sendNotification(
                            title: "AutoLoad Excel 已暂停本次刷新",
                            message: "《\(filename)》被外部更新，但 Excel 中有未保存修改；保存或放弃更改后将恢复自动刷新。"
                        )
                    }

                case .notOpenInExcel:
                    Logger.shared.info("Workbook \(filename) is no longer open in Excel; removing watch.")
                    self.removeEntryAndMaybeExitLocked(canonicalPath: canonicalPath)

                case .excelNotRunning:
                    Logger.shared.info("Microsoft Excel is not running; shutting down daemon.")
                    self.shutdown(reason: "Excel not running")

                case .busyOrError(let msg):
                    Logger.shared.warn("Excel busy/error while reloading \(filename): \(msg)")
                    self.retryOrGiveUpLocked(entry: currentEntry, reason: "Excel busy: \(msg)")
                }
            }
        }
    }

    private func retryOrGiveUpLocked(entry: WatchedEntry, reason: String) {
        let backoffSeconds: [TimeInterval] = [0.25, 0.5, 1.0, 2.0, 3.0]
        if entry.retryAttempt < backoffSeconds.count {
            let delay = backoffSeconds[entry.retryAttempt]
            entry.retryAttempt += 1
            Logger.shared.debug("Deferring reload for \(entry.filename) (\(reason)); retry #\(entry.retryAttempt) in \(delay)s")
            scheduleReloadCheckLocked(for: entry, delay: delay)
        } else {
            Logger.shared.warn("Gave up reloading \(entry.filename) after \(backoffSeconds.count) retries (\(reason)). Will retry on next change.")
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
        }
    }

    // MARK: - Zero-Polling Close Verification & Lockless Sweep

    private func verifyClosedAfterLockRemoval(canonicalPath: String) {
        guard let entry = entries[canonicalPath], !isShuttingDown else { return }
        entry.pendingCloseCheck = nil

        // If lock file reappeared, workbook is still open
        if entry.currentLockFileExists() {
            return
        }
        if entry.isReloading || Date() < entry.ignoreEventsUntil {
            return
        }

        let filename = entry.filename
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let isOpen = self.excelBridge.isWorkbookOpen(path: canonicalPath)
            self.stateQueue.async {
                guard !self.isShuttingDown else { return }
                if isOpen == false {
                    Logger.shared.info("Lock file removed and Excel confirmed \(filename) is closed; stopping watch.")
                    self.removeEntryAndMaybeExitLocked(canonicalPath: canonicalPath)
                }
            }
        }
    }

    private func removeEntryAndMaybeExitLocked(canonicalPath: String) {
        if let removed = entries.removeValue(forKey: canonicalPath) {
            removed.cancelPendingWork()
        }
        refreshWatchersLocked()
        if entries.isEmpty {
            shutdown(reason: "All watched Excel workbooks closed")
        }
    }

    private func refreshWatchersLocked() {
        let dirs = Set(entries.values.map(\.parentDirectory))
        directoryWatcher?.updateDirectories(dirs)
        updateLocklessSweepTimerLocked()
    }

    /// Arms a coarse, timer-coalesced fallback sweep ONLY if there are watched files without an observed ~$ lock file
    /// (such as .csv files). For standard .xlsx/.xlsm workbooks, NO periodic timer runs at all (0 wakeups/hour).
    private func updateLocklessSweepTimerLocked() {
        let hasLockless = entries.values.contains { !$0.hasLockFileObserved }
        if !hasLockless || AppConfig.isDryRun {
            locklessSweepTimer?.cancel()
            locklessSweepTimer = nil
            return
        }
        if locklessSweepTimer != nil {
            return
        }

        let interval = AppConfig.locklessSweepInterval
        let timer = DispatchSource.makeTimerSource(flags: [], queue: stateQueue)
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .seconds(min(60, Int(interval / 4)))
        )
        timer.setEventHandler { [weak self] in
            self?.sweepLocklessEntries()
        }
        locklessSweepTimer = timer
        timer.resume()
        Logger.shared.debug("Armed low-power coalesced sweep timer (\(Int(interval))s) for lockless files (e.g. CSV).")
    }

    private func sweepLocklessEntries() {
        guard !isShuttingDown else { return }
        let candidates = entries.values.filter { !$0.hasLockFileObserved && !$0.isReloading }.map(\.canonicalPath)
        guard !candidates.isEmpty else {
            updateLocklessSweepTimerLocked()
            return
        }

        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self else { return }
            guard self.excelBridge.isExcelRunning() else {
                self.shutdown(reason: "Excel not running during sweep")
                return
            }
            for path in candidates {
                if self.excelBridge.isWorkbookOpen(path: path) == false {
                    self.stateQueue.async {
                        self.removeEntryAndMaybeExitLocked(canonicalPath: path)
                    }
                }
            }
        }
    }

    private func armIdleStartupTimer() {
        idleStartupTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: [], queue: stateQueue)
        timer.schedule(deadline: .now() + 20.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.entries.isEmpty {
                self.shutdown(reason: "Idle startup timeout with no files")
            }
        }
        idleStartupTimer = timer
        timer.resume()
    }

    private func currentStatusesLocked() -> [WatchedFileStatus] {
        entries.values
            .sorted { $0.canonicalPath < $1.canonicalPath }
            .map { entry in
                WatchedFileStatus(
                    path: entry.canonicalPath,
                    reloadCount: entry.reloadCount,
                    lastReloadISO: entry.lastReloadDate.map { isoFormatter.string(from: $0) },
                    hasLockFileObserved: entry.hasLockFileObserved,
                    pausedDueToUnsaved: entry.lastSkippedUnsavedHash != nil,
                    readOnly: entry.readOnly
                )
            }
    }
}
