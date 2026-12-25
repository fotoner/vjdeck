import AppKit
import Combine
import XCTest

/// The windows whose header stands in for their title bar: Playlist, BPM Clock, Timecode, Cue
/// List, Dashboard, Layers, Master Output and Effects. What of the header takes a press, and what
/// the press does.
@MainActor
final class WindowHeaderViewTests: XCTestCase {
    private static let suite = "WindowHeaderViewTests"
    private var defaults: UserDefaults!
    private var cueListURL: URL!
    private var restoreMaster: (() -> Void)?
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        try await super.setUp()
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        cueListURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/cue-lists.json")
    }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        MIDIMappingStore.removeDashboardsForTesting()
        FXStorage.flush()
        try? FileManager.default.removeItem(at: cueListURL.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: Self.suite)
        restoreMaster?()
        restoreMaster = nil
        try await super.tearDown()
    }

    // MARK: The views

    /// A window's content, how tall its header is with the hairline under it, and a free place in it.
    private struct Subject {
        let name: String
        let view: NSView
        let window: NSWindow
        var headerHeight: CGFloat = 35
        /// Points in the view, from its top left corner.
        let free: NSPoint
        let below: NSPoint
    }

    private func makeTimecode() -> TimecodeModel {
        TimecodeModel(clock: TimecodeClock { $0 }, midi: nil, defaults: defaults, now: { 1000 })
    }

    private func makeCueList() -> CueListModel {
        CueListModel(library: CueListLibrary(url: cueListURL), timecode: makeTimecode(), stage: FakeCueStage(),
                     midi: nil, defaults: defaults, now: { 1000 })
    }

    private func makeDashboard() -> DashboardModel {
        Dashboards(store: DashboardStore(url: cueListURL.deletingLastPathComponent().appendingPathComponent("dashboard.json")),
                   engine: FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false), app: AppControls(),
                   makeMIDI: { MIDIViewModel(deck: $0, liveInputsEnabled: false) }).frontOrNew
    }

    private func makeSubjects() throws -> [Subject] {
        let clock = BeatClockModel(clock: BeatClock(now: 1000), master: MasterOutputViewModel(),
                                   decks: Just([:]).eraseToAnyPublisher(), midi: nil, now: { 1000 })
        // The row of tabs is in the header too.
        let effects = EffectsWindowView(model: EffectsViewModel(master: MasterOutputViewModel()))
        let effectsWindow = place(effects)
        let scroll = try XCTUnwrap(effects.subviews.compactMap { $0 as? NSScrollView }.first)
        XCTAssertGreaterThan(scroll.frame.minY, 60)
        var subjects = [Subject(name: "Effects", view: effects, window: effectsWindow, headerHeight: scroll.frame.minY,
                                free: NSPoint(x: 10, y: 17), below: NSPoint(x: 20, y: scroll.frame.minY + 100))]
        for (name, view) in [
            ("Playlist", PlaylistWindowView(vm: .shared)),
            ("BPM Clock", BeatClockWindowView(model: clock)),
            ("Timecode", TimecodeWindowView(model: makeTimecode())),
            ("Cue List", CueListWindowView(model: makeCueList(), presets: nil)),
            ("Dashboard", DashboardWindowView(model: makeDashboard())),
            ("Layers", LayersWindowView(viewModel: MasterOutputViewModel())),
            ("Master Output", MasterOutputWindowView(viewModel: MasterOutputViewModel(), midi: MIDIViewModel(deck: 5, liveInputsEnabled: false),
                                                     preview: NSView(), actions: .init())),
        ] as [(String, NSView)] {
            subjects.append(Subject(name: name, view: view, window: place(view), free: NSPoint(x: 10, y: 17),
                                    below: NSPoint(x: 4, y: 45)))
        }
        return subjects
    }

    /// Never shown, in the middle of the screen, where nothing is near enough to snap to: also on
    /// CI's 1024 pt wide screen, where Master Output at its own width ends close to the edges.
    private func place(_ view: NSView) -> NSWindow {
        view.setFrameSize(NSSize(width: min(view.frame.width, 900), height: view.frame.height))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.center()
        view.layoutSubtreeIfNeeded()
        windows.append(window)
        return window
    }

    private func hit(_ subject: Subject, _ point: NSPoint) -> NSView? {
        subject.view.hitTest(subject.view.convert(point, to: subject.view.superview))
    }

    private func event(_ type: NSEvent.EventType, _ subject: Subject, _ point: NSPoint, by offset: NSPoint = .zero,
                       modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let location = subject.view.convert(point, to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: location.x + offset.x, y: location.y + offset.y), modifierFlags: modifiers,
            timestamp: 0, windowNumber: subject.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    // MARK: Tests

    /// The title and the hairlines are not in the way; the controls take their own presses.
    func testTheHeaderTakesThePressesOnItsTitleAndHairline() throws {
        for subject in try makeSubjects() {
            let view = subject.view
            XCTAssertTrue(hit(subject, subject.free) === view, subject.name)
            XCTAssertNil(hit(subject, NSPoint(x: -20, y: 17)), subject.name)
            guard subject.name != "Playlist" else { continue }

            // The Dashboard has a menu in place of its title.
            let title = view.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == subject.name }
            XCTAssertEqual(title == nil, subject.name == "Dashboard", subject.name)
            if let title {
                XCTAssertTrue(hit(subject, NSPoint(x: title.frame.midX, y: title.frame.midY)) === view, subject.name)
            }
            let hairlines = view.subviews.filter { $0.frame.height == 1 && $0.frame.maxY <= subject.headerHeight }
            XCTAssertEqual(hairlines.count, subject.name == "Effects" ? 2 : 1, subject.name)
            for line in hairlines {
                XCTAssertTrue(hit(subject, NSPoint(x: line.frame.midX, y: line.frame.midY)) === view, subject.name)
            }
            let controls = view.subviews.filter { !$0.isHidden && $0 !== title && $0.frame.maxY < 34 && $0.frame.width > 0 }
            XCTAssertFalse(controls.isEmpty, subject.name)
            for control in controls {
                let hit = hit(subject, NSPoint(x: control.frame.midX, y: control.frame.midY))
                XCTAssertTrue(hit?.isDescendant(of: control) ?? false, "\(subject.name): \(String(describing: hit))")
            }
        }
    }

    /// The Playlist's header lies over its two panes: all but their controls and the sidebar's
    /// resize handle is the header's.
    func testThePlaylistsHeaderLiesOverItsPanes() throws {
        let subject = try XCTUnwrap(makeSubjects().first { $0.name == "Playlist" })
        let view = try XCTUnwrap(subject.view as? PlaylistWindowView)
        var controls = 0
        var free = 0
        for x in stride(from: CGFloat(1), to: view.bounds.width, by: 3) {
            for y in [CGFloat(4), 17, 34] {
                guard let hit = hit(subject, NSPoint(x: x, y: y)) else { XCTFail("\(x), \(y)"); continue }
                if hit === view {
                    free += 1
                } else {
                    XCTAssertTrue(hit is NSControl || hit is PlaylistSidebarResizeHandle, "\(hit)")
                    if let label = hit as? NSTextField { XCTAssertTrue(label.isEditable) }
                    controls += 1
                }
            }
        }
        XCTAssertGreaterThan(free, 0)
        XCTAssertGreaterThan(controls, 0)
        if view.vm.isSidebarVisible {
            XCTAssertTrue(hit(subject, NSPoint(x: view.sidebar.frame.maxX + 1, y: 17)) is PlaylistSidebarResizeHandle)
        }
        let row = hit(subject, NSPoint(x: view.bounds.maxX - 40, y: 120))
        XCTAssertFalse(row === view)
    }

    /// As with a title bar, the first click counts, and a Command-press leaves the window behind
    /// the others.
    func testTheHeaderTakesTheFirstClick() throws {
        for subject in try makeSubjects() {
            let view = subject.view
            XCTAssertFalse(view.acceptsFirstMouse(for: nil), subject.name)
            let last = NSPoint(x: 10, y: subject.headerHeight - 0.5)
            let first = NSPoint(x: 10, y: subject.headerHeight + 0.5)
            for (point, isHeader) in [(subject.free, true), (last, true), (first, false), (subject.below, false)] {
                XCTAssertEqual(view.acceptsFirstMouse(for: try event(.leftMouseDown, subject, point)), isHeader,
                               "\(subject.name) \(point)")
                XCTAssertFalse(view.shouldDelayWindowOrdering(for: try event(.leftMouseDown, subject, point)), subject.name)
                XCTAssertEqual(
                    view.shouldDelayWindowOrdering(for: try event(.leftMouseDown, subject, point, modifiers: .command)),
                    isHeader, "\(subject.name) \(point)")
            }
        }
    }

    func testADragFromTheHeaderMovesTheWindowUntilTheRelease() throws {
        for subject in try makeSubjects() {
            let (view, window, free) = (subject.view, subject.window, subject.free)
            let start = window.frame.origin
            // Each event's location is in the window as it stood when the event came.
            view.mouseDown(with: try event(.leftMouseDown, subject, free))
            view.mouseDragged(with: try event(.leftMouseDragged, subject, free, by: NSPoint(x: 30, y: -20)))
            XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 30, y: start.y - 20), subject.name)
            view.mouseUp(with: try event(.leftMouseUp, subject, free))
            view.mouseDragged(with: try event(.leftMouseDragged, subject, free, by: NSPoint(x: 40, y: 0)))
            XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 30, y: start.y - 20), "\(subject.name): let go")

            // Below the header a press moves nothing, also after one whose release never came.
            view.mouseDown(with: try event(.leftMouseDown, subject, free))
            view.mouseDown(with: try event(.leftMouseDown, subject, subject.below))
            view.mouseDragged(with: try event(.leftMouseDragged, subject, subject.below, by: NSPoint(x: 40, y: 0)))
            XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 30, y: start.y - 20), subject.name)
        }
    }

    /// Pressed anywhere free, header or not, what is typed in the Timecode and the Cue List counts.
    func testAPressTakesWhatIsTyped() throws {
        let subjects = try makeSubjects()
        let timecode = try XCTUnwrap(subjects.first { $0.name == "Timecode" })
        let field = try XCTUnwrap(timecode.view as? TimecodeWindowView).field
        for point in [timecode.free, timecode.below] {
            field.beginEditing(at: 1000)
            field.textField.currentEditor()?.string = "5:00"
            timecode.view.mouseDown(with: try event(.leftMouseDown, timecode, point))
            XCTAssertFalse(field.isEditing, "\(point)")
        }

        let cueList = try XCTUnwrap(subjects.first { $0.name == "Cue List" })
        let view = try XCTUnwrap(cueList.view as? CueListWindowView)
        view.addButton.onPress()
        view.layoutSubtreeIfNeeded()
        let id = try XCTUnwrap(view.editedID)
        for (point, seconds) in [(cueList.free, 3.0), (cueList.below, 4.0)] {
            cueList.window.makeFirstResponder(view.editor.timeField.textField)
            view.editor.timeField.textField.currentEditor()?.string = "\(Int(seconds)):00"
            view.mouseDown(with: try event(.leftMouseDown, cueList, point))
            XCTAssertEqual(view.model.cues.first { $0.cue.id == id }?.cue.time, seconds)
            XCTAssertFalse(cueList.window.firstResponder is NSTextView)
            XCTAssertEqual(view.editedID, id, "The editor stays open")
        }
    }
}
