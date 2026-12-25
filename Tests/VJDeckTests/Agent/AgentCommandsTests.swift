import Foundation
import QuartzCore
import XCTest

/// The agent's commands on real models, without windows: JSON in, JSON out.
@MainActor
final class AgentCommandsTests: XCTestCase {
    private let playlists = PlaylistViewModel.shared
    private var master: MasterOutputViewModel!
    private var folder: URL!
    private var restoreMaster: (() -> Void)?
    private var libraryBefore = PlaylistLibrary()
    private var selectionBefore: UUID?

    override func setUp() async throws {
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        libraryBefore = playlists.library
        selectionBefore = playlists.selectedPlaylistID
        playlists.activeDecks = [:]
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentCommandsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Decks 1 and 2 on A and B with the fader at A: deck 2 is the standby deck.
        master = MasterOutputViewModel()
        playlists.activeDecks = [1: PlayerViewModel(), 2: PlayerViewModel()]
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 0
        master.activate()
    }

    override func tearDown() async throws {
        for player in playlists.activeDecks.values { player.cleanup() }
        playlists.library = libraryBefore
        playlists.selectedPlaylistID = selectionBefore
        PlaylistStore.flushPendingWrites()
        restoreMaster?()
        try FileManager.default.removeItem(at: folder)
    }

    private var standby: PlayerViewModel { playlists.activeDecks[2]! }

    private func commands(probe: (@Sendable (URL) -> Double?)? = nil) -> AgentCommands {
        guard let probe else { return AgentCommands(playlists: playlists, master: master, syncState: { _ in nil }) }
        return AgentCommands(playlists: playlists, master: master, syncState: { _ in nil }, probeDuration: probe)
    }

    /// `result` when the command worked, else `error`.
    @discardableResult
    private func run(_ command: String, _ arguments: [String: Any] = [:], commands: AgentCommands? = nil,
                     file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
        let request = try JSONSerialization.data(withJSONObject: ["command": command, "arguments": arguments])
        let response = await (commands ?? self.commands()).respond(to: request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any], file: file, line: line)
        return try XCTUnwrap(object[object["ok"] as? Bool == true ? "result" : "error"] as? [String: Any],
                             file: file, line: line)
    }

    private func clip(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data().write(to: url)
        return url
    }

    private func addList(_ name: String, _ items: [PlaylistItem]) throws -> Playlist {
        try playlists.addPlaylist(named: name, items: items)
    }

    private func storedLibrary() throws -> PlaylistLibrary {
        guard case .loaded(let library) = PlaylistStore.load() else { throw CocoaError(.fileReadUnknown) }
        return library
    }

    // MARK: Requests

    func testBadRequestsAreRefusedWithACode() async throws {
        let garbage = await commands().respond(to: Data("nope".utf8))
        XCTAssertTrue(String(decoding: garbage, as: UTF8.self).contains(#""code":"invalid_request""#))
        for (command, arguments, code) in [
            ("deck.play", [:], "unknown_command"),
            ("playlist.show", [:], "invalid_request"),
            ("playlist.create", ["name": " ", "items": [["path": "/a"]]], "invalid_request"),
            ("playlist.create", ["name": "Set", "items": [Any]()], "invalid_request"),
            ("playlist.create", ["name": "Set", "items": [["path": "/a", "itemID": "b"]]], "invalid_request"),
            ("playlist.create", ["name": "Set", "items": [["path": "relative.mp4"]]], "invalid_request"),
            ("deck.load", ["path": "/a"], "invalid_request"),
            ("deck.load", ["deck": 2, "path": "relative.mp4"], "invalid_request"),
        ] as [(String, [String: Any], String)] {
            let answer = try await run(command, arguments)
            XCTAssertEqual(answer["code"] as? String, code, "\(command) \(arguments)")
        }
    }

    // MARK: Playlists

    func testListsAndShowsWhatIsOnDiskNow() async throws {
        let kept = try clip("kept.mp4"), deleted = try clip("deleted.mp4"), moved = try clip("moved.mp4")
        let returned = folder.appendingPathComponent("returned.mp4")
        let name = "Set \(UUID().uuidString)"
        let web = try PlaylistItem(url: kept, displayName: "Web", webSourceURL: URL(string: "https://example.com/v"))
        let playlist = try addList(name, [
            PlaylistItem(url: kept, displayName: "夜に駆ける"), PlaylistItem(url: deleted), PlaylistItem(url: moved),
            PlaylistItem(missingFileURL: returned), web,
        ])
        try FileManager.default.removeItem(at: deleted)
        let newPlace = folder.appendingPathComponent("elsewhere.mp4")
        try FileManager.default.moveItem(at: moved, to: newPlace)
        try Data().write(to: returned)

        let shown = try await run("playlist.show", ["playlist": playlist.id.uuidString])
        XCTAssertEqual(shown["name"] as? String, name)
        XCTAssertEqual(shown["kind"] as? String, "user")
        let items = try XCTUnwrap(shown["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["title"] as? String }, ["夜に駆ける", "deleted", "moved", "returned", "Web"])
        XCTAssertEqual(items.map { $0["fileExists"] as? Bool }, [true, false, true, true, true])
        XCTAssertEqual(items.map { $0["markedMissing"] as? Bool }, [false, false, false, true, false])
        XCTAssertEqual((items[2]["path"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }, "elsewhere.mp4")
        XCTAssertEqual(items[4]["webURL"] as? String, "https://example.com/v")

        // The same name in a group makes the name ambiguous.
        let twin = Playlist(name: name)
        let group = PlaylistGroup(name: "Group", playlistIDs: [twin.id])
        playlists.library.playlists[twin.id] = twin
        playlists.library.groups[group.id] = group
        playlists.library.sidebarItems.append(.group(group.id))
        let ambiguous = try await run("playlist.show", ["playlist": name])
        XCTAssertEqual(ambiguous["code"] as? String, "ambiguous_playlist")
        let candidates = try XCTUnwrap(ambiguous["candidates"] as? [[String: Any]])
        XCTAssertEqual(Set(candidates.map { $0["group"] as? String }), [nil, "Group"])

        let list = try await run("playlist.list")
        let listed = try XCTUnwrap(list["playlists"] as? [[String: Any]])
        XCTAssertEqual(listed.first?["kind"] as? String, "all")
        XCTAssertEqual(listed.filter { $0["name"] as? String == name }.count, 2)
        let missing = try await run("playlist.show", ["playlist": "no such list"])
        XCTAssertEqual(missing["code"] as? String, "playlist_not_found")
    }

    func testCreatesASavedPlaylistAndLeavesTheRestAlone() async throws {
        let name = "Saturday \(UUID().uuidString)"
        let one = try clip("one.mp4"), two = try clip("two.mp4")
        let web = try PlaylistItem(url: one, displayName: "Web", webSourceURL: URL(string: "https://example.com/v"))
        let source = try addList("Source \(UUID().uuidString)", [
            PlaylistItem(url: two, displayName: "Two!"),
            PlaylistItem(missingFileURL: folder.appendingPathComponent("gone.mp4")), web,
        ])
        playlists.selectedPlaylistID = source.id
        // An edit by the person whose save is still waiting must survive.
        playlists.renameItem(id: source.items[0].id, in: source.id, to: "Renamed")

        let created = try await run("playlist.create", ["name": " \(name) ", "items": [
            ["path": one.path, "title": "첫 곡"], ["itemID": source.items[0].id.uuidString],
            ["itemID": source.items[1].id.uuidString], ["itemID": source.items[2].id.uuidString], ["path": one.path],
        ]])
        XCTAssertEqual(created["name"] as? String, name)
        XCTAssertEqual((created["warnings"] as? [[String: Any]])?.map { $0["reason"] as? String },
                       ["marked_missing", "web_item"])
        XCTAssertEqual(playlists.selectedPlaylistID, source.id, "the person keeps looking at their playlist")

        let id = try XCTUnwrap(UUID(uuidString: created["id"] as? String ?? ""))
        for library in [playlists.library, try storedLibrary()] {
            let playlist = try XCTUnwrap(library.playlists[id])
            XCTAssertEqual(playlist.items.map(\.displayTitle), ["첫 곡", "Renamed", "gone", "Web", "one"])
            XCTAssertTrue(Set(playlist.items.map(\.id)).isDisjoint(with: source.items.map(\.id)))
            XCTAssertEqual(library.playlists[source.id]?.items.map(\.displayTitle), ["Renamed", "gone", "Web"])
        }
        XCTAssertEqual(playlists.library.sidebarItems.last, .playlist(id))

        let again = try await run("playlist.create", ["name": name, "items": [["path": one.path]]])
        XCTAssertEqual(again["name"] as? String, "\(name) 2")

        // A name inside a group is taken too: the new playlist can be shown by its name.
        let grouped = Playlist(name: "Grouped \(UUID().uuidString)")
        let group = PlaylistGroup(name: "Group", playlistIDs: [grouped.id])
        playlists.library.playlists[grouped.id] = grouped
        playlists.library.groups[group.id] = group
        playlists.library.sidebarItems.append(.group(group.id))
        let beside = try await run("playlist.create", ["name": grouped.name, "items": [["path": one.path]]])
        XCTAssertEqual(beside["name"] as? String, "\(grouped.name) 2")
    }

    func testCreatesNothingWhenAnItemIsNotThere() async throws {
        let one = try clip("one.mp4")
        let before = Set(playlists.library.playlists.keys)
        let answer = try await run("playlist.create", ["name": "Set", "items": [
            ["path": one.path], ["path": folder.path], ["path": "/nope.mp4"], ["itemID": UUID().uuidString],
        ]])
        XCTAssertEqual(answer["code"] as? String, "items_not_found")
        let problems = try XCTUnwrap(answer["items"] as? [[String: Any]])
        XCTAssertEqual(problems.map { $0["index"] as? Int }, [1, 2, 3])
        XCTAssertEqual(problems.map { $0["reason"] as? String }, ["file_not_found", "file_not_found", "unknown_item"])
        XCTAssertEqual(Set(playlists.library.playlists.keys), before)
    }

    func testAFailedSaveChangesNothingAndAnEarlierFailureDoesNotLockTheLibrary() async throws {
        let one = try clip("one.mp4")
        let mine = try addList("Mine \(UUID().uuidString)", [PlaylistItem(url: one)])
        PlaylistStore.flushPendingWrites()
        let store = PlaylistStore.defaultFileURLForTesting.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path) }

        let before = Set(playlists.library.playlists.keys)
        let failed = try await run("playlist.create", ["name": "Set", "items": [["path": one.path]]])
        XCTAssertEqual(failed["code"] as? String, "save_failed")
        XCTAssertEqual(Set(playlists.library.playlists.keys), before)
        XCTAssertFalse(playlists.isLibraryReadOnly)

        // The person's save fails, and the disk is back before its failure is reported.
        playlists.renameItem(id: mine.items[0].id, in: mine.id, to: "Edited")
        PlaylistStore.flushPendingWrites()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path)
        let added = try addList("After \(UUID().uuidString)", [PlaylistItem(url: one)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(playlists.isLibraryReadOnly)
        let stored = try storedLibrary()
        XCTAssertEqual(stored.playlists[mine.id]?.items.first?.displayTitle, "Edited")
        XCTAssertNotNil(stored.playlists[added.id])
    }

    // MARK: Status

    func testStatusSaysWhatTheAudienceSees() async throws {
        master.crossfade = 0.25
        var status = try await run("status")
        var decks = try XCTUnwrap(status["decks"] as? [[String: Any]])
        XCTAssertEqual(decks.map { $0["number"] as? Int }, [1, 2])
        XCTAssertEqual(decks.map { $0["masterShare"] as? Double }, [0.75, 0.25])
        XCTAssertEqual(decks.map { $0["input"] as? String }, ["none", "none"])
        XCTAssertEqual(decks.map { $0["canLoad"] as? Bool }, [false, false])

        master.masterOpacity = 0
        status = try await run("status")
        decks = try XCTUnwrap(status["decks"] as? [[String: Any]])
        XCTAssertEqual(decks.map { $0["masterShare"] as? Double }, [0, 0])
        XCTAssertEqual(decks.map { $0["canLoad"] as? Bool }, [true, true])
        let shown = try XCTUnwrap(status["master"] as? [String: Any])
        XCTAssertEqual(shown["on"] as? Bool, true)
        XCTAssertEqual(shown["opacity"] as? Double, 0)
        XCTAssertEqual(shown["deckA"] as? Int, 1)
        XCTAssertEqual((status["library"] as? [String: Any])?["readOnly"] as? Bool, false)
        master.deactivate()
        let off = try await run("status")
        XCTAssertEqual((off["master"] as? [String: Any])?["on"] as? Bool, false)
    }

    // MARK: Loading a deck

    func testLoadsTheStandbyDeckToItsFirstFrameWithoutPlaying() async throws {
        let list = try addList("Set \(UUID().uuidString)", [
            PlaylistItem(url: TestPaths.fixture("core-long-silent.mp4"), displayName: "Next song"),
        ])
        let first = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path])
        XCTAssertTrue(first["replaced"] is NSNull, "\(first)")
        let second = try await run("deck.load", ["deck": 2, "itemID": list.items[0].id.uuidString])
        XCTAssertEqual((second["replaced"] as? [String: Any])?["title"] as? String, "core-red-silent.mp4")
        let deck = try XCTUnwrap(second["deck"] as? [String: Any])
        XCTAssertEqual((deck["media"] as? [String: Any])?["title"] as? String, "Next song")
        XCTAssertEqual(deck["playing"] as? Bool, false)
        XCTAssertNotNil(standby.frameOutput.copyMediaFrameSnapshot().pixelBuffer)
        XCTAssertEqual(standby.loadedVideoURL?.lastPathComponent, "core-long-silent.mp4")
    }

    func testRefusesADeckInUseAndKeepsWhatItHas() async throws {
        let clip = TestPaths.fixture("core-red-silent.mp4").path
        let onAir = try await run("deck.load", ["deck": 1, "path": clip])
        XCTAssertEqual(onAir["code"] as? String, "deck_busy")
        XCTAssertEqual(onAir["blockers"] as? [String], ["on_air_master"])
        let closed = try await run("deck.load", ["deck": 3, "path": clip])
        XCTAssertEqual(closed["code"] as? String, "deck_not_open")
        XCTAssertEqual(closed["openDecks"] as? [Int], [1, 2])

        playlists.activeDecks[1]!.setFXChain(FXChain([FXInstance(.displace)]))
        let read = try await run("deck.load", ["deck": 2, "path": clip])
        XCTAssertEqual(read["blockers"] as? [String], ["on_air_effect"], "Displace on deck 1 shows deck 2")
        playlists.activeDecks[1]!.setFXChain(FXChain())

        standby.toggleMediaLoadLock()
        let locked = try await run("deck.load", ["deck": 2, "path": clip])
        XCTAssertEqual(locked["blockers"] as? [String], ["locked"])
        standby.toggleMediaLoadLock()
        XCTAssertNil(standby.loadedVideoURL)
        XCTAssertNil(standby.currentLoadID())
    }

    private func blockers(ofDeck number: Int, commands: AgentCommands? = nil) async throws -> [String] {
        let status = try await run("status", commands: commands)
        let deck = (status["decks"] as? [[String: Any]])?.first { $0["number"] as? Int == number }
        return try XCTUnwrap(deck?["blockers"] as? [[String: Any]]).compactMap { $0["code"] as? String }
    }

    func testPlayOnLoadDoesNotPlayWhatAnAgentLoads() async throws {
        let player = standby
        player.togglePlaysOnLoad()
        defer { player.togglePlaysOnLoad() }
        let answer = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-long-silent.mp4").path])
        XCTAssertEqual((answer["deck"] as? [String: Any])?["playing"] as? Bool, false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.playbackState, .paused)
        XCTAssertEqual(player.currentTimeSeconds, 0)
    }

    /// Quantize keeps a press until the next bar, and a fade takes a while: the deck is on air by then.
    func testADeckAboutToBeShownIsNotFree() async throws {
        let suite = "AgentCommandsTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            UserDefaults.standard.removeObject(forKey: "masterOutputFadeBeats")
        }
        // A bar takes 12 seconds.
        let clock = BeatClock()
        clock.setSource(.free(BeatTimeline(bpm: 20, anchorTime: CACurrentMediaTime(), beatAtAnchor: 0.5)))
        let quantizer = BeatQuantizer(clock: clock, defaults: defaults)
        master = MasterOutputViewModel(quantizer: quantizer)
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 0
        master.activate()
        quantizer.setMode(.bar)
        func check(_ number: Int, _ codes: [String], _ message: String, line: UInt = #line) async throws {
            let found = try await blockers(ofDeck: number)
            XCTAssertEqual(found, codes, message, line: line)
        }
        try await check(2, [], "nothing waits")
        master.pressCrossfade(to: 1)
        try await check(2, ["on_air_master"], "→ B waits")
        master.pressCrossfade(to: 1)
        try await check(2, [], "→ B taken back")

        master.masterOpacity = 0
        try await check(1, [], "Master is at 0%")
        master.pressMasterToggle()
        try await check(1, ["on_air_master"], "On waits")
        try await check(2, [], "On shows A only")
        master.masterOpacity = 1

        master.setLayersModeEnabled(true)
        let mix = try XCTUnwrap(master.layerStack.abLayer?.id)
        master.setLayerEnabled(id: mix, enabled: false)
        let layer = try XCTUnwrap(master.regularLayer(forDeck: 2)?.id)
        master.setLayerEnabled(id: layer, enabled: false)
        try await check(2, [], "its layer is hidden")
        master.pressLayerEnabled(id: layer)
        try await check(2, ["on_air_master"], "its layer waits to show")
        master.pressLayerEnabled(id: layer)
        try await check(2, [], "its layer stays hidden")
        master.setLayerEnabled(id: mix, enabled: true)
        master.setLayersModeEnabled(false)

        quantizer.setMode(.off)
        master.fadeBeats = 16
        master.pressCrossfade(to: 1)
        try await check(2, ["on_air_master"], "a fade to B began")
        master.crossfade = 0
        try await check(2, [], "a hand on the fader ended it")
    }

    func testEffectsThatDrawAreTheOnesThatCount() async throws {
        let onAir = try XCTUnwrap(playlists.activeDecks[1])
        // Title draws on an empty deck, and B shows around its text.
        onAir.setFXChain(FXChain([FXInstance(.title)]))
        var found = try await blockers(ofDeck: 2)
        XCTAssertEqual(found, ["on_air_master"])
        onAir.setFXDisabled(true)
        found = try await blockers(ofDeck: 2)
        XCTAssertEqual(found, [], "Disable FX draws none")
        onAir.setFXDisabled(false)

        let moment = BeatMoment(clock: BeatClock(), period: 4)
        onAir.setFXChain(FXChain(), next: FXChainNext(chain: FXChain([FXInstance(.displace)]), moment: moment))
        found = try await blockers(ofDeck: 2)
        XCTAssertEqual(found, ["on_air_effect"], "Displace waits for a beat")
        onAir.setFXChain(FXChain())

        onAir.setFXChain(FXChain([FXInstance(.title)]))
        _ = onAir.loadVideo(url: TestPaths.fixture("core-red-silent.mp4"))
        for _ in 0..<200 where !onAir.isVideoLoaded { try await Task.sleep(for: .milliseconds(20)) }
        found = try await blockers(ofDeck: 2)
        XCTAssertEqual(found, [], "over a video, Title leaves no gaps")
    }

    func testADeckWithTheNextCuesFileIsNotFree() async throws {
        let commands = AgentCommands(playlists: playlists, master: master, syncState: { _ in nil }, cueDecks: { [2] })
        let answer = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path],
                                   commands: commands)
        XCTAssertEqual(answer["blockers"] as? [String], ["cue_file"])
        XCTAssertNil(standby.currentLoadID())
    }

    func testGivesBackMediaThePersonMustDecideOn() async throws {
        let text = folder.appendingPathComponent("notes.mp4")
        try Data("not a video".utf8).write(to: text)
        let web = try PlaylistItem(url: text, displayName: "Web", webSourceURL: URL(string: "https://example.com/v"))
        let returned = PlaylistItem(missingFileURL: TestPaths.fixture("core-red-silent.mp4"))
        let list = try addList("Set \(UUID().uuidString)", [web, returned])
        for (arguments, code, reason) in [
            (["path": TestPaths.fixture("thirty-minutes.mp4").path], "media_needs_check", "too_long"),
            (["path": text.path], "media_needs_check", "unknown_length"),
            (["path": "/nope.mp4"], "file_not_found", nil),
            (["path": folder.path], "file_not_found", nil),
            (["itemID": list.items[0].id.uuidString], "web_item", nil),
            (["itemID": list.items[1].id.uuidString], "file_not_found", nil),
            (["itemID": UUID().uuidString], "item_not_found", nil),
        ] as [([String: Any], String, String?)] {
            let answer = try await run("deck.load", arguments.merging(["deck": 2]) { old, _ in old })
            XCTAssertEqual(answer["code"] as? String, code, "\(arguments)")
            XCTAssertEqual(answer["reason"] as? String, reason, "\(arguments)")
        }
        XCTAssertNil(standby.currentLoadID(), "nothing touched the deck")
    }

    func testAPersonsLoadDuringTheLengthCheckWins() async throws {
        let theirs = TestPaths.fixture("core-blue-silent.mp4")
        let player = standby
        let slow = commands(probe: { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { _ = player.loadVideo(url: theirs) } }
            return 5
        })
        let answer = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path],
                                   commands: slow)
        XCTAssertEqual(answer["code"] as? String, "superseded")
        for _ in 0..<200 where player.loadedVideoURL == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(player.loadedVideoURL, theirs)
    }

    func testADeckThatGoesOnAirDuringTheLengthCheckIsLeftAlone() async throws {
        let master = master!
        let slow = commands(probe: { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { master.crossfade = 0.5 } }
            return 5
        })
        let answer = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path],
                                   commands: slow)
        XCTAssertEqual(answer["blockers"] as? [String], ["on_air_master"])
        XCTAssertNil(standby.currentLoadID())
    }

    func testASlowDiskLeavesTheDeckUnchanged() async throws {
        let stuck = commands(probe: { _ in
            Thread.sleep(forTimeInterval: 2)
            return 5
        })
        let answer = try await run("deck.load", [
            "deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path, "timeoutSeconds": 1,
        ], commands: stuck)
        XCTAssertEqual(answer["code"] as? String, "timeout")
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertNil(standby.currentLoadID())
    }

    func testAnAnswerFromTheDiskAfterTheDeadlineComesTooLate() async throws {
        let late = commands(probe: { _ in
            DispatchQueue.main.sync { Thread.sleep(forTimeInterval: 1.2) }
            return 5
        })
        let answer = try await run("deck.load", [
            "deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path, "timeoutSeconds": 1,
        ], commands: late)
        XCTAssertEqual(answer["code"] as? String, "timeout")
        XCTAssertNil(standby.currentLoadID())
    }

    func testAPersonsLoadIsUnderWayUntilItsFirstFrame() async throws {
        XCTAssertTrue(standby.loadVideo(url: TestPaths.fixture("core-long-silent.mp4")))
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while standby.isChangingMedia, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(standby.isChangingMedia)
        XCTAssertNotNil(standby.frameOutput.copyMediaFrameSnapshot().pixelBuffer, "free to load before its first frame")
    }

    func testARefusalAtTheLastMomentLeavesTheDeckAsItIs() async throws {
        _ = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-long-silent.mp4").path])
        let load = standby.currentLoadID()
        XCTAssertThrowsError(try standby.loadCheckedMedia(
            url: TestPaths.fixture("core-red-silent.mp4"), displayTitle: nil, playlistItemID: nil
        ) { throw CancellationError() })
        XCTAssertEqual(standby.currentLoadID(), load)
        XCTAssertEqual(standby.loadedVideoURL?.lastPathComponent, "core-long-silent.mp4")
        XCTAssertNotNil(standby.frameOutput.copyMediaFrameSnapshot().pixelBuffer)
    }

    func testAHeldNudgeOnAPausedDeckIsUse() async throws {
        let clip = TestPaths.fixture("core-long-silent.mp4").path
        _ = try await run("deck.load", ["deck": 2, "path": clip])
        standby.setRate(0.8)
        let held = try await run("deck.load", ["deck": 2, "path": clip])
        XCTAssertEqual(held["blockers"] as? [String], ["playing"])
        XCTAssertEqual((held["deck"] as? [String: Any])?["playing"] as? Bool, true)
        standby.setRate(1)
    }

    /// VJDeck opens an item through its bookmark, so another file at the old path is not that item.
    func testAnItemVJDeckCannotOpenIsNotLoadedFromItsOldPath() async throws {
        let path = TestPaths.fixture("core-red-silent.mp4").path
        let item = try JSONDecoder().decode(PlaylistItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString, "bookmark": Data("broken".utf8).base64EncodedString(),
            "fileName": "Song", "fileExtension": "mp4", "sourceFilePath": path, "isMissing": false,
        ]))
        let list = try addList("Set \(UUID().uuidString)", [item])
        let shown = try await run("playlist.show", ["playlist": list.id.uuidString])
        let first = try XCTUnwrap((shown["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["fileExists"] as? Bool, true)
        XCTAssertEqual(first["markedMissing"] as? Bool, true)
        let answer = try await run("deck.load", ["deck": 2, "itemID": item.id.uuidString])
        XCTAssertEqual(answer["code"] as? String, "file_not_found")
        XCTAssertNil(standby.currentLoadID())
    }

    func testAFileThatDoesNotOpenIsReportedWithTheDeckAsItIsNow() async throws {
        let broken = folder.appendingPathComponent("broken.mp4")
        try Data("not a video".utf8).write(to: broken)
        _ = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path])
        let answer = try await run("deck.load", ["deck": 2, "path": broken.path], commands: commands(probe: { _ in 5 }))
        XCTAssertEqual(answer["code"] as? String, "load_failed")
        XCTAssertEqual(answer["reason"] as? String, "open_failed")
        XCTAssertEqual((answer["replaced"] as? [String: Any])?["title"] as? String, "core-red-silent.mp4")
        XCTAssertTrue((answer["deck"] as? [String: Any])?["media"] is NSNull)
        let next = try await run("deck.load", ["deck": 2, "path": TestPaths.fixture("core-red-silent.mp4").path])
        XCTAssertTrue(next["replaced"] is NSNull, "a failed load leaves the deck free: \(next)")
    }
}
