import Foundation

/// Loopback TCP server for a line protocol: one request per `\n`-terminated line, one reply line.
///
/// Bound to 127.0.0.1 only. Each client is served on its own thread, so a client that holds its
/// connection open without sending does not delay any other client. The accept loop ends only when
/// the listening socket is closed by `stop()`; every other `accept(2)` failure is retried.
///
/// Foundation-only so `tests/run_tests.sh` compiles it; `ControlServer` supplies the handler.
final class LineSocketServer: @unchecked Sendable {

    /// Maps one trimmed, non-empty request line to its reply (written back with a trailing `\n`).
    /// Invoked on the client's socket thread; calls for different clients run concurrently.
    typealias Handler = @Sendable (String) -> String

    private let requestedPort: UInt16
    private let handler: Handler
    private let lock = NSLock()
    private var listenFD: Int32 = -1

    /// `port` 0 asks the kernel for an ephemeral port; `start()` returns the one bound.
    init(port: UInt16, handler: @escaping Handler) {
        self.requestedPort = port
        self.handler = handler
    }

    /// What the accept loop does with a failed `accept(2)`.
    enum AcceptFailure: Equatable {
        /// The listening socket is gone (closed by `stop()`): leave the loop.
        case stop
        /// Per-connection or signal failure: accept again immediately.
        case retry
        /// Descriptor or buffer exhaustion: accept again after a pause, so the loop does not spin
        /// while the condition lasts.
        case retryAfterPause
    }

    static func classifyAcceptFailure(_ code: Int32) -> AcceptFailure {
        switch code {
        case EBADF, EINVAL, ENOTSOCK:
            return .stop
        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
            return .retryAfterPause
        default:
            return .retry
        }
    }

    /// Binds and listens, then accepts on a background thread. Returns the bound port, or nil when
    /// the socket could not be set up (`errno` holds the cause).
    @discardableResult
    func start() -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian   // 127.0.0.1 only
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let saved = errno
            close(fd)
            errno = saved
            return nil
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in getsockname(fd, sa, &len) }
        }
        let port = named == 0 ? UInt16(bigEndian: actual.sin_port) : requestedPort

        lock.lock(); listenFD = fd; lock.unlock()
        Thread.detachNewThread { [self] in acceptLoop(fd) }
        return port
    }

    /// Closes the listening socket; the accept loop then exits. Connected clients are served until
    /// they close.
    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                let code = errno
                lock.lock(); let open = listenFD == fd; lock.unlock()
                guard open else { return }
                switch Self.classifyAcceptFailure(code) {
                case .stop: return
                case .retry: continue
                case .retryAfterPause: Thread.sleep(forTimeInterval: 0.1); continue
                }
            }
            // A client that drops mid-write makes the next write(2) raise SIGPIPE, whose default
            // disposition terminates the process. SO_NOSIGPIPE makes that write fail with EPIPE.
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [self] in serve(c) }
        }
    }

    /// One client: a reply per line until it closes.
    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 1024)
        var pending = [UInt8]()
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            pending.append(contentsOf: buf[0..<n])
            while let nl = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<nl], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                pending.removeSubrange(...nl)
                if line.isEmpty { continue }
                guard Self.writeAll(fd, Array((handler(line) + "\n").utf8)) else { return }
            }
        }
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            off += n
        }
        return true
    }
}
