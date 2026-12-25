import XCTest

/// The deck's web importer opens by itself for web videos loaded from elsewhere.
@MainActor
final class DeckWebVideoImportModelTests: XCTestCase {
    private let link = "https://example.com/video"

    func testItShowsALoadFromElsewhereAndGoesWithIt() async throws {
        let (player, model) = try make(tool: "sleep 30")
        XCTAssertTrue(player.startWebVideoLoad(urlString: link))
        try await wait { model.isPresented }
        XCTAssertEqual(model.urlText, link)

        // The same link again keeps the download, and closing the importer keeps it closed.
        let request = try XCTUnwrap(player.webVideoRequest?.id)
        model.isPresented = false
        XCTAssertTrue(player.startWebVideoLoad(urlString: link))
        XCTAssertEqual(player.webVideoRequest?.id, request)
        try await settle()
        XCTAssertTrue(player.webVideoDownloadState.isActive)
        XCTAssertFalse(model.isPresented)

        // Another link is another load; cancelling it closes the importer.
        XCTAssertTrue(player.startWebVideoLoad(urlString: link + "2"))
        XCTAssertNotEqual(player.webVideoRequest?.id, request)
        try await wait { model.isPresented }
        XCTAssertEqual(model.urlText, link + "2")
        player.cancelWebVideoLoad()
        try await wait { !model.isPresented }
    }

    func testItStaysForTheUsersOwnLink() async throws {
        let (player, model) = try make(tool: "sleep 30")
        model.isPresented = true
        model.urlText = link
        XCTAssertTrue(player.startWebVideoLoad(urlString: link))
        try await settle()
        player.cancelWebVideoLoad()
        try await settle()
        XCTAssertTrue(model.isPresented, "Cancel goes back to the link")
    }

    func testAFailureStaysUntilTheNextLoadOrAnEdit() async throws {
        let (player, model) = try make(tool: "exit 1")
        let item = UUID()
        XCTAssertTrue(player.startWebVideoLoad(urlString: link, displayTitle: "Renamed", playlistItemID: item))
        try await wait { failed(player) && model.isPresented }
        XCTAssertEqual(model.urlText, link)

        // Retry is still for the playlist entry, and the importer does not blink.
        let first = player.webVideoRequest?.id
        var closed = false
        let watch = model.$isPresented.sink { if !$0 { closed = true } }
        XCTAssertTrue(player.retryWebVideoLoad())
        XCTAssertNotEqual(player.webVideoRequest?.id, first)
        XCTAssertEqual(player.webVideoRequest?.displayTitle, "Renamed")
        XCTAssertEqual(player.webVideoRequest?.playlistItemID, item)
        try await wait { failed(player) }
        try await settle()
        XCTAssertFalse(closed)
        watch.cancel()

        // Editing the link leaves the importer open.
        model.beginEditing()
        player.cancelWebVideoLoad()
        try await settle()
        XCTAssertTrue(model.isPresented)

        // A file loaded from anywhere takes a failure away.
        model.isPresented = false
        XCTAssertTrue(player.startWebVideoLoad(urlString: link))
        try await wait { failed(player) && model.isPresented }
        XCTAssertTrue(player.openDropped(TestPaths.fixture("core-red-silent.mp4")))
        try await wait { !model.isPresented }
    }

    // MARK: Helpers

    private func failed(_ player: PlayerViewModel) -> Bool {
        if case .failed = player.webVideoDownloadState { return true }
        return false
    }

    /// `tool` is what the downloader does instead of using the network.
    private func make(tool script: String) throws -> (PlayerViewModel, DeckWebVideoImportModel) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("tool")
        try Data("#!/bin/sh\nexec /bin/sh -c '\(script)'\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let service = WebVideoDownloadService(cache: WebVideoCache(rootDirectory: folder.appendingPathComponent("cache")),
                                              tools: WebVideoToolPaths(ytDLP: tool, deno: tool, ffmpeg: tool))
        let player = PlayerViewModel(webVideoDownloadService: service)
        let model = DeckWebVideoImportModel()
        model.follow(player)
        addTeardownBlock { @MainActor in
            player.cleanup()
            try? FileManager.default.removeItem(at: folder)
        }
        return (player, model)
    }

    /// Longer than the importer waits before it opens.
    private func settle() async throws {
        try await Task.sleep(for: .seconds(DeckWebVideoImportModel.openingDelay + 0.2))
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}
