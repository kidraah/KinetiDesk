// KinetiServices — UNIX-domain-socket IPC between KinetiDesk.app (server) and `kdesk` (client).
//
// Wire protocol (see ServiceProtocols.swift): the client writes ONE JSON `IPCRequest` + "\n",
// reads ONE JSON `IPCResponse` + "\n", and closes. Dates use `JSONEncoder.kineti`.
import Foundation
import KinetiModels

// MARK: - Errors

public enum IPCError: Error, LocalizedError, Sendable, Equatable {
    /// The socket is missing or nothing is listening on it.
    case appNotRunning
    case timeout
    case protocolError(String)
    case pathTooLong(String)
    case addressInUse
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .appNotRunning: "KinetiDesk.app is not running"
        case .timeout: "KinetiDesk.app did not answer in time"
        case .protocolError(let m): "Protocol error: \(m)"
        case .pathTooLong(let p): "Socket path is too long for a UNIX socket (max 103 bytes): \(p)"
        case .addressInUse: "Another KinetiDesk instance is already listening on the socket"
        case .io(let m): "Socket error: \(m)"
        }
    }
}

// MARK: - Low-level helpers

private enum Sock {
    static let maxRequestBytes = 1_048_576
    static let maxResponseBytes = 32 * 1_048_576

    static func address(_ path: String) throws -> (sockaddr_un, socklen_t) {
        let bytes = Array(path.utf8)
        guard bytes.count <= 103 else { throw IPCError.pathTooLong(path) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        addr.sun_len = UInt8(length)
        return (addr, length)
    }

    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.io("socket(): \(String(cString: strerror(errno)))") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    static func setTimeout(_ fd: Int32, _ option: Int32, _ seconds: TimeInterval) {
        let clamped = max(seconds, 0.001)
        var tv = timeval(tv_sec: Int(clamped), tv_usec: Int32((clamped - floor(clamped)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Connect, honouring `deadline`. Throws `.appNotRunning` when nothing is there to answer.
    static func connect(path: String, deadline: Date) throws -> Int32 {
        let (addr, length) = try address(path)
        let fd = try makeSocket()
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var a = addr
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        if rc != 0 {
            let err = errno
            if err == EINPROGRESS || err == EAGAIN {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ms = Int32(max(1, min(deadline.timeIntervalSinceNow * 1000, 60_000)))
                let ready = poll(&pfd, 1, ms)
                if ready == 0 { close(fd); throw IPCError.timeout }
                var soError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
                if soError != 0 { close(fd); throw classify(soError) }
            } else {
                close(fd)
                throw classify(err)
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    private static func classify(_ err: Int32) -> IPCError {
        switch err {
        case ENOENT, ECONNREFUSED, ENOTSOCK, ENOTDIR, EACCES, ECONNRESET: .appNotRunning
        case ETIMEDOUT: .timeout
        default: .io("connect(): \(String(cString: strerror(err)))")
        }
    }

    /// Read until "\n" (exclusive) or EOF.
    static func readLine(_ fd: Int32, maxBytes: Int, deadline: Date) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw IPCError.timeout }
            setTimeout(fd, SO_RCVTIMEO, remaining)
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(contentsOf: buffer[0..<n])
                if let nl = data.firstIndex(of: 0x0A) { return data.subdata(in: data.startIndex..<nl) }
                if data.count > maxBytes { throw IPCError.protocolError("message exceeds \(maxBytes) bytes") }
            } else if n == 0 {
                return data
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                throw IPCError.timeout
            } else if errno == ECONNRESET {
                throw IPCError.appNotRunning
            } else {
                throw IPCError.io("read(): \(String(cString: strerror(errno)))")
            }
        }
    }

    static func writeAll(_ fd: Int32, _ data: Data, deadline: Date) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { throw IPCError.timeout }
                setTimeout(fd, SO_SNDTIMEO, remaining)
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n > 0 { offset += n }
                else if n < 0 && errno == EINTR { continue }
                else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw IPCError.timeout }
                else { throw IPCError.io("write(): \(String(cString: strerror(errno)))") }
            }
        }
    }
}

// MARK: - Client

public struct IPCClient: IPCClienting {
    public let socketURL: URL

    public init(socketURL: URL = KinetiPaths.socket) { self.socketURL = socketURL }

    public func send(_ request: IPCRequest, timeout: TimeInterval) throws -> IPCResponse {
        let deadline = Date().addingTimeInterval(max(timeout, 0.05))
        let path = socketURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            // Still validate the length so a bad path reports clearly instead of "not running".
            _ = try Sock.address(path)
            throw IPCError.appNotRunning
        }
        let fd = try Sock.connect(path: path, deadline: deadline)
        defer { close(fd) }

        var payload = try JSONEncoder.kineti.encode(request)
        payload.append(0x0A)
        do { try Sock.writeAll(fd, payload, deadline: deadline) }
        catch IPCError.io(let m) where m.contains("Broken pipe") { throw IPCError.appNotRunning }

        let line = try Sock.readLine(fd, maxBytes: Sock.maxResponseBytes, deadline: deadline)
        guard !line.isEmpty else { throw IPCError.protocolError("the app closed the connection without replying") }
        let response: IPCResponse
        do { response = try JSONDecoder.kineti.decode(IPCResponse.self, from: line) }
        catch { throw IPCError.protocolError("unreadable response (\(error.localizedDescription))") }
        guard response.requestID == request.id else { throw IPCError.protocolError("response id does not match the request") }
        return response
    }
}

// MARK: - Server

public final class IPCServer: IPCServing, @unchecked Sendable {
    public let socketURL: URL

    private let lock = NSLock()
    private var running = false
    private var finished: DispatchSemaphore?
    private var inFlight = 0
    private let maxInFlight = 32
    private static let readBudget: TimeInterval = 5
    private static let writeBudget: TimeInterval = 15

    public init(socketURL: URL = KinetiPaths.socket) { self.socketURL = socketURL }

    deinit { stop() }

    public func start(handler: any IPCRequestHandler) throws {
        lock.lock()
        defer { lock.unlock() }
        if running { return }

        let path = socketURL.path
        let (addr, length) = try Sock.address(path)
        try KinetiPaths.ensureDirectory(socketURL.deletingLastPathComponent())

        if FileManager.default.fileExists(atPath: path) {
            // A live listener means another instance owns the socket; anything else is stale.
            if let probe = try? Sock.connect(path: path, deadline: Date().addingTimeInterval(0.5)) {
                close(probe)
                throw IPCError.addressInUse
            }
            unlink(path)
        }

        let fd = try Sock.makeSocket()
        var a = addr
        let bound = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw IPCError.io("bind(): \(message)")
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd); unlink(path)
            throw IPCError.io("listen(): \(message)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let done = DispatchSemaphore(value: 0)
        finished = done
        running = true
        Thread.detachNewThread { [self] in
            acceptLoop(listenFD: fd, path: path, handler: handler)
            done.signal()
        }
    }

    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        let done = finished
        finished = nil
        lock.unlock()
        _ = done?.wait(timeout: .now() + 3)
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func acceptLoop(listenFD: Int32, path: String, handler: any IPCRequestHandler) {
        defer {
            close(listenFD)
            unlink(path)
        }
        while isRunning {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 200)
            if ready <= 0 { continue }
            let client = accept(listenFD, nil, nil)
            if client < 0 { continue }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)

            lock.lock()
            let accepted = inFlight < maxInFlight
            if accepted { inFlight += 1 }
            lock.unlock()
            guard accepted else {
                Self.reply(client, IPCResponse(requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
                                               ok: false, message: "KinetiDesk is busy — try again"))
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                handleConnection(client, handler: handler)
            }
        }
    }

    private func finishConnection() {
        lock.lock()
        inFlight -= 1
        lock.unlock()
    }

    private func handleConnection(_ fd: Int32, handler: any IPCRequestHandler) {
        let nilID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        let line: Data
        do {
            line = try Sock.readLine(fd, maxBytes: Sock.maxRequestBytes, deadline: Date().addingTimeInterval(Self.readBudget))
        } catch {
            let text = (error as? IPCError)?.errorDescription ?? error.localizedDescription
            Self.reply(fd, IPCResponse(requestID: nilID, ok: false, message: text))
            finishConnection()
            return
        }
        guard !line.isEmpty, let request = try? JSONDecoder.kineti.decode(IPCRequest.self, from: line) else {
            Self.reply(fd, IPCResponse(requestID: nilID, ok: false, message: "Malformed request"))
            finishConnection()
            return
        }
        Task.detached { [self] in
            let response = await handler.handle(request)
            Self.reply(fd, response)
            finishConnection()
        }
    }

    /// Write one response line and close the connection.
    private static func reply(_ fd: Int32, _ response: IPCResponse) {
        defer { close(fd) }
        guard var data = try? JSONEncoder.kineti.encode(response) else { return }
        data.append(0x0A)
        try? Sock.writeAll(fd, data, deadline: Date().addingTimeInterval(writeBudget))
    }
}
