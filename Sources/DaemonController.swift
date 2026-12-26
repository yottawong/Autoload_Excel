import Foundation
import AppKit
import CryptoKit

/// Central event-driven coordinator for AutoLoad Excel.
/// Maintains watched files, FSEvents stream, write-stability debouncing, zero-polling close detection,
/// and automatic self-termination when no watched workbooks remain.
final class DaemonController: @unchecked Sendable {
    private final class WatchedEntry {
        // Only the ID crosses queue boundaries. Mutable state stays on stateQueue.
        let id = UUID()
        let canonicalPath: String
        let parentDirectory: String
        let filename: String
        var hasLockFileObserved: Bool
        let readOnly: Bool

        var lastLoadedFingerprint: FileFingerprint?
        var lastSkippedUnsavedHash: SHA256.Digest?
        var lastExcelSafeSave: Date?
        var safeSaveStat: FileStability.QuickStat?
        var checkGeneration = 0
        let lockFilePaths: [String]
        var reloadCount: Int = 0
        var lastReloadDate: Date?
        var isReloading: Bool = false
        var changedDuringReload = false
        var deferChecksUntil: Date = .distantPast
        var retryAttempt: Int = 0
        var pendingReloadWork: DispatchWorkItem?
        var pendingCloseCheck: DispatchWorkItem?
        var activePowerToken: NSObjectProtocol?

        init(canonicalPath: String, readOnly: Bool) {
            self.canonicalPath = canonicalPath
            let url = URL(fileURLWithPath: canonicalPath)
            let directory = url.deletingLastPathComponent()
            self.parentDirectory = directory.path
            self.filename = url.lastPathComponent
            self.readOnly = readOnly
            self.lockFilePaths = AppConfig.excelLockFilenameCandidates(for: canonicalPath).map {
                directory.appendingPathComponent($0, isDirectory: false).path
            }
            self.hasLockFileObserved = lockFilePaths.contains(where: FileManager.default.fileExists(atPath:))
        }

        func currentLockFileExists() -> Bool {
            hasLockFileObserved = lockFilePaths.contains(where: FileManager.default.fileExists(atPath:))
            return hasLockFileObserved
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

        func invalidateReloadCheck() {
            checkGeneration += 1
            pendingReloadWork?.cancel()
            pendingReloadWork = nil
        }

        func cancelPendingWork() {
            invalidateReloadCheck()
            pendingCloseCheck?.cancel()
            pendingCloseCheck = nil
            endShortReloadActivity()
        }
    }

    private let stateQueue = DispatchQueue(label: "com.autoload-excel.state", qos: .utility)
    // Serialize expensive reads without blocking IPC, debounce timers or event processing.
    private let fileQueue = DispatchQueue(label: "com.autoload-excel.files", qos: .utility)
    // Excel has one active window. Don't run overlapping close/reopen/restore sequences.
    private let reloadQueue = DispatchQueue(label: "com.autoload-excel.reload", qos: .utility)
    private let excelBridge = ExcelBridge()
    private var directoryWatcher: DirectoryWatcher?
    private var ipcServer: IPCServer?

    private var entries: [String: WatchedEntry] = [:] // key: canonicalPath
    private var locklessSweepTimer: DispatchSourceTimer?
    private var queuedCloseChecks: [String: UUID] = [:]
    private var checkingClosures = false
    private var idleStartupTimer: DispatchSourceTimer?
    private var workspaceObserver: NSObjectProtocol?
    private var isShuttingDown = false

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
                        Logger.shared.debug("Unwatched: \(canon)")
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
        var seen = Set<String>()
        var added: [String] = []
        var probePaths: [String] = []
        var skipped: [String] = []
        var errors: [String] = []

        for rawPath in paths {
            let canon = AppConfig.canonicalPath(rawPath)
            guard seen.insert(canon).inserted else { continue }
            guard let initialStat = FileStability.quickStat(path: canon) else {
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

            // Re-registering an existing watch must not absorb a pending external edit.
            let tracked = stateQueue.sync { entries[canon] != nil }
            let fp = tracked ? nil : fileQueue.sync {
                FileStability.fingerprint(path: canon, expected: initialStat)
            }
            stateQueue.sync {
                idleStartupTimer?.cancel()
                idleStartupTimer = nil

                if let existing = entries[canon] {
                    if existing.pendingReloadWork == nil && !existing.isReloading &&
                        existing.lastLoadedFingerprint?.stat != FileStability.quickStat(path: canon) {
                        scheduleReloadCheckLocked(for: existing, delay: AppConfig.debounceSeconds)
                    }
                    return
                }
                let entry = WatchedEntry(canonicalPath: canon, readOnly: readOnly)
                entry.lastLoadedFingerprint = fp
                entry.deferChecksUntil = Date().addingTimeInterval(2.0)
                entries[canon] = entry
                directoryWatcher?.addDirectory(entry.parentDirectory)
                if !entry.hasLockFileObserved {
                    probePaths.append(canon)
                    updateLocklessSweepTimerLocked()
                }
                // Cover writes during Excel launch, initial hashing or stream registration.
                if fp == nil || fp?.stat != FileStability.quickStat(path: canon) {
                    scheduleReloadCheckLocked(for: entry, delay: AppConfig.debounceSeconds)
                }
                Logger.shared.debug("Started watching: \(canon) (lockObserved=\(entry.hasLockFileObserved))")
            }
            added.append(canon)
        }

        // One delayed probe per batch for lock files created during Excel startup.
        if !probePaths.isEmpty {
            stateQueue.asyncAfter(deadline: .now() + 2.5) { [weak self, probePaths] in
                guard let self, !self.isShuttingDown else { return }
                for path in probePaths {
                    guard let entry = self.entries[path], !entry.hasLockFileObserved else { continue }
                    _ = entry.currentLockFileExists()
                }
                self.updateLocklessSweepTimerLocked()
            }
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
                // Only a kernel rescan needs to consider all watched directories.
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

                // Avoid constructing URLs and scanning all workbooks for unrelated events.
                if let marker = evPath.range(of: ".sb-", options: [.backwards, .literal]),
                   !evPath[marker.upperBound...].contains("/"),
                   let entry = self.entries[String(evPath[..<marker.lowerBound])] {
                    // FSEvents can deliver the sibling after the workbook itself.
                    let snapshot = FileStability.quickStat(path: entry.canonicalPath)
                    entry.lastExcelSafeSave = now
                    entry.safeSaveStat = snapshot == entry.lastLoadedFingerprint?.stat ? nil : snapshot
                    Logger.shared.debug("Detected Excel safe-save artifact for \(entry.filename)")
                }

                guard evPath.utf8.contains(UInt8(ascii: "$")), evPath.contains("/~$") else { continue }
                for (canon, entry) in self.entries where entry.lockFilePaths.contains(evPath) {
                    if FileManager.default.fileExists(atPath: evPath) {
                        let wasObserved = entry.hasLockFileObserved
                        entry.hasLockFileObserved = true
                        if !wasObserved {
                            Logger.shared.debug("Observed Excel lock file for \(entry.filename)")
                            self.updateLocklessSweepTimerLocked()
                        }
                        entry.pendingCloseCheck?.cancel()
                        entry.pendingCloseCheck = nil
                    } else if event.isRemoved || event.isRenamed {
                        lockRemovedPaths.insert(canon)
                    }
                }
            }

            // Trigger debounced reload evaluation for modified targets
            for canon in candidateReloadPaths {
                guard let entry = self.entries[canon] else { continue }
                // Associate the marker with only the first version after the save.
                if let time = entry.lastExcelSafeSave, entry.safeSaveStat == nil,
                   now.timeIntervalSince(time) < 3 {
                    entry.safeSaveStat = FileStability.quickStat(path: canon)
                }
                if entry.isReloading {
                    entry.changedDuringReload = true
                    continue
                }
                self.scheduleReloadCheckLocked(for: entry, delay: AppConfig.debounceSeconds)
            }

            // Trigger zero-polling close check when Excel deletes ~$filename lock file
            for canon in lockRemovedPaths {
                guard let entry = self.entries[canon] else { continue }
                self.scheduleLockCloseCheckLocked(for: entry)
            }
        }
    }

    private func scheduleReloadCheckLocked(for entry: WatchedEntry, delay: TimeInterval) {
        entry.invalidateReloadCheck()
        entry.beginShortReloadActivity()

        let path = entry.canonicalPath
        let work = DispatchWorkItem { [weak self] in
            self?.evaluateAndReload(canonicalPath: path)
        }
        entry.pendingReloadWork = work
        let wait = max(delay, entry.deferChecksUntil.timeIntervalSinceNow)
        stateQueue.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func scheduleLockCloseCheckLocked(for entry: WatchedEntry) {
        entry.pendingCloseCheck?.cancel()
        let path = entry.canonicalPath
        let work = DispatchWorkItem { [weak self] in
            self?.verifyClosedAfterLockRemoval(canonicalPath: path)
        }
        entry.pendingCloseCheck = work
        // Wait 1.5s in case Excel temporarily toggled the lock file during save
        let wait = max(1.5, entry.deferChecksUntil.timeIntervalSinceNow)
        stateQueue.asyncAfter(deadline: .now() + wait, execute: work)
    }

    // MARK: - Reload Evaluation & Execution

    private func evaluateAndReload(canonicalPath: String) {
        guard let entry = entries[canonicalPath], !isShuttingDown else { return }
        entry.pendingReloadWork = nil

        // 1. Check file exists and stat()
        guard let st = FileStability.quickStat(path: canonicalPath) else {
            // File might be mid atomic-rename (briefly missing between unlink and rename)
            retryOrGiveUpLocked(entry: entry, reason: "file temporarily missing during atomic replace")
            return
        }

        // 2. Fast-path skip if (size, mtime_ns, inode) is identical to last loaded state (zero disk read!)
        if entry.lastLoadedFingerprint?.stat == st {
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
            return
        }

        // CSV/XLS writes must remain stable for another 120 ms. Wait concurrently across files.
        let ext = URL(fileURLWithPath: canonicalPath).pathExtension.lowercased()
        let delay = AppConfig.zipBasedExtensions.contains(ext) ? 0.0 : 0.12
        let watchID = entry.id
        let generation = entry.checkGeneration
        // A weak reference lets an already-running hash notice cancellation without a retain cycle.
        weak var readWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            guard let self, let task = readWork, !task.isCancelled else { return }
            let ready = FileStability.quickStat(path: canonicalPath) == st &&
                FileStability.isStructurallyComplete(path: canonicalPath, ext: ext, stat: st)
            let fp = ready ? FileStability.fingerprint(path: canonicalPath, expected: st) {
                task.isCancelled
            } : nil
            guard !task.isCancelled else { return }
            self.stateQueue.async {
                // An event, unwatch or re-registration can supersede an in-flight read.
                guard let entry = self.entries[canonicalPath], entry.id == watchID,
                      entry.checkGeneration == generation, !self.isShuttingDown else { return }
                entry.pendingReloadWork = nil
                guard let fp else {
                    self.retryOrGiveUpLocked(entry: entry, reason: "file incomplete, changing or unreadable")
                    return
                }
                self.reloadIfChangedLocked(entry: entry, newFingerprint: fp)
            }
        }
        readWork = work
        entry.pendingReloadWork = work
        fileQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reloadIfChangedLocked(entry: WatchedEntry, newFingerprint: FileFingerprint) {
        let canonicalPath = entry.canonicalPath
        let newHash = newFingerprint.sha256
        let isSelfSave = entry.safeSaveStat == newFingerprint.stat
        entry.lastExcelSafeSave = nil
        entry.safeSaveStat = nil
        if let prevHash = entry.lastLoadedFingerprint?.sha256, prevHash == newHash {
            entry.lastLoadedFingerprint = newFingerprint
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
            Logger.shared.debug("Skipping reload for \(entry.filename): content SHA-256 unchanged.")
            return
        }

        // Filter out Microsoft Excel's own Cmd+S safe-save
        if isSelfSave {
            entry.lastLoadedFingerprint = newFingerprint
            entry.lastSkippedUnsavedHash = nil
            entry.retryAttempt = 0
            entry.endShortReloadActivity()
            Logger.shared.debug("Ignored self-save from Microsoft Excel for \(entry.filename); updated baseline fingerprint.")
            return
        }

        let filename = entry.filename
        let watchID = entry.id
        let generation = entry.checkGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // A different workbook may have kept Excel busy. Recheck before closing anything.
            let canReload = self.stateQueue.sync {
                guard let entry = self.entries[canonicalPath], entry.id == watchID,
                      entry.checkGeneration == generation, !self.isShuttingDown else { return false }
                entry.pendingReloadWork = nil
                guard FileStability.quickStat(path: canonicalPath) == newFingerprint.stat else {
                    self.retryOrGiveUpLocked(entry: entry, reason: "file changed while waiting for Excel")
                    return false
                }
                entry.isReloading = true
                return true
            }
            guard canReload else { return }
            Logger.shared.debug("Reloading modified workbook: \(filename) (size=\(newFingerprint.stat.size) bytes)")
            let result = self.excelBridge.reloadWorkbook(path: canonicalPath)

            self.stateQueue.async {
                guard let currentEntry = self.entries[canonicalPath], currentEntry.id == watchID else { return }
                currentEntry.isReloading = false
                currentEntry.endShortReloadActivity()
                let checkAgain = currentEntry.changedDuringReload
                currentEntry.changedDuringReload = false

                switch result {
                case .closedAndCaptured(let state):
                    currentEntry.lastLoadedFingerprint = newFingerprint
                    currentEntry.lastSkippedUnsavedHash = nil
                    currentEntry.retryAttempt = 0
                    currentEntry.reloadCount += 1
                    currentEntry.lastReloadDate = Date()
                    currentEntry.deferChecksUntil = Date().addingTimeInterval(1.5)
                    _ = currentEntry.currentLockFileExists()
                    self.updateLocklessSweepTimerLocked()
                    Logger.shared.debug(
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
                    return
                }
                if checkAgain, self.entries[canonicalPath] === currentEntry {
                    self.scheduleReloadCheckLocked(for: currentEntry, delay: AppConfig.debounceSeconds)
                }
            }
        }
        entry.pendingReloadWork = work
        reloadQueue.async(execute: work)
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
        let lockExists = entry.currentLockFileExists()
        updateLocklessSweepTimerLocked()
        if lockExists { return }
        if entry.isReloading || Date() < entry.deferChecksUntil {
            scheduleLockCloseCheckLocked(for: entry)
            return
        }

        queuedCloseChecks[canonicalPath] = entry.id
        runCloseChecksLocked()
    }

    // Merge lock removals and periodic checks. Serialize with reloads so a temporary
    // close between capture and reopen never counts as the user closing the workbook.
    private func runCloseChecksLocked() {
        guard !checkingClosures, !queuedCloseChecks.isEmpty, !isShuttingDown else { return }
        checkingClosures = true
        reloadQueue.async { [weak self] in
            guard let self else { return }
            let batch = self.stateQueue.sync {
                let pending = self.queuedCloseChecks
                self.queuedCloseChecks.removeAll()
                let now = Date()
                return pending.filter { path, id in
                    guard let entry = self.entries[path], entry.id == id else { return false }
                    return !entry.hasLockFileObserved && !entry.isReloading && now >= entry.deferChecksUntil
                }
            }
            let closed = self.excelBridge.closedWorkbooks(paths: Array(batch.keys))
            self.stateQueue.async {
                self.checkingClosures = false
                guard !self.isShuttingDown else { return }
                var removed = false
                for path in closed {
                    guard let entry = self.entries[path], entry.id == batch[path],
                          !entry.isReloading, !entry.hasLockFileObserved,
                          !entry.currentLockFileExists() else { continue }
                    entry.cancelPendingWork()
                    self.entries.removeValue(forKey: path)
                    removed = true
                }
                if removed {
                    self.refreshWatchersLocked()
                    if self.entries.isEmpty { self.shutdown(reason: "All watched Excel workbooks closed") }
                } else if !closed.isEmpty {
                    self.updateLocklessSweepTimerLocked()
                }
                self.runCloseChecksLocked()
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
        guard excelBridge.isExcelRunning() else {
            shutdown(reason: "Excel not running during sweep")
            return
        }
        for (path, entry) in entries where !entry.hasLockFileObserved && !entry.isReloading {
            queuedCloseChecks[path] = entry.id
        }
        runCloseChecksLocked()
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
                    lastReloadISO: entry.lastReloadDate?.ISO8601Format(),
                    hasLockFileObserved: entry.hasLockFileObserved,
                    pausedDueToUnsaved: entry.lastSkippedUnsavedHash != nil,
                    readOnly: entry.readOnly
                )
            }
    }
}
