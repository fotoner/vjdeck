import Darwin
import XCTest

final class AgentSocketServerTests: XCTestCase {
    /// Short, since a socket path holds 103 bytes and the temporary folder's is long.
    private let path = "/tmp/vjdeck-agent-test-\(getpid())-\(UInt32.random(in: 0..<100_000)).sock"

    override func tearDown() {
        unlink(path)
        super.tearDown()
    }

    /// Sends `request` as it is and reads until the server closes; nil when nothing listens.
    private func exchange(_ request: Data) -> Data? {
        let connection = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(connection) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(connection, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        _ = request.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
        shutdown(connection, SHUT_WR)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = read(connection, &buffer, buffer.count), count > 0 {
            response.append(contentsOf: buffer[..<count])
        }
        return response
    }

    func testAnswersOneLinePerConnectionOnAPrivateSocketAndRemovesItAtTheEnd() throws {
        let server = AgentSocketServer(path: path) { Data("got ".utf8) + $0 }
        try server.start()
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)

        XCTAssertEqual(exchange(Data("one\nignored\n".utf8)), Data("got one\n".utf8))
        XCTAssertEqual(exchange(Data("no newline".utf8)), Data("got no newline\n".utf8))
        XCTAssertEqual(exchange(Data()), Data())
        let long = Data(repeating: UInt8(ascii: "x"), count: 300_000)
        XCTAssertEqual(exchange(long + Data("\n".utf8)), Data("got ".utf8) + long + Data("\n".utf8))

        server.stop()
        XCTAssertNil(exchange(Data("late\n".utf8)))
        XCTAssertNotEqual(lstat(path, &info), 0)
    }

    func testReplacesASocketNobodyAnswersOnButNothingElse() throws {
        // What a crashed app leaves: a bound file with no listener.
        let abandoned = AgentSocketServer(path: path) { $0 }
        try abandoned.start()
        XCTAssertThrowsError(try AgentSocketServer(path: path) { $0 }.start()) {
            XCTAssertEqual($0 as? AgentSocketServer.StartError, .pathOccupied, "a live app keeps its socket")
        }
        abandoned.stop()
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(descriptor)
        let server = AgentSocketServer(path: path) { $0 }
        XCTAssertNoThrow(try server.start())
        XCTAssertEqual(exchange(Data("hi\n".utf8)), Data("hi\n".utf8))
        server.stop()

        try Data("notes".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try AgentSocketServer(path: path) { $0 }.start()) {
            XCTAssertEqual($0 as? AgentSocketServer.StartError, .pathOccupied)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("notes".utf8), "a file is never removed")
    }

    func testRefusesAPathMacOSCannotBind() {
        for path in ["relative.sock", "/tmp/" + String(repeating: "a", count: 99)] {
            XCTAssertThrowsError(try AgentSocketServer(path: path) { $0 }.start()) {
                XCTAssertEqual($0 as? AgentSocketServer.StartError, .pathNotUsable)
            }
        }
    }

    func testStoppingLeavesAFileThatTookItsPath() throws {
        let server = AgentSocketServer(path: path) { $0 }
        try server.start()
        unlink(path)
        try Data("notes".utf8).write(to: URL(fileURLWithPath: path))
        server.stop()
        XCTAssertEqual(FileManager.default.contents(atPath: path), Data("notes".utf8))
        unlink(path)
    }
}
