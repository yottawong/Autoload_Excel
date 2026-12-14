import Foundation
import Darwin

/// Lightweight single-instance Unix Domain Socket IPC server and client.
/// Zero open TCP ports, kernel event-driven via DispatchSourceRead (0% idle CPU).
final class IPCServer: @unchecked Sendable {
    private let socketPath: String
    private let handler: @Sendable (IPCRequest) -> IPCResponse
    private let queue = DispatchQueue(label: "com.autoload-excel.ipc", qos: .utility)

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    init(socketPath: String = AppConfig.socketPath, handler: @escaping @Sendable (IPCRequest) -> IPCResponse) {
        self.socketPath = socketPath
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() throws {
        // Ensure parent directory exists
        let parentDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        // Remove stale socket file if present
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }

        // Prevent leaking socket fd to child processes
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPathLen else {
            close(fd)
            throw NSError(domain: AppConfig.bundleIdentifier, code: 2, userInfo: [NSLocalizedDescriptionKey: "Socket path too long: \(socketPath)"])
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxPathLen) { buf in
                for i in 0..<pathBytes.count {
                    buf[i] = pathBytes[i]
                }
                buf[pathBytes.count] = 0
            }
        }

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = Int(errno)
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err, userInfo: [NSLocalizedDescriptionKey: "bind() failed on \(socketPath)"])
        }

        // Restrict socket permissions to current user only (0600)
        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            let err = Int(errno)
            close(fd)
            unlink(socketPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: err, userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
        }

        // Non-blocking listen socket for DispatchSourceRead
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        self.listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        self.acceptSource = source
        source.resume()

        // Write PID file
        let pidData = "\(getpid())\n".data(using: .utf8)
        try? pidData?.write(to: URL(fileURLWithPath: AppConfig.pidFilePath), options: .atomic)
        Logger.shared.info("IPCServer listening on \(socketPath) (pid=\(getpid()))")
    }

    func stop() {
        if let src = acceptSource {
            acceptSource = nil
            src.cancel()
        } else if listenFD >= 0 {
            close(listenFD)
        }
        listenFD = -1
        unlink(socketPath)
        unlink(AppConfig.pidFilePath)
    }

    private func acceptPendingConnections() {
        while true {
            var clientAddr = sockaddr_un()
            var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                break
            }
            // Handle each client on a utility queue so IPC never stalls accept loop
            DispatchQueue.global(qos: .utility).async { [handler] in
                Self.handleClient(fd: clientFD, handler: handler)
            }
        }
    }

    private static func handleClient(fd: Int32, handler: @Sendable (IPCRequest) -> IPCResponse) {
        defer { close(fd) }

        // On macOS/BSD, accept() inherits O_NONBLOCK from listenFD — switch clientFD to blocking with timeouts.
        let cFlags = fcntl(fd, F_GETFL, 0)
        if cFlags >= 0 {
            _ = fcntl(fd, F_SETFL, cFlags & ~O_NONBLOCK)
        }

        // Prevent SIGPIPE on abrupt client disconnect
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Set read/write timeouts (5s)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var inputData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while inputData.count < 256 * 1024 {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            inputData.append(buffer, count: n)
            if buffer[0..<n].contains(0x0A) { // newline-delimited JSON
                break
            }
        }

        let response: IPCResponse
        if let req = try? JSONDecoder().decode(IPCRequest.self, from: inputData) {
            response = handler(req)
        } else {
            response = IPCResponse(ok: false, message: "Invalid IPC JSON request")
        }

        if var outData = try? JSONEncoder().encode(response) {
            outData.append(0x0A)
            outData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < outData.count {
                    let n = write(fd, base.advanced(by: written), outData.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }
    }
}

/// Client helper for sending JSON commands to the running daemon over Unix Domain Socket.
enum IPCClient {
    static func send(_ request: IPCRequest, socketPath: String = AppConfig.socketPath, timeoutSeconds: Int = 20) -> IPCResponse? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxPathLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxPathLen) { buf in
                for i in 0..<pathBytes.count {
                    buf[i] = pathBytes[i]
                }
                buf[pathBytes.count] = 0
            }
        }

        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRes == 0 else { return nil }

        guard var reqData = try? JSONEncoder().encode(request) else { return nil }
        reqData.append(0x0A)
        let sentOK = reqData.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            var written = 0
            while written < reqData.count {
                let n = write(fd, base.advanced(by: written), reqData.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        guard sentOK else { return nil }

        // Signal EOF on write side
        shutdown(fd, SHUT_WR)

        var respData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while respData.count < 512 * 1024 {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            respData.append(buffer, count: n)
            if buffer[0..<n].contains(0x0A) {
                break
            }
        }

        return try? JSONDecoder().decode(IPCResponse.self, from: respData)
    }
}
