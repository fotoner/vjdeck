import Darwin
import Foundation

/// The local socket command-line agents talk to: one JSON line in, one JSON line out, then the
/// connection closes. It is a Unix socket file only this user can open, so nothing listens on the
/// network, and the app opens it only when it was launched with a path (`environmentKey`).
final class AgentSocketServer: @unchecked Sendable {
    static let environmentKey = "VJDECK_AGENT_SOCKET"
    static let maximumRequestBytes = 8 * 1024 * 1024
    /// `sockaddr_un.sun_path` holds 104 bytes with its ending zero.
    static let maximumPathBytes = 103
    private static let maximumConnections = 16
    private static let idleTimeout = timeval(tv_sec: 10, tv_usec: 0)

    enum StartError: Error, Equatable {
        case pathNotUsable
        /// Another process listens there, or the path is a file that is not a socket.
        case pathOccupied
        case system(call: String, code: Int32)
    }

    let path: String
    private let respond: @Sendable (Data) async -> Data
    private let acceptQueue = DispatchQueue(label: "com.bada.VJDeck.agent-socket")
    private let connectionQueue = DispatchQueue(label: "com.bada.VJDeck.agent-socket.connections",
                                                attributes: .concurrent)
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    private var openConnections = 0
    /// The socket file this server made, so that stopping leaves alone whatever took its path since.
    private var ownFile: stat?

    init(path: String, respond: @escaping @Sendable (Data) async -> Data) {
        self.path = path
        self.respond = respond
    }

    func start() throws {
        guard path.hasPrefix("/"), path.utf8.count <= Self.maximumPathBytes else { throw StartError.pathNotUsable }
        try removeStaleSocket()

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw StartError.system(call: "socket", code: errno) }
        var address = Self.address(path)
        // Nobody can connect before listen(), so the file is private by the time it answers.
        guard Self.withAddress(&address, { Darwin.bind(listener, $0, $1) }) == 0 else {
            let code = errno
            close(listener)
            throw StartError.system(call: "bind", code: code)
        }
        guard chmod(path, 0o600) == 0, listen(listener, 8) == 0,
              fcntl(listener, F_SETFL, O_NONBLOCK) == 0, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0 else {
            let code = errno
            close(listener)
            unlink(path)
            throw StartError.system(call: "listen", code: code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptConnections(on: listener) }
        source.setCancelHandler { close(listener) }
        let file = Self.file(at: path)
        lock.withLock {
            self.source = source
            ownFile = file
        }
        source.resume()
    }

    func stop() {
        let (source, ownFile) = lock.withLock {
            defer { self.source = nil }
            return (self.source, self.ownFile)
        }
        guard let source else { return }
        source.cancel()
        if let ownFile, let file = Self.file(at: path), file.st_ino == ownFile.st_ino, file.st_dev == ownFile.st_dev {
            unlink(path)
        }
    }

    private static func file(at path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    /// A socket file left by an app that crashed is removed; one that still answers is not.
    private func removeStaleSocket() throws {
        guard let info = Self.file(at: path) else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK else { throw StartError.pathOccupied }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw StartError.system(call: "socket", code: errno) }
        defer { close(probe) }
        var address = Self.address(path)
        let answers = Self.withAddress(&address) { Darwin.connect(probe, $0, $1) } == 0
        guard !answers, errno == ECONNREFUSED else { throw StartError.pathOccupied }
        unlink(path)
    }

    private func acceptConnections(on listener: Int32) {
        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            var user = uid_t()
            var group = gid_t()
            guard getpeereid(connection, &user, &group) == 0, user == getuid(), beginConnection() else {
                close(connection)
                continue
            }
            var enabled: Int32 = 1
            var timeout = Self.idleTimeout
            // An accepted socket takes O_NONBLOCK from its listener on macOS; reads here wait.
            _ = fcntl(connection, F_SETFL, 0)
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            connectionQueue.async { [self] in serve(connection) }
        }
    }

    private func serve(_ connection: Int32) {
        guard let request = Self.readLine(from: connection) else {
            finish(connection)
            return
        }
        Task { [self] in
            var response = await respond(request)
            response.append(UInt8(ascii: "\n"))
            connectionQueue.async { [self, response] in
                Self.write(response, to: connection)
                finish(connection)
            }
        }
    }

    private func beginConnection() -> Bool {
        lock.withLock {
            guard openConnections < Self.maximumConnections else { return false }
            openConnections += 1
            return true
        }
    }

    private func finish(_ connection: Int32) {
        close(connection)
        lock.withLock { openConnections -= 1 }
    }

    /// The bytes up to the first newline, or up to the end of the stream. Nil when the client sent
    /// nothing, stalled, or sent too much.
    private static func readLine(from connection: Int32) -> Data? {
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(connection, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return request.isEmpty ? nil : request }
            if let end = buffer[..<count].firstIndex(of: UInt8(ascii: "\n")) {
                request.append(contentsOf: buffer[..<end])
                return request.count <= maximumRequestBytes ? request : nil
            }
            request.append(contentsOf: buffer[..<count])
            guard request.count <= maximumRequestBytes else { return nil }
        }
    }

    private static func write(_ data: Data, to connection: Int32) {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(connection, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    private static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8.prefix(maximumPathBytes)) }
        return address
    }

    private static func withAddress(_ address: inout sockaddr_un,
                                    _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
