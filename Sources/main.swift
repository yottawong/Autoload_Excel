import Foundation
import AppKit
import Darwin

@main
struct AutoLoadExcelMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }
        guard let first = args.first else {
            // Launched via Finder "Open With" (odoc AppleEvent) or LaunchServices without CLI flags.
            // Run as agent with NSApplicationDelegate to receive application(_:open:).
            runDaemon(launchedByFinder: true)
            return
        }

        switch first {
        case "--daemon":
            runDaemon(launchedByFinder: false)
        case "open":
            runOpenCommand(args: Array(args.dropFirst()), openInExcel: true)
        case "watch":
            runOpenCommand(args: Array(args.dropFirst()), openInExcel: false)
        case "unwatch":
            runUnwatchCommand(args: Array(args.dropFirst()))
        case "status", "list":
            runStatusCommand()
        case "stop":
            runStopCommand()
        case "doctor":
            runDoctorCommand()
        case "-h", "--help", "help":
            printUsage()
        default:
            // Convenience: if user passes file paths directly (e.g. `autoload-excel report.xlsx`)
            if FileManager.default.fileExists(atPath: (first as NSString).expandingTildeInPath) {
                runOpenCommand(args: args, openInExcel: true)
            } else {
                fputs("未知命令: \(first)\n", stderr)
                printUsage()
                exit(1)
            }
        }
    }

    // MARK: - AppDelegate (Receives Finder "Open With" / odoc AppleEvents)

    private final class AutoLoadAppDelegate: NSObject, NSApplicationDelegate {
        let controller: DaemonController?
        let forwardToExistingDaemon: Bool
        private var receivedFiles = false

        init(controller: DaemonController?, forwardToExistingDaemon: Bool) {
            self.controller = controller
            self.forwardToExistingDaemon = forwardToExistingDaemon
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            // If launched solely as a forwarder (another daemon already owns the socket) and no URLs
            // arrive within 2 seconds, exit cleanly.
            if forwardToExistingDaemon {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    if self?.receivedFiles == false {
                        NSApp.terminate(nil)
                        exit(0)
                    }
                }
            }
        }

        func application(_ application: NSApplication, open urls: [URL]) {
            receivedFiles = true
            let paths = urls.filter(\.isFileURL).map { AppConfig.canonicalPath($0.path) }
            guard !paths.isEmpty else { return }

            if forwardToExistingDaemon {
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = IPCClient.send(IPCRequest(action: .open, paths: paths), timeoutSeconds: 25)
                    DispatchQueue.main.async {
                        NSApp.terminate(nil)
                        exit(0)
                    }
                }
            } else {
                controller?.handleOpenURLsFromFinder(urls)
            }
        }
    }

    // MARK: - Daemon Entrypoint (Single-instance LSUIElement Background Agent)

    @MainActor
    private static func runDaemon(launchedByFinder: Bool) {
        // Ignore SIGPIPE globally; handle SIGTERM/SIGINT cleanly
        signal(SIGPIPE, SIG_IGN)

        let existingDaemonAlive = (IPCClient.send(IPCRequest(action: .ping), timeoutSeconds: 2)?.ok == true)
        if existingDaemonAlive {
            if !launchedByFinder {
                // CLI spawned a redundant --daemon while one is already alive.
                exit(0)
            }
            // Launched by Finder "Open With" while daemon is already running:
            // briefly spin up NSApplication only to receive `application(_:open:)` and forward via IPC.
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = AutoLoadAppDelegate(controller: nil, forwardToExistingDaemon: true)
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
            return
        }

        let app = NSApplication.shared
        // LSUIElement accessory policy: no Dock icon, no menu bar, full support for Finder "Open With" & TCC prompts.
        app.setActivationPolicy(.accessory)

        let controller = DaemonController()
        let delegate = AutoLoadAppDelegate(controller: controller, forwardToExistingDaemon: false)
        app.delegate = delegate

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signal(SIGTERM, SIG_IGN)
        termSource.setEventHandler {
            controller.shutdown(reason: "SIGTERM")
        }
        termSource.resume()

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        signal(SIGINT, SIG_IGN)
        intSource.setEventHandler {
            controller.shutdown(reason: "SIGINT")
        }
        intSource.resume()

        do {
            try controller.start()
        } catch {
            Logger.shared.error("Failed to start daemon: \(error.localizedDescription)")
            fputs("启动 AutoLoad Excel 守护进程失败: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    // MARK: - CLI Commands

    private static func runOpenCommand(args: [String], openInExcel: Bool) {
        let rawPaths = args.filter { !$0.hasPrefix("-") }

        guard !rawPaths.isEmpty else {
            fputs("请至少指定一个 Excel 文件路径。\n", stderr)
            exit(1)
        }

        let validPaths = rawPaths.map { AppConfig.canonicalPath($0) }

        guard ensureDaemonRunning() else {
            fputs("无法启动 AutoLoad Excel 后台监听进程，请检查日志: \(AppConfig.logFilePath)\n", stderr)
            exit(1)
        }

        let action: IPCAction = openInExcel ? .open : .watchOnly
        guard let resp = IPCClient.send(IPCRequest(action: action, paths: validPaths), timeoutSeconds: 25) else {
            fputs("与 AutoLoad Excel 后台进程通信失败。\n", stderr)
            exit(1)
        }

        if resp.ok {
            print(resp.message)
            exit(0)
        } else {
            fputs("\(resp.message)\n", stderr)
            exit(1)
        }
    }

    private static func runUnwatchCommand(args: [String]) {
        guard !args.isEmpty else {
            fputs("请指定要取消监听的文件路径。\n", stderr)
            exit(1)
        }
        let paths = args.map { AppConfig.canonicalPath($0) }
        guard let resp = IPCClient.send(IPCRequest(action: .unwatch, paths: paths), timeoutSeconds: 5) else {
            print("AutoLoad Excel 当前未运行。")
            exit(0)
        }
        print(resp.message)
    }

    private static func runStatusCommand() {
        guard let resp = IPCClient.send(IPCRequest(action: .status), timeoutSeconds: 3) else {
            print("AutoLoad Excel 当前未运行（空闲零资源占用）。")
            exit(0)
        }
        let memText = resp.memoryMB.map { String(format: "%.1f MB", $0) } ?? "N/A"
        print("状态: 运行中 (PID: \(resp.pid ?? 0), 物理内存: \(memText))")
        print("日志: \(AppConfig.logFilePath)")
        if let files = resp.watchedFiles, !files.isEmpty {
            print("正在监听 \(files.count) 个文件:")
            for f in files {
                let lockTag = f.hasLockFileObserved ? "锁文件零轮询" : "低功耗事件驱动"
                let pauseTag = f.pausedDueToUnsaved ? " [检测到未保存更改，暂缓刷新]" : ""
                let last = f.lastReloadISO ?? "尚未触发刷新"
                print("  • \(f.path)")
                print("    刷新次数: \(f.reloadCount) | 最近刷新: \(last) | 模式: \(lockTag)\(pauseTag)")
            }
        } else {
            print("当前没有正在监听的文件。")
        }
    }

    private static func runStopCommand() {
        guard let resp = IPCClient.send(IPCRequest(action: .stop), timeoutSeconds: 5) else {
            print("AutoLoad Excel 当前未运行。")
            exit(0)
        }
        print(resp.message)
    }

    private static func runDoctorCommand() {
        print("=== AutoLoad Excel 环境诊断 ===")
        let bridge = ExcelBridge()
        if let excelURL = bridge.excelApplicationURL() {
            print("[OK] Microsoft Excel: \(excelURL.path)")
        } else {
            print("[FAIL] 未找到 Microsoft Excel (/Applications/Microsoft Excel.app)")
        }
        print("[INFO] 运行时目录: \(AppConfig.runtimeDirectory.path)")
        print("[INFO] IPC Socket: \(AppConfig.socketPath)")
        print("[INFO] 日志路径: \(AppConfig.logFilePath)")
        if let resp = IPCClient.send(IPCRequest(action: .ping), timeoutSeconds: 2), resp.ok {
            let mem = resp.memoryMB.map { String(format: "%.1f MB", $0) } ?? "N/A"
            print("[OK] 后台监听进程运行中 (PID: \(resp.pid ?? 0), 内存: \(mem))")
        } else {
            print("[INFO] 后台监听进程未运行（按需启动，空闲时 0 资源占用）")
        }

        let servicesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Services/AutoLoad Excel.workflow").path
        if FileManager.default.fileExists(atPath: servicesDir) {
            print("[OK] Finder 快速操作已安装: \(servicesDir)")
        } else {
            print("[WARN] 尚未安装 Finder 快速操作: \(servicesDir) (请运行 ./install.sh)")
        }
    }

    // MARK: - On-Demand Daemon Launcher

    /// Ensures the single-instance AutoLoadExcel daemon is running.
    /// If executed from inside an `.app` bundle, launches the app via `/usr/bin/open -g` so macOS LaunchServices
    /// attributes Automation (TCC) permission cleanly to `AutoLoadExcel.app` instead of Finder/WorkflowServiceRunner!
    private static func ensureDaemonRunning() -> Bool {
        if IPCClient.send(IPCRequest(action: .ping), timeoutSeconds: 2)?.ok == true {
            return true
        }

        let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let appBundleURL = findEnclosingAppBundle(for: execURL)

        let launchedViaOpen: Bool
        if !AppConfig.isDryRun,
           ProcessInfo.processInfo.environment["AUTOLOAD_EXCEL_DIRECT_SPAWN"] != "1",
           let bundleURL = appBundleURL {
            // Launch via `open -g -n`? Use `open -g -a <bundle>` with `--args --daemon` so LaunchServices owns the process.
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-g", "-n", "-a", bundleURL.path, "--args", "--daemon"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                launchedViaOpen = (proc.terminationStatus == 0)
            } catch {
                launchedViaOpen = false
            }
        } else {
            launchedViaOpen = false
        }

        if !launchedViaOpen {
            // Direct detached spawn (used in CLI-only/test/dry-run mode or if LaunchServices open fails)
            let proc = Process()
            proc.executableURL = execURL
            proc.arguments = ["--daemon"]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                Logger.shared.error("Failed to spawn daemon directly: \(error.localizedDescription)")
                return false
            }
        }

        // Wait up to 4 seconds for IPC socket readiness (short polls only during startup)
        for _ in 0..<40 {
            usleep(100_000) // 100ms
            if IPCClient.send(IPCRequest(action: .ping), timeoutSeconds: 1)?.ok == true {
                return true
            }
        }
        return false
    }

    private static func findEnclosingAppBundle(for executableURL: URL) -> URL? {
        var cur = executableURL.deletingLastPathComponent()
        for _ in 0..<5 {
            if cur.pathExtension == "app" {
                return cur
            }
            let parent = cur.deletingLastPathComponent()
            if parent == cur { break }
            cur = parent
        }
        return nil
    }

    private static func printUsage() {
        print("""
        AutoLoad Excel — macOS 低功耗 Microsoft Excel 自动重载工具

        用法:
          autoload-excel open <file.xlsx> [file2.xlsx ...]   在 Excel 中打开并自动监听重载
          autoload-excel watch <file.xlsx> [...]             仅添加后台监听（不主动唤起打开）
          autoload-excel unwatch <file.xlsx> [...]           停止监听指定文件
          autoload-excel status                              查看当前监听文件与内存占用
          autoload-excel stop                                停止后台监听并释放全部资源
          autoload-excel doctor                              检查 Excel、权限与 Quick Action 状态
        """)
    }
}
