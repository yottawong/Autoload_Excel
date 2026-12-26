import Foundation
import AppKit
import os

/// Bridge to Microsoft Excel via native NSWorkspace (sandbox-safe file opening without Grant Access popups)
/// and compiled in-process NSAppleScript (zero subprocess overhead, zero string-injection risk, no focus stealing).
final class ExcelBridge: @unchecked Sendable {
    static let excelBundleID = "com.microsoft.Excel"

    private let serialQueue = DispatchQueue(label: "com.autoload-excel.excel-bridge", qos: .userInitiated)

    // AppleScript subroutine dispatch constants (Carbon OpenScripting / AEDataModel)
    private static let kASAppleScriptSuite: AEEventClass = 0x61736372 // 'ascr'
    private static let kASSubroutineEvent: AEEventID = 0x70736272     // 'psbr'
    private static let keyASSubroutineName: AEKeyword = 0x736E616D    // 'snam'
    private static let keyDirectObject: AEKeyword = 0x2D2D2D2D        // '----'

    private var compiledScript: NSAppleScript?
    private var lastTCCNotifyTime: Date = .distantPast

    /// Checks via LaunchServices/AppKit whether Microsoft Excel is currently running (0 CPU, no AppleEvents).
    func isExcelRunning() -> Bool {
        if AppConfig.isDryRun { return true }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: Self.excelBundleID).isEmpty
    }

    func excelApplicationURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.excelBundleID) {
            return url
        }
        let fallback = URL(fileURLWithPath: "/Applications/Microsoft Excel.app")
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    /// Generates both canonical path and /private-stripped alternate path for reliable Excel full-name comparison.
    private func pathVariants(for canonicalPath: String) -> (String, String, String) {
        let alt: String
        if canonicalPath.hasPrefix("/private/var/") || canonicalPath.hasPrefix("/private/tmp/") {
            alt = String(canonicalPath.dropFirst("/private".count))
        } else if canonicalPath.hasPrefix("/var/") || canonicalPath.hasPrefix("/tmp/") {
            alt = "/private" + canonicalPath
        } else {
            alt = canonicalPath
        }
        let name = URL(fileURLWithPath: canonicalPath).lastPathComponent
        return (canonicalPath, alt, name)
    }

    // MARK: - Initial User-Triggered Open

    /// Opens the workbook in Microsoft Excel (bringing it to front since the user explicitly triggered AutoLoad).
    /// If already open in Excel, activates the existing window without discarding changes.
    func openWorkbookInitially(path: String, readOnly: Bool = false) -> Result<Void, Error> {
        if AppConfig.isDryRun {
            Logger.shared.info("[DRY_RUN] openWorkbookInitially: \(path) (readOnly=\(readOnly))")
            return .success(())
        }

        guard let excelURL = excelApplicationURL() else {
            return .failure(NSError(
                domain: AppConfig.bundleIdentifier,
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未找到 Microsoft Excel，请确认已安装到 /Applications/Microsoft Excel.app"]
            ))
        }

        // If Excel is already running and already has this workbook open, just focus it.
        if focusWorkbook(path: path) {
            return .success(())
        }

        // Open via NSWorkspace so macOS attaches an App Sandbox file access token automatically
        // (avoids Microsoft Excel's "Grant File Access" modal dialog!).
        return openFile(path: path, excelURL: excelURL, activate: true)
    }

    /// Called on background queues. A late callback after timeout must not race the caller.
    private func openFile(path: String, excelURL: URL, activate: Bool) -> Result<Void, Error> {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        let sem = DispatchSemaphore(value: 0)
        let error = OSAllocatedUnfairLock<Error?>(initialState: nil)
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: excelURL, configuration: config) { _, err in
            error.withLock { $0 = err }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 15.0) == .success else {
            return .failure(NSError(domain: AppConfig.bundleIdentifier, code: 3,
                                    userInfo: [NSLocalizedDescriptionKey: "等待 Excel 打开工作簿超时"]))
        }
        if let err = error.withLock({ $0 }) { return .failure(err) }
        return .success(())
    }

    // MARK: - Query & Reload Operations

    /// One Excel enumeration for the entire batch. An incomplete reply cannot prove closure.
    func closedWorkbooks(paths: [String]) -> Set<String> {
        guard !AppConfig.isDryRun, !paths.isEmpty, isExcelRunning() else { return [] }
        switch callDescriptor("autoload_open_paths", args: []) {
        case .failure(let err):
            Logger.shared.warn("Could not check open workbooks: \(err.localizedDescription)")
            return []
        case .success(let list):
            return closedPaths(paths, snapshot: list)
        }
    }

    func closedPaths(_ paths: [String], snapshot: NSAppleEventDescriptor) -> Set<String> {
        guard snapshot.descriptorType == typeAEList else { return [] }
        var open = Set<String>()
        for index in 0..<snapshot.numberOfItems {
            guard let value = snapshot.atIndex(index + 1)?.stringValue, !value.isEmpty else { return [] }
            open.insert(value.lowercased())
        }
        return Set(paths.filter { path in
            let (primary, alternate, name) = pathVariants(for: path)
            // Cloud workbooks can expose only a filename. Keep ambiguous watches active.
            return !open.contains(primary.lowercased()) && !open.contains(alternate.lowercased())
                && !open.contains("cloud:" + name.lowercased())
        })
    }

    /// Focuses an already-open workbook (used when user re-triggers AutoLoad on an open file).
    private func focusWorkbook(path: String) -> Bool {
        if AppConfig.isDryRun { return true }
        guard isExcelRunning() else { return false }
        let (p1, p2, name) = pathVariants(for: path)
        if case .success(let value) = callHandler("autoload_focus", args: [p1, p2, name]) {
            return value == "OK"
        }
        return false
    }

    /// Performs a complete non-focus-stealing live reload of the workbook in Microsoft Excel:
    /// 1. Verifies workbook is open and has no unsaved user edits (`saved == true`).
    /// 2. Captures active sheet, active cell, scroll row/column, window bounds, and zoom.
    /// 3. Closes workbook without saving or showing alerts.
    /// 4. Reopens via NSWorkspace with `activates = false` (sandbox-safe, preserves user's current app focus!).
    /// 5. Waits briefly for workbook registration, then restores sheet, cell, scroll, bounds, and zoom.
    func reloadWorkbook(path: String) -> PrepareReloadResult {
        if AppConfig.isDryRun {
            Logger.shared.info("[DRY_RUN] reloadWorkbook: \(path)")
            let dummyState = WorkbookViewState(
                sheetName: "Sheet1",
                cellAddress: "$A$1",
                scrollRow: 1,
                scrollColumn: 1,
                bounds: nil,
                zoom: 100,
                miniaturized: false,
                wasActiveWorkbook: false
            )
            return .closedAndCaptured(dummyState)
        }

        guard isExcelRunning() else {
            return .excelNotRunning
        }

        // Step 1-3: Capture state and close workbook cleanly
        let prepareResult = prepareAndClose(path: path)
        guard case .closedAndCaptured(let state) = prepareResult else {
            return prepareResult
        }

        // Step 4: Reopen without stealing focus and with automatic Sandbox file extension
        guard let excelURL = excelApplicationURL() else {
            return .busyOrError("Microsoft Excel.app not found")
        }

        if case .failure(let err) = openFile(path: path, excelURL: excelURL, activate: false) {
            return .busyOrError("NSWorkspace open failed: \(err.localizedDescription)")
        }

        // Step 5: Wait until Excel finishes loading the reopened workbook (short bounded backoff, only during reload)
        let waitDelaysMs: [UInt32] = [100, 150, 200, 300, 400, 500, 600, 800, 1000]
        var reopened = false
        for delayMs in waitDelaysMs {
            usleep(delayMs * 1000)
            guard isExcelRunning() else { return .excelNotRunning }
            if restoreViewState(path: path, state: state) {
                reopened = true
                break
            }
        }

        if !reopened {
            Logger.shared.warn("Workbook reopened via NSWorkspace, but timed out waiting to restore view state: \(path)")
        }

        return .closedAndCaptured(state)
    }

    private func prepareAndClose(path: String) -> PrepareReloadResult {
        let (p1, p2, name) = pathVariants(for: path)
        let result = callHandler("autoload_prepare_close", args: [p1, p2, name])

        switch result {
        case .failure(let err):
            return .busyOrError(err.localizedDescription)
        case .success(let raw):
            if raw == "NOT_OPEN" {
                return .notOpenInExcel
            }
            if raw == "UNSAVED" {
                return .skippedUnsavedChanges
            }
            if raw.hasPrefix("ERR:") {
                return .busyOrError(raw)
            }
            let sep = "\u{1E}"
            let parts = raw.components(separatedBy: sep)
            guard parts.first == "OK" else {
                return .busyOrError("Unexpected AppleScript response: \(raw)")
            }
            let field: (Int) -> String? = { idx in
                guard idx < parts.count, !parts[idx].isEmpty else { return nil }
                return parts[idx]
            }
            let bounds: [Int]? = field(5).flatMap { s in
                let nums = s.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                return nums.count == 4 ? nums : nil
            }
            let state = WorkbookViewState(
                sheetName: field(1),
                cellAddress: field(2),
                scrollRow: field(3).flatMap(Int.init),
                scrollColumn: field(4).flatMap(Int.init),
                bounds: bounds,
                zoom: field(6).flatMap(Int.init),
                miniaturized: field(7) == "true",
                wasActiveWorkbook: field(8) == "true"
            )
            return .closedAndCaptured(state)
        }
    }

    private func restoreViewState(path: String, state: WorkbookViewState) -> Bool {
        let (p1, p2, name) = pathVariants(for: path)
        let boundsStr = state.bounds.map { $0.map(String.init).joined(separator: ",") } ?? ""
        let args: [String] = [
            p1,
            p2,
            name,
            state.sheetName ?? "",
            state.cellAddress ?? "",
            state.scrollRow.map(String.init) ?? "",
            state.scrollColumn.map(String.init) ?? "",
            boundsStr,
            state.zoom.map(String.init) ?? "",
            state.miniaturized ? "true" : "false"
        ]
        // The restore handler already checks readiness. Avoid a second workbook lookup.
        switch callHandler("autoload_restore_state", args: args) {
        case .success(let value): return value == "OK"
        case .failure(let err):
            Logger.shared.debug("restoreViewState failed for \(name): \(err.localizedDescription)")
            return false
        }
    }

    /// Sends a lightweight native macOS notification (only used for important alerts like unsaved-change protection or TCC denial).
    /// Runs in a short background osascript with argv passing (zero string injection risk, keeps ExcelBridge script pure).
    func sendNotification(title: String, message: String) {
        if AppConfig.isDryRun {
            Logger.shared.info("[DRY_RUN] Notification: \(title) - \(message)")
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = [
                "-e", "on run argv",
                "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
                "-e", "end run",
                "--", title, message
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }

    // MARK: - Compiled In-Process NSAppleScript Execution

    private func callHandler(_ handlerName: String, args: [String]) -> Result<String, Error> {
        callDescriptor(handlerName, args: args).map { $0.stringValue ?? "" }
    }

    private func callDescriptor(_ handlerName: String, args: [String]) -> Result<NSAppleEventDescriptor, Error> {
        serialQueue.sync {
            guard let script = ensureCompiledScript() else {
                return .failure(NSError(
                    domain: AppConfig.bundleIdentifier,
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to compile Excel AppleScript bridge"]
                ))
            }

            let target = NSAppleEventDescriptor.currentProcess()
            let event = NSAppleEventDescriptor(
                eventClass: Self.kASAppleScriptSuite,
                eventID: Self.kASSubroutineEvent,
                targetDescriptor: target,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            event.setParam(NSAppleEventDescriptor(string: handlerName), forKeyword: Self.keyASSubroutineName)

            let paramList = NSAppleEventDescriptor.list()
            for (index, arg) in args.enumerated() {
                paramList.insert(NSAppleEventDescriptor(string: arg), at: index + 1)
            }
            event.setParam(paramList, forKeyword: Self.keyDirectObject)

            var errorDict: NSDictionary?
            let output = script.executeAppleEvent(event, error: &errorDict)
            if let errorDict = errorDict {
                let errNum = (errorDict[NSAppleScript.errorNumber] as? Int) ?? -1
                let errMsg = (errorDict[NSAppleScript.errorMessage] as? String) ?? "Unknown AppleScript error"
                if errNum == -1743 {
                    // errAEEventNotPermitted: Automation permission denied
                    notifyTCCPermissionIfNeeded()
                }
                return .failure(NSError(
                    domain: "NSAppleScriptError",
                    code: errNum,
                    userInfo: [NSLocalizedDescriptionKey: "[\(errNum)] \(errMsg)"]
                ))
            }

            return .success(output)
        }
    }

    private func notifyTCCPermissionIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastTCCNotifyTime) > 60 else { return }
        lastTCCNotifyTime = now
        Logger.shared.error("Automation permission (-1743) denied for Microsoft Excel. User needs to allow AutoLoad Excel in System Settings -> Privacy & Security -> Automation.")
        // Notify directly using display notification (does not require Excel TCC)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = [
            "-e",
            "display notification \"请在 系统设置 → 隐私与安全性 → 自动化 中勾选 AutoLoad Excel 控制 Microsoft Excel\" with title \"AutoLoad Excel 需要授权\""
        ]
        try? proc.run()
    }

    private func ensureCompiledScript() -> NSAppleScript? {
        if let existing = compiledScript {
            return existing
        }
        guard let script = NSAppleScript(source: Self.appleScriptSource) else {
            return nil
        }
        var err: NSDictionary?
        if script.compileAndReturnError(&err) {
            compiledScript = script
            return script
        } else {
            Logger.shared.error("AppleScript compilation failed: \(String(describing: err))")
            return nil
        }
    }

    // MARK: - Embedded AppleScript Handlers (Arguments passed safely via AE descriptors)

    private static let appleScriptSource = #"""
on autoload_workbook_path(wbIndex)
    tell application "Microsoft Excel"
        set wb to workbook wbIndex
        set wbFull to full name of wb
        if wbFull is missing value then error "Workbook path unavailable"
        set wbFull to wbFull as text
        if wbFull starts with "http://" or wbFull starts with "https://" then return "cloud:" & ((name of wb) as text)
    end tell
    if wbFull does not start with "/" and wbFull contains ":" then return POSIX path of wbFull
    return wbFull
end autoload_workbook_path

on autoload_open_paths()
    with timeout of 8 seconds
        tell application "Microsoft Excel"
            set pathsFound to {}
            set wbCount to count of workbooks
            repeat with i from 1 to wbCount
                set end of pathsFound to my autoload_workbook_path(i)
            end repeat
            if (count of workbooks) is not wbCount then error "Workbooks changed during enumeration"
            return pathsFound
        end tell
    end timeout
end autoload_open_paths

on autoload_find_workbook_index(targetPosix, targetAltPosix, targetName)
    tell application "Microsoft Excel"
        set nameMatchCount to 0
        set nameMatchIdx to 0
        set wbCount to count of workbooks
        repeat with i from 1 to wbCount
            set wbPath to my autoload_workbook_path(i)
            if wbPath is equal to targetPosix or wbPath is equal to targetAltPosix then
                return i
            else if wbPath is equal to ("cloud:" & targetName) then
                set nameMatchCount to nameMatchCount + 1
                set nameMatchIdx to i
            end if
        end repeat
        if nameMatchCount is 1 then return nameMatchIdx
        return 0
    end tell
end autoload_find_workbook_index

on autoload_focus(targetPosix, targetAltPosix, targetName)
    with timeout of 8 seconds
        set wbIdx to my autoload_find_workbook_index(targetPosix, targetAltPosix, targetName)
        if wbIdx is 0 then return "NOT_OPEN"
        tell application "Microsoft Excel"
            set wb to workbook wbIdx
            try
                if (count of windows of wb) > 0 then
                    set w to window 1 of wb
                    try
                        set miniaturized of w to false
                    end try
                    try
                        activate object w
                    end try
                end if
            end try
            activate
            return "OK"
        end tell
    end timeout
end autoload_focus

on autoload_prepare_close(targetPosix, targetAltPosix, targetName)
    with timeout of 12 seconds
        set wbIdx to my autoload_find_workbook_index(targetPosix, targetAltPosix, targetName)
        if wbIdx is 0 then
            return "NOT_OPEN"
        end if

        tell application "Microsoft Excel"
            set matchedWB to workbook wbIdx

            set isSaved to saved of matchedWB
            if isSaved is not true then
                return "UNSAVED"
            end if

            set wasActiveWB to false
            try
                if (name of active workbook) is equal to (name of matchedWB) then
                    set wasActiveWB to true
                end if
            end try

            set sheetName to ""
            set cellAddr to ""
            set scrollR to ""
            set scrollC to ""
            set boundsStr to ""
            set zoomStr to ""
            set miniStr to "false"

            try
                set sheetName to (name of active sheet of matchedWB) as text
            end try

            set hasWin to false
            try
                if (count of windows of matchedWB) > 0 then
                    set hasWin to true
                end if
            end try

            if hasWin is true then
                set wbWin to window 1 of matchedWB
                if sheetName is "" then
                    try
                        set sheetName to (name of active sheet of wbWin) as text
                    end try
                end if
                try
                    set cellAddr to get address (active cell of wbWin)
                end try
                try
                    set scrollR to ((scroll row of wbWin) as integer) as text
                end try
                try
                    set scrollC to ((scroll column of wbWin) as integer) as text
                end try
                try
                    set b to bounds of wbWin
                    set boundsStr to ((item 1 of b) as integer as text) & "," & ((item 2 of b) as integer as text) & "," & ((item 3 of b) as integer as text) & "," & ((item 4 of b) as integer as text)
                end try
                try
                    set z to zoom of wbWin
                    set zoomStr to (z as integer) as text
                end try
                try
                    if miniaturized of wbWin is true then set miniStr to "true"
                end try
            end if

            if wasActiveWB is true then
                if sheetName is "" then
                    try
                        set sheetName to (name of active sheet) as text
                    end try
                end if
                if cellAddr is "" then
                    try
                        set cellAddr to get address active cell
                    end try
                end if
            end if

            set prevAlerts to true
            try
                set prevAlerts to display alerts
                set display alerts to false
            end try

            try
                close matchedWB saving no
            on error errMsg number errNum
                try
                    set display alerts to prevAlerts
                end try
                return "ERR:" & errNum & ":" & errMsg
            end try

            try
                set display alerts to prevAlerts
            end try

            set rs to character id 30
            return "OK" & rs & sheetName & rs & cellAddr & rs & scrollR & rs & scrollC & rs & boundsStr & rs & zoomStr & rs & miniStr & rs & (wasActiveWB as text)
        end tell
    end timeout
end autoload_prepare_close

on autoload_restore_state(targetPosix, targetAltPosix, targetName, sheetName, cellAddr, scrollRStr, scrollCStr, boundsStr, zoomStr, miniStr)
    with timeout of 10 seconds
        set wbIdx to my autoload_find_workbook_index(targetPosix, targetAltPosix, targetName)
        if wbIdx is 0 then
            return "NOT_OPEN"
        end if

        tell application "Microsoft Excel"
            set matchedWB to workbook wbIdx

            set prevUpdating to true
            try
                set prevUpdating to screen updating
                set screen updating to false
            end try

            set hasWin to false
            try
                if (count of windows of matchedWB) > 0 then
                    set hasWin to true
                end if
            end try

            if boundsStr is not "" and hasWin is true then
                try
                    set AppleScript's text item delimiters to ","
                    set bParts to text items of boundsStr
                    set AppleScript's text item delimiters to ""
                    if (count of bParts) is 4 then
                        set bounds of (window 1 of matchedWB) to {(item 1 of bParts) as integer, (item 2 of bParts) as integer, (item 3 of bParts) as integer, (item 4 of bParts) as integer}
                    end if
                on error
                    set AppleScript's text item delimiters to ""
                end try
            end if

            set targetSheet to missing value
            if sheetName is not "" then
                try
                    set targetSheet to worksheet sheetName of matchedWB
                    activate object targetSheet
                end try
            end if

            if cellAddr is not "" then
                try
                    if targetSheet is not missing value then
                        activate object (range cellAddr of targetSheet)
                    else
                        activate object (range cellAddr of (active sheet of matchedWB))
                    end if
                end try
            end if

            if hasWin is true then
                set wbWin to window 1 of matchedWB
                if zoomStr is not "" then
                    try
                        set zoom of wbWin to (zoomStr as integer)
                    end try
                end if
                if scrollRStr is not "" then
                    try
                        set scroll row of wbWin to (scrollRStr as integer)
                    end try
                end if
                if scrollCStr is not "" then
                    try
                        set scroll column of wbWin to (scrollCStr as integer)
                    end try
                end if
                if miniStr is "true" then
                    try
                        set miniaturized of wbWin to true
                    end try
                end if
            end if

            try
                set screen updating to prevUpdating
            end try

            return "OK"
        end tell
    end timeout
end autoload_restore_state
"""#
}
