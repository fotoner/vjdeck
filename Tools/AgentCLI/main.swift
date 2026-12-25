// vjdeckctl: commands for an agent that helps prepare and run a show with VJDeck.
//
// It talks to one VJDeck, the one launched with VJDECK_AGENT_SOCKET=<path>, through that socket.
// Build it with Tools/AgentCLI/build.sh. SKILL.md tells an agent how to work with it.
import Darwin
import Foundation

let usage = """
usage: vjdeckctl [--socket PATH] [--json] COMMAND

  playlist list                         every playlist, with its ID
  playlist show ID|NAME                 a playlist's items, and whether their files exist
  playlist create NAME [--items FILE]   a new playlist from JSON (standard input without --items):
                                        [{"path": "/a.mp4", "title": "optional"}, {"itemID": "…"}]
  status                                decks, Master Output, playlist library
  deck load NUMBER ITEM-ID|FILE [--timeout SECONDS]
                                        puts media on a deck the audience cannot see; does not play

The socket is --socket, or VJDECK_AGENT_SOCKET.
exit status: 0 done, 1 VJDeck refused or failed, 2 wrong usage, 3 no VJDeck on the socket
"""

enum ExitCode: Int32 {
    case done = 0, refused, usage, notConnected
}

struct Failure: Error {
    let exitCode: ExitCode
    let code: String
    let message: String

    static func usage(_ message: String) -> Failure { Failure(exitCode: .usage, code: "usage", message: message) }
    static func notConnected(_ message: String) -> Failure {
        Failure(exitCode: .notConnected, code: "not_connected", message: message)
    }
}

var arguments = Array(CommandLine.arguments.dropFirst())

func takeFlag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func takeOption(_ name: String) throws -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard index + 1 < arguments.count else { throw Failure.usage("\(name) needs a value.") }
    defer { arguments.removeSubrange(index...(index + 1)) }
    return arguments[index + 1]
}

func absolutePath(_ path: String) -> String {
    URL(fileURLWithPath: path).standardizedFileURL.path
}

// MARK: - Request

/// The items with their relative paths made absolute: VJDeck does not know this folder.
func readItems(from file: String?) throws -> [Any] {
    let data: Data
    if let file, file != "-" {
        guard let contents = FileManager.default.contents(atPath: file) else {
            throw Failure.usage("\(file) cannot be read.")
        }
        data = contents
    } else {
        data = FileHandle.standardInput.readDataToEndOfFile()
    }
    guard let items = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
        throw Failure.usage("The items must be a JSON list.")
    }
    return items.map { item in
        guard var item = item as? [String: Any], let path = item["path"] as? String else { return item }
        item["path"] = absolutePath(path)
        return item
    }
}

func parseCommand() throws -> (command: String, arguments: [String: Any]) {
    let itemsFile = try takeOption("--items")
    let timeout = try takeOption("--timeout")
    if let option = arguments.first(where: { $0.hasPrefix("--") }) { throw Failure.usage("Unknown option \(option).") }
    let words = arguments
    let command = words.prefix(2).joined(separator: ".")
    guard itemsFile == nil || command == "playlist.create" else {
        throw Failure.usage("--items goes with playlist create.")
    }
    guard timeout == nil || command == "deck.load" else { throw Failure.usage("--timeout goes with deck load.") }

    switch (command, words.count) {
    case ("status", 1), ("playlist.list", 2):
        return (command, [:])
    case ("playlist.show", 3):
        return (command, ["playlist": words[2]])
    case ("playlist.create", 3):
        return (command, ["name": words[2], "items": try readItems(from: itemsFile)])
    case ("deck.load", 4):
        guard let deck = Int(words[2]) else { throw Failure.usage("The deck must be a number.") }
        var load: [String: Any] = ["deck": deck]
        if UUID(uuidString: words[3]) != nil { load["itemID"] = words[3] } else { load["path"] = absolutePath(words[3]) }
        if let timeout {
            guard let seconds = Double(timeout), seconds > 0 else { throw Failure.usage("--timeout needs seconds.") }
            load["timeoutSeconds"] = seconds
        }
        return (command, load)
    default:
        throw Failure.usage(words.isEmpty ? "No command." : "Unknown command: \(words.joined(separator: " ")).")
    }
}

// MARK: - Socket

func send(_ request: Data, to path: String) throws -> Data {
    var address = sockaddr_un()
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw Failure.usage("The socket path is longer than macOS allows (103 bytes).")
    }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

    let connection = socket(AF_UNIX, SOCK_STREAM, 0)
    guard connection >= 0 else { throw Failure.notConnected(String(cString: strerror(errno))) }
    defer { close(connection) }
    var enabled: Int32 = 1
    // Longer than the longest deck load VJDeck allows, so its own answer comes first.
    var patience = timeval(tv_sec: 150, tv_usec: 0)
    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(connection, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        throw Failure.notConnected("No VJDeck answers on \(path): \(String(cString: strerror(errno))).")
    }

    let line = request + Data("\n".utf8)
    try line.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = write(connection, bytes.baseAddress! + offset, bytes.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure.notConnected("VJDeck closed the connection.") }
            offset += count
        }
    }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = read(connection, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw Failure.notConnected("VJDeck did not answer in time.") }
        if count == 0 { break }
        response.append(contentsOf: buffer[..<count])
    }
    return response
}

// MARK: - Output

func text(_ value: Any?) -> String {
    switch value {
    case nil, is NSNull: return "-"
    case let value as String: return value
    case let value as NSNumber:
        return CFGetTypeID(value) == CFBooleanGetTypeID() ? (value.boolValue ? "yes" : "no") : "\(value)"
    default: return "\(value!)"
    }
}

func describe(_ deck: [String: Any]) -> String {
    let media = deck["media"] as? [String: Any]
    let blockers = (deck["blockers"] as? [[String: Any]] ?? []).map { text($0["code"]) }
    let input = deck["input"] as? String ?? "none"
    let title = media.map { text($0["title"]) } ?? (input == "none" ? "empty" : "\(input) \(text(deck["inputName"]))")
    return "deck \(text(deck["number"])): \(title), \(text(deck["playing"]) == "yes" ? "playing" : "not playing") "
        + "\(text(deck["positionSeconds"]))/\(text(deck["durationSeconds"])) s, on Master \(text(deck["masterShare"])), "
        + (blockers.isEmpty ? "free to load" : "not free: \(blockers.joined(separator: ", "))")
}

func printText(_ command: String, _ result: [String: Any]) {
    switch command {
    case "playlist.list":
        for playlist in result["playlists"] as? [[String: Any]] ?? [] {
            print([playlist["id"], playlist["kind"], playlist["itemCount"], playlist["group"], playlist["name"]]
                .map(text).joined(separator: "\t"))
        }
    case "playlist.show":
        for item in result["items"] as? [[String: Any]] ?? [] {
            let state = text(item["markedMissing"]) == "yes" ? "marked-missing"
                : text(item["fileExists"]) == "no" ? "no-file" : item["webURL"] is String ? "web" : "ok"
            print([text(item["id"]), state, text(item["title"]), text(item["path"])].joined(separator: "\t"))
        }
    case "playlist.create":
        print("created \(text(result["name"])) (\(text(result["id"]))) with \(text(result["itemCount"])) items")
        for warning in result["warnings"] as? [[String: Any]] ?? [] {
            print("warning: \(text(warning["reason"])): \(text(warning["title"]))")
        }
    case "deck.load":
        print(describe(result["deck"] as? [String: Any] ?? [:]))
        if let replaced = result["replaced"] as? [String: Any] { print("replaced \(text(replaced["title"]))") }
    default:
        for deck in result["decks"] as? [[String: Any]] ?? [] { print(describe(deck)) }
        for part in ["master", "library"] {
            let values = result[part] as? [String: Any] ?? [:]
            print("\(part): " + values.keys.sorted().map { key in
                "\(key)=" + ((values[key] as? [Any]).map { $0.map(text).joined(separator: "+") } ?? text(values[key]))
            }.joined(separator: " "))
        }
    }
}

// MARK: - Main

if takeFlag("--help") || takeFlag("-h") {
    print(usage)
    exit(ExitCode.done.rawValue)
}
let wantsJSON = takeFlag("--json")

do {
    let socketOption = try takeOption("--socket")
    let (command, commandArguments) = try parseCommand()
    guard let socketPath = socketOption ?? ProcessInfo.processInfo.environment["VJDECK_AGENT_SOCKET"],
          !socketPath.isEmpty else {
        throw Failure.usage("Name the socket with --socket or VJDECK_AGENT_SOCKET.")
    }
    let request = try JSONSerialization.data(withJSONObject: ["command": command, "arguments": commandArguments])
    let response = try send(request, to: absolutePath(socketPath))
    guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any] else {
        throw Failure.notConnected("VJDeck closed the connection without an answer.")
    }
    let succeeded = object["ok"] as? Bool == true
    if wantsJSON {
        print(String(decoding: response, as: UTF8.self).trimmingCharacters(in: .newlines))
    } else if succeeded {
        printText(command, object["result"] as? [String: Any] ?? [:])
    } else {
        let error = object["error"] as? [String: Any] ?? [:]
        FileHandle.standardError.write(Data("\(text(error["code"])): \(text(error["message"]))\n".utf8))
    }
    exit(succeeded ? ExitCode.done.rawValue : ExitCode.refused.rawValue)
} catch let failure as Failure {
    if wantsJSON {
        let body: [String: Any] = ["ok": false, "error": ["code": failure.code, "message": failure.message]]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    } else {
        FileHandle.standardError.write(Data("\(failure.code): \(failure.message)\n".utf8))
        if failure.exitCode == .usage { FileHandle.standardError.write(Data((usage + "\n").utf8)) }
    }
    exit(failure.exitCode.rawValue)
}
