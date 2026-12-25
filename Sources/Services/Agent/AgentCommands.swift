import Foundation

/// A command that could not be done, as the agent sees it: a stable code, a sentence, and the facts
/// needed to act on it.
struct AgentCommandError: Error {
    let code: String
    let message: String
    var details: [String: Any] = [:]

    static func invalid(_ message: String) -> AgentCommandError {
        AgentCommandError(code: "invalid_request", message: message)
    }
}

/// Answers the agent socket: reads playlists and what the decks and Master Output do, adds new
/// playlists, and puts media on a deck nobody in the audience sees. It never plays and never edits an
/// existing playlist; History notes what it loads, as it does every load.
@MainActor
final class AgentCommands {
    private let playlists: PlaylistViewModel
    private let master: MasterOutputViewModel
    private let miniDecks: MiniDeckRegistry
    private let syncState: @MainActor (Int) -> SyncState?
    private let cueDecks: @MainActor () -> Set<Int>
    private let probeDuration: @Sendable (URL) -> Double?

    nonisolated static let defaultTimeout: Double = 30

    init(playlists: PlaylistViewModel, master: MasterOutputViewModel, miniDecks: MiniDeckRegistry? = nil,
         syncState: @escaping @MainActor (Int) -> SyncState?, cueDecks: @escaping @MainActor () -> Set<Int> = { [] },
         probeDuration: @escaping @Sendable (URL) -> Double? = { MediaDurationProbe.duration(of: $0) }) {
        self.playlists = playlists
        self.master = master
        self.miniDecks = miniDecks ?? .shared
        self.syncState = syncState
        self.cueDecks = cueDecks
        self.probeDuration = probeDuration
    }

    /// `{"command": …, "arguments": {…}}` in, `{"ok": true, "result": …}` or
    /// `{"ok": false, "error": {"code", "message", …}}` out.
    func respond(to request: Data) async -> Data {
        var response: [String: Any]
        do {
            guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
                  let command = object["command"] as? String else {
                throw AgentCommandError.invalid("The request is not a JSON object with a command.")
            }
            let result = try await run(command, Arguments(values: object["arguments"] as? [String: Any] ?? [:]))
            response = ["ok": true, "result": result]
        } catch let error as AgentCommandError {
            var body = error.details
            body["code"] = error.code
            body["message"] = error.message
            response = ["ok": false, "error": body]
        } catch {
            response = ["ok": false, "error": ["code": "internal", "message": error.localizedDescription]]
        }
        return (try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data(#"{"error":{"code":"internal","message":"The answer could not be encoded."},"ok":false}"#.utf8)
    }

    private func run(_ command: String, _ arguments: Arguments) async throws -> [String: Any] {
        switch command {
        case "playlist.list": return listPlaylists()
        case "playlist.show": return try await showPlaylist(arguments)
        case "playlist.create": return try await createPlaylist(arguments)
        case "status": return status()
        case "deck.load": return try await loadDeck(arguments)
        default: throw AgentCommandError(code: "unknown_command", message: "There is no command \(command).")
        }
    }

    /// Reads the disk off the main thread. A drive that does not answer in time ends the command, whose
    /// late answer then changes nothing.
    private func readDisk<Value>(until deadline: ContinuousClock.Instant,
                                 _ read: @escaping @Sendable () -> Value) async throws -> Value {
        let answer = DiskAnswer<Value>()
        diskQueue.addOperation {
            // Nobody waits for a read that got its turn too late.
            if ContinuousClock.now < deadline { answer.set(read()) }
        }
        while ContinuousClock.now < deadline {
            if let value = answer.value { return value }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Self.timedOut
    }

    private static var timedOut: AgentCommandError {
        AgentCommandError(code: "timeout", message: "The disk took too long to answer. Nothing changed.")
    }

    /// Few at a time: reads stuck on a dead drive must not take the threads the rest of the app needs.
    private let diskQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private final class DiskAnswer<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        var value: Value? { lock.withLock { stored } }
        func set(_ value: Value) { lock.withLock { stored = value } }
    }

    private static func deadline(after seconds: Double = defaultTimeout) -> ContinuousClock.Instant {
        ContinuousClock.now.advanced(by: .seconds(seconds))
    }

    // MARK: - Reading playlists

    private struct ListedPlaylist {
        let playlist: Playlist
        let kind: String
        var group: PlaylistGroup?
    }

    /// ALL first, then the sidebar's order.
    private func listedPlaylists() -> [ListedPlaylist] {
        let library = playlists.library
        var listed = [ListedPlaylist(playlist: playlists.allPlaylist, kind: "all")]
        for entry in library.sidebarItems {
            switch entry {
            case .playlist(let id):
                if let playlist = library.playlists[id] { listed.append(ListedPlaylist(playlist: playlist, kind: "user")) }
            case .group(let id):
                guard let group = library.groups[id] else { continue }
                let kind = library.isHistoryGroup(id) ? "history" : "user"
                listed += group.playlistIDs.compactMap { library.playlists[$0] }
                    .map { ListedPlaylist(playlist: $0, kind: kind, group: group) }
            }
        }
        return listed
    }

    private static func describe(_ listed: ListedPlaylist) -> [String: Any] {
        ["id": listed.playlist.id.uuidString, "name": listed.playlist.name, "kind": listed.kind,
         "group": listed.group?.name ?? NSNull(), "itemCount": listed.playlist.items.count]
    }

    private func listPlaylists() -> [String: Any] {
        ["playlists": listedPlaylists().map(Self.describe)]
    }

    private func showPlaylist(_ arguments: Arguments) async throws -> [String: Any] {
        let wanted = try arguments.string("playlist")
        let listed = listedPlaylists()
        let matches: [ListedPlaylist]
        if let id = UUID(uuidString: wanted) {
            matches = listed.filter { $0.playlist.id == id }
        } else {
            matches = listed.filter { $0.playlist.name == wanted }
        }
        guard let match = matches.first else {
            throw AgentCommandError(code: "playlist_not_found", message: "There is no playlist \(wanted).")
        }
        guard matches.count == 1 else {
            throw AgentCommandError(code: "ambiguous_playlist", message: "Several playlists are named \(wanted). Use an ID.",
                                    details: ["candidates": matches.map(Self.describe)])
        }
        let items = match.playlist.items
        let locations = try await readDisk(until: Self.deadline()) { items.map(AgentMediaLocation.init) }
        var result = Self.describe(match)
        result["items"] = zip(items, locations).map { item, location in
            [
                "id": item.id.uuidString,
                "title": item.displayTitle,
                "path": location.path ?? NSNull(),
                "fileExists": location.exists,
                "markedMissing": location.markedMissing,
                "webURL": item.webSourceURL?.absoluteString ?? NSNull(),
            ] as [String: Any]
        }
        return result
    }

    // MARK: - Adding a playlist

    private enum NewItem {
        case file(index: Int, url: URL, title: String?)
        case existing(PlaylistItem)
    }

    private func createPlaylist(_ arguments: Arguments) async throws -> [String: Any] {
        let name = try arguments.string("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AgentCommandError.invalid("The playlist needs a name.") }
        guard let entries = arguments.values["items"] as? [[String: Any]], !entries.isEmpty else {
            throw AgentCommandError.invalid("items must be a list with at least one item.")
        }

        let library = playlists.library
        let known = Dictionary(library.playlists.values.flatMap(\.items).map { ($0.id, $0) }) { first, _ in first }
        var problems: [[String: Any]] = []
        var wanted: [NewItem] = []
        for (index, entry) in entries.enumerated() {
            let title = entry["title"] as? String
            switch (entry["path"] as? String, entry["itemID"] as? String) {
            case (let path?, nil):
                guard path.hasPrefix("/") else { throw AgentCommandError.invalid("Item \(index + 1): the path must be absolute.") }
                wanted.append(.file(index: index, url: URL(fileURLWithPath: path), title: title))
            case (nil, let id?):
                guard let item = UUID(uuidString: id).flatMap({ known[$0] }) else {
                    problems.append(["index": index, "itemID": id, "reason": "unknown_item"])
                    continue
                }
                var copy = item.duplicated()
                if let title, !title.isEmpty { copy.fileName = title }
                wanted.append(.existing(copy))
            default:
                throw AgentCommandError.invalid("Item \(index + 1) needs either path or itemID.")
            }
        }

        let (items, missing, warnings) = try await readDisk(until: Self.deadline()) {
            [wanted] () -> ([PlaylistItem], [[String: Any]], [[String: Any]]) in
            var items: [PlaylistItem] = [], missing: [[String: Any]] = [], warnings: [[String: Any]] = []
            for entry in wanted {
                switch entry {
                case .file(let index, let url, let title):
                    if AgentMediaLocation.isFile(url.path), let item = try? PlaylistItem(url: url, displayName: title) {
                        items.append(item)
                    } else {
                        missing.append(["index": index, "path": url.path, "reason": "file_not_found"])
                    }
                case .existing(let item):
                    let location = AgentMediaLocation(item)
                    let reason = item.webSourceURL != nil ? "web_item" : location.markedMissing ? "marked_missing"
                        : location.exists ? nil : "file_not_found"
                    if let reason {
                        warnings.append(["title": item.displayTitle, "path": location.path ?? NSNull(), "reason": reason])
                    }
                    items.append(item)
                }
            }
            // ALL needs to know where each one is, and would look on the main thread.
            for item in items {
                let path = AgentMediaLocation(item).path
                PlaylistItemLocationCache.shared.update(path.map { URL(fileURLWithPath: $0, isDirectory: false) }, for: item)
            }
            return (items, missing, warnings)
        }
        problems = (problems + missing).sorted { ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0) }
        guard problems.isEmpty else {
            throw AgentCommandError(code: "items_not_found", message: "Nothing was created: some items were not found.",
                                    details: ["items": problems])
        }

        do {
            let playlist = try playlists.addPlaylist(named: name, items: items)
            return ["id": playlist.id.uuidString, "name": playlist.name, "itemCount": playlist.items.count,
                    "warnings": warnings]
        } catch PlaylistViewModel.AddPlaylistError.readOnly {
            throw AgentCommandError(code: "library_read_only",
                                    message: "VJDeck stopped saving its playlists, so none can be added.")
        } catch PlaylistViewModel.AddPlaylistError.notSaved {
            throw AgentCommandError(code: "save_failed", message: "The playlist could not be saved. Nothing changed.")
        }
    }

    // MARK: - Status

    private func status() -> [String: Any] {
        let snapshot = masterSnapshot()
        let shares = DeckLoadGuard.masterShares(snapshot, openDecks: openDecks)
        let stack = snapshot.layerStack
        return [
            "decks": playlists.sortedDeckNumbers.compactMap { number in
                playlists.activeDecks[number].map { describe($0, number: number, share: shares[number] ?? 0) }
            },
            "master": [
                "on": snapshot.isOn,
                "fullscreen": master.isFullscreen,
                "opacity": rounded(snapshot.opacity),
                "deckA": snapshot.deckA ?? NSNull(),
                "deckB": snapshot.deckB ?? NSNull(),
                // 0 shows only A, 1 only B.
                "crossfade": rounded(snapshot.crossfade),
                "layersMode": stack.isEnabled,
                "abMixVisible": !stack.isEnabled || stack.isABMixerEffectivelyVisible,
                "visibleLayers": stack.isEnabled
                    ? stack.activeRegularDeckNumbers().sorted().map { MiniDeckNumbers.title(for: $0) } : [],
            ] as [String: Any],
            "library": ["readOnly": playlists.isLibraryReadOnly,
                        "message": playlists.persistenceErrorMessage ?? NSNull()] as [String: Any],
        ]
    }

    private func describe(_ player: PlayerViewModel, number: Int, share: Double) -> [String: Any] {
        let blockers = blockers(for: player, number: number)
        let input = player.syphonInputActive ? "syphon" : player.browserInputActive ? "browser"
            : player.isVideoLoaded ? "file" : "none"
        let inputName: String? = player.syphonInputActive ? player.syphonInputServerName
            : player.browserInputActive ? player.browserInputTitle : nil
        return [
            "number": number,
            "input": input,
            "inputName": inputName ?? NSNull(),
            "media": media(on: player) ?? NSNull(),
            "changingMedia": player.isChangingMedia,
            "playing": isPlaying(player),
            "positionSeconds": rounded(player.currentTimeSeconds),
            "durationSeconds": rounded(player.durationSeconds),
            "muted": player.isMuted,
            "volume": rounded(player.volume),
            "sync": Self.name(of: syncState(number)),
            "locked": player.isMediaLoadLocked,
            // How much of the deck Master Output shows, 0 to 1.
            "masterShare": rounded(share),
            "canLoad": blockers.isEmpty,
            "blockers": blockers.map { ["code": $0.code, "message": $0.message] },
        ]
    }

    private func media(on player: PlayerViewModel) -> [String: Any]? {
        guard player.isVideoLoaded, let url = player.loadedVideoURL else { return nil }
        return ["title": player.videoTitle, "path": url.path,
                "kind": player.isPDF ? "pdf" : player.isStillImage ? "image" : "video",
                "webURL": player.loadedWebSourceURL?.absoluteString ?? NSNull()]
    }

    private static func name(of state: SyncState?) -> String {
        switch state {
        case nil, .idle: return "off"
        case .listening: return "listening"
        case .synced: return "synced"
        case .outsideRange: return "outside_range"
        case .resyncing: return "resyncing"
        case .failed: return "failed"
        }
    }

    private func rounded<Value: BinaryFloatingPoint>(_ value: Value) -> Double {
        let value = Double(value)
        return value.isFinite ? (value * 1000).rounded() / 1000 : 0
    }

    // MARK: - What a deck's load would show

    /// Decks and mini decks: both can be on Master's layers and both run effects.
    private var allDecks: [Int: PlayerViewModel] {
        playlists.activeDecks.merging(miniDecks.decks) { deck, _ in deck }
    }

    private var openDecks: Set<Int> { Set(allDecks.keys) }

    private func masterSnapshot() -> DeckLoadGuard.Master {
        DeckLoadGuard.Master(
            isOn: master.isActive, opacity: master.masterOpacity,
            nextOpacity: master.value(of: .masterOpacity, afterWait: true),
            deckA: master.deckA, deckB: master.deckB, crossfade: master.crossfade, fadeTargets: master.fadeTargets,
            layerStack: master.layerStack, nextLayerStack: master.nextLayerStack,
            transparentDecks: Set(allDecks.filter { Self.hasGaps($0.value) }.keys)
        )
    }

    /// A keyer cuts them into a picture, and effects such as Title draw on an empty deck without one.
    private static func hasGaps(_ player: PlayerViewModel) -> Bool {
        let isEmpty = !player.isVideoLoaded && !player.syphonInputActive && !player.browserInputActive
        return player.drawnFX.producesAlpha || (player.drawnFX.drawsAlone && isEmpty)
    }

    /// A nudge held on a paused deck moves its picture while the deck still says it is paused.
    private func isPlaying(_ player: PlayerViewModel) -> Bool {
        player.playbackState == .playing || player.activeNudgeRate != nil
    }

    private func blockers(for player: PlayerViewModel, number: Int) -> [DeckLoadGuard.Blocker] {
        let readers = allDecks.sorted { $0.key < $1.key }.map { number, player in
            DeckLoadGuard.Reader(deck: number, name: MiniDeckNumbers.title(for: number),
                                 sourceDecks: player.drawnFX.sourceDecks)
        } + [DeckLoadGuard.Reader(deck: nil, name: "Master", sourceDecks: master.drawnFX.sourceDecks)]
        let deck = DeckLoadGuard.Deck(
            number: number,
            hasSyphonClients: player.syphonService?.hasClients == true,
            isPlaying: isPlaying(player),
            isChangingMedia: player.isChangingMedia,
            isLocked: player.isMediaLoadLocked,
            hasLiveInput: player.syphonInputActive || player.browserInputActive,
            hasCueFile: cueDecks().contains(number)
        )
        return DeckLoadGuard.blockers(for: deck, master: masterSnapshot(), readers: readers, openDecks: openDecks)
    }

    // MARK: - Loading a deck

    private func loadDeck(_ arguments: Arguments) async throws -> [String: Any] {
        guard let number = arguments.values["deck"] as? Int else { throw AgentCommandError.invalid("deck must be a number.") }
        let timeout = min(max(arguments.values["timeoutSeconds"] as? Double ?? Self.defaultTimeout, 1), 120)
        let deadline = Self.deadline(after: timeout)

        // Refuse before touching the disk, so an answer in the middle of a show comes at once.
        let player = try openDeck(number)
        try refuseIfBlocked(player, number: number)
        let loadBefore = player.currentLoadID()

        let (item, url) = try await loadSource(arguments, deadline: deadline)
        try await checkLength(of: url, deadline: deadline)

        // The person at the deck may have used it meanwhile. The deck asks once more after its own last
        // look at the disk, and nothing comes between this answer and the new media.
        let replaced = media(on: player)
        let started = try player.loadCheckedMedia(url: url, displayTitle: item?.displayTitle, playlistItemID: item?.id) {
            guard try openDeck(number) === player else {
                throw AgentCommandError(code: "superseded", message: "Deck \(number) was closed and opened again.")
            }
            guard player.currentLoadID() == loadBefore, !player.isChangingMedia else {
                throw AgentCommandError(code: "superseded", message: "Someone changed deck \(number)'s media first.",
                                        details: ["deck": deckState(player, number: number)])
            }
            try refuseIfBlocked(player, number: number)
            guard ContinuousClock.now < deadline else { throw Self.timedOut }
        }
        guard let load = started else {
            throw AgentCommandError(code: "deck_busy", message: "Deck \(number) does not take new media now.",
                                    details: ["deck": deckState(player, number: number)])
        }

        while true {
            switch player.checkedLoadProgress(load) {
            case .shown:
                return ["deck": deckState(player, number: number), "replaced": replaced ?? NSNull()]
            case .failed:
                throw loadFailed("open_failed", "VJDeck could not open \(url.path).", player, number, replaced)
            case .replaced:
                throw loadFailed("replaced", "Someone changed the deck before the first frame.", player, number, replaced)
            case .loading where ContinuousClock.now >= deadline:
                throw loadFailed("no_first_frame", "No frame arrived within \(Int(timeout)) seconds.", player, number, replaced)
            case .loading:
                try await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    private func loadFailed(_ reason: String, _ message: String, _ player: PlayerViewModel, _ number: Int,
                            _ replaced: [String: Any]?) -> AgentCommandError {
        AgentCommandError(code: "load_failed", message: message,
                          details: ["reason": reason, "deck": deckState(player, number: number),
                                    "replaced": replaced ?? NSNull()])
    }

    private func openDeck(_ number: Int) throws -> PlayerViewModel {
        guard let player = playlists.activeDecks[number] else {
            throw AgentCommandError(code: "deck_not_open", message: "Deck \(number) is not open.",
                                    details: ["openDecks": playlists.sortedDeckNumbers])
        }
        return player
    }

    private func refuseIfBlocked(_ player: PlayerViewModel, number: Int) throws {
        let blockers = blockers(for: player, number: number)
        guard !blockers.isEmpty else { return }
        throw AgentCommandError(code: "deck_busy", message: blockers.map(\.message).joined(separator: " "),
                                details: ["blockers": blockers.map(\.code), "deck": deckState(player, number: number)])
    }

    private func deckState(_ player: PlayerViewModel, number: Int) -> [String: Any] {
        describe(player, number: number,
                 share: DeckLoadGuard.masterShares(masterSnapshot(), openDecks: openDecks)[number] ?? 0)
    }

    private func loadSource(_ arguments: Arguments, deadline: ContinuousClock.Instant) async throws -> (PlaylistItem?, URL) {
        var item: PlaylistItem?
        if let id = arguments.values["itemID"] as? String {
            let wanted = UUID(uuidString: id)
            item = playlists.library.playlists.values.lazy.flatMap(\.items).first { $0.id == wanted }
            guard item != nil else {
                throw AgentCommandError(code: "item_not_found", message: "There is no playlist item \(id).")
            }
        }
        if let webURL = item?.webSourceURL {
            throw AgentCommandError(code: "web_item", message: "A web video may be downloaded again, so it is not loaded.",
                                    details: ["webURL": webURL.absoluteString])
        }
        let path = item == nil ? try arguments.string("path") : nil
        if let path, !path.hasPrefix("/") { throw AgentCommandError.invalid("The path must be absolute.") }
        let found = try await readDisk(until: deadline) { [item] () -> AgentMediaLocation in
            item.map(AgentMediaLocation.init) ?? AgentMediaLocation(path: path)
        }
        guard found.exists, !found.markedMissing, let path = found.path else {
            let name = found.path ?? "unknown"
            throw AgentCommandError(
                code: "file_not_found",
                message: found.markedMissing ? "VJDeck cannot open this playlist item: \(name)." : "The file is not there: \(name).",
                details: ["path": found.path ?? NSNull(), "markedMissing": found.markedMissing]
            )
        }
        let url = URL(fileURLWithPath: path)
        if let item { PlaylistItemLocationCache.shared.update(url, for: item) }
        return (item, url)
    }

    /// VJDeck asks the person before it opens a video of 30 minutes or more, or of unknown length.
    /// An agent cannot answer for them, so it gets the question back.
    private func checkLength(of url: URL, deadline: ContinuousClock.Instant) async throws {
        let probeDuration = probeDuration
        // Outer nil: an image or a PDF. Inner nil: the length cannot be read.
        let length: Double?? = try await readDisk(until: deadline) {
            MediaFileSupport.kind(for: url).isStillVisual ? .none : .some(probeDuration(url))
        }
        guard let length else { return }
        guard let seconds = length, seconds.isFinite, seconds > 0 else {
            throw AgentCommandError(code: "media_needs_check", message: "The video's length cannot be read.",
                                    details: ["reason": "unknown_length", "path": url.path])
        }
        guard seconds < MediaLoadPreflight.warningDuration else {
            throw AgentCommandError(code: "media_needs_check", message: "The video is 30 minutes or longer.",
                                    details: ["reason": "too_long", "durationSeconds": rounded(seconds),
                                              "path": url.path])
        }
    }
}

private struct Arguments {
    let values: [String: Any]

    func string(_ key: String) throws -> String {
        guard let value = values[key] as? String, !value.isEmpty else {
            throw AgentCommandError.invalid("\(key) must be text.")
        }
        return value
    }
}

/// Where a playlist item's file is now. Looks at the disk every time, and never mounts a volume or
/// asks for a password to do it.
struct AgentMediaLocation {
    let path: String?
    let exists: Bool
    /// The app cannot open the item even though its file may be there: it was imported while the file
    /// was away, or its bookmark no longer leads anywhere.
    let markedMissing: Bool

    init(path: String?) {
        self.path = path
        exists = path.map(Self.isFile) ?? false
        markedMissing = false
    }

    init(_ item: PlaylistItem) {
        var stale = false
        let resolved = item.bookmark.isEmpty ? nil : try? URL(
            resolvingBookmarkData: item.bookmark, options: [.withoutUI, .withoutMounting],
            relativeTo: nil, bookmarkDataIsStale: &stale
        )
        path = resolved?.path ?? item.sourceFilePath
        exists = path.map(Self.isFile) ?? false
        markedMissing = item.isMissing || (exists && resolved == nil)
    }

    static func isFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
