import AppKit
import XCTest

/// The Dashboard window: playing the controls, arranging them, and linking them there and in the
/// Effects window (#132).
@MainActor
final class DashboardWindowTests: DashboardTestCase {
    private var windows: DashboardWindows!
    private var controller: DashboardWindowController!
    private var window: NSWindow!
    private var view: DashboardWindowView!
    private var effects: EffectsWindowController?
    private var previousDecks: [Int: PlayerViewModel] = [:]
    private var savedDefaults: [(String, Any?)] = []
    private static let stateKey = DashboardWindowController.stateKey(MIDIMappingStore.dashboardDeck)
    private static let lastFrameKey = DashboardWindowController.lastFrameKey(MIDIMappingStore.dashboardDeck)

    override func setUp() async throws {
        try await super.setUp()
        for key in [Self.stateKey, Self.lastFrameKey] {
            savedDefaults.append((key, UserDefaults.standard.object(forKey: key)))
            UserDefaults.standard.removeObject(forKey: key)
        }
        previousDecks = PlaylistViewModel.shared.activeDecks
        windows = DashboardWindows(dashboards: dashboards)
        controller = windows.controller(profile.id)
        controller.showWindow()
        window = try XCTUnwrap(controller.openWindow)
        view = try XCTUnwrap(window.contentView as? DashboardWindowView)
        view.layoutSubtreeIfNeeded()
    }

    override func tearDown() async throws {
        effects?.window?.close()
        effects = nil
        window.close()
        window = nil
        view = nil
        controller = nil
        windows = nil
        PlaylistViewModel.shared.activeDecks = previousDecks
        RunLoop.main.run(until: Date().addingTimeInterval(WindowStateRecorder.settleDelay + 0.1))
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = []
        try await super.tearDown()
    }

    // MARK: Helpers

    private var grid: DashboardGridView { view.grid }

    /// The middle of a cell.
    private func cell(_ x: Int, _ y: Int) -> NSPoint {
        let frame = DashboardLook.frame(of: DashboardPlace(x: x, y: y))
        return NSPoint(x: frame.midX, y: frame.midY)
    }

    private func event(_ type: NSEvent.EventType, _ point: NSPoint, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: grid.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// The view that a press at a point of the grid goes to, as the window finds it.
    private func hit(_ point: NSPoint) throws -> NSView {
        try XCTUnwrap(view.hitTest(grid.convert(point, to: view.superview)))
    }

    private func drag(_ points: NSPoint..., modifiers: NSEvent.ModifierFlags = []) throws {
        let target = try hit(points[0])
        target.mouseDown(with: event(.leftMouseDown, points[0], modifiers: modifiers))
        for point in points.dropFirst() { target.mouseDragged(with: event(.leftMouseDragged, point, modifiers: modifiers)) }
        target.mouseUp(with: event(.leftMouseUp, points.last!, modifiers: modifiers))
    }

    private func controlView(_ id: UUID) throws -> DashboardControlView { try XCTUnwrap(grid.controlViews[id]) }

    private func addShown(_ kind: DashboardControl.Kind, _ links: [DashboardLink] = [], mode: FXSwitchMode = .toggle,
                          at place: DashboardPlace) -> UUID {
        let id = add(kind, links, mode: mode, at: place)
        view.reconcile()
        return id
    }

    private func edit(_ select: UUID...) {
        model.setEditing(true)
        model.select(Set(select))
        view.reconcile()
    }

    private func key(_ characters: String, _ code: UInt16) {
        grid.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: characters,
                                            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }

    // MARK: Playing

    func testAKnobAndFadersTurnWithTheDrag() throws {
        setChain([FXInstance(.blur)])
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 0, y: 0))
        engine.set(0, of: radius())
        let start = cell(0, 0)
        try drag(start, NSPoint(x: start.x, y: start.y - 35), NSPoint(x: start.x, y: start.y - 70))
        XCTAssertEqual(try control(knob).value, 0.5, accuracy: 1e-5)
        try drag(start, NSPoint(x: start.x - 35, y: start.y))
        XCTAssertEqual(try control(knob).value, 0.25, accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.025, accuracy: 1e-6)
        // Past its end it turns back at once.
        try drag(start, NSPoint(x: start.x, y: start.y - 500), NSPoint(x: start.x, y: start.y - 486))
        XCTAssertEqual(try control(knob).value, 0.9, accuracy: 1e-5)

        // A fader goes to where it is pressed.
        let tall = addShown(.fader, at: .init(x: 2, y: 0, width: 1, height: 3))
        let frame = try controlView(tall).frame
        try drag(NSPoint(x: frame.midX, y: frame.minY + 9 + (frame.height - 28) / 4))
        XCTAssertEqual(try control(tall).value, 0.75, accuracy: 1e-5)
        try drag(NSPoint(x: frame.midX, y: frame.midY), NSPoint(x: frame.midX, y: frame.maxY + 40))
        XCTAssertEqual(try control(tall).value, 0)
        let wide = addShown(.fader, at: .init(x: 4, y: 0, width: 3, height: 1))
        let wideFrame = try controlView(wide).frame
        try drag(NSPoint(x: wideFrame.minX + 8 + (wideFrame.width - 16) / 4, y: wideFrame.midY))
        XCTAssertEqual(try control(wide).value, 0.25, accuracy: 1e-5)
    }

    func testWhatItShowsFollowsTheEffects() async throws {
        setChain([FXInstance(.blur, enabled: false)])
        let on = target("blur", .on)
        let button = addShown(.button, [DashboardLink(target: on, from: 0, to: 1)], at: .init(x: 0, y: 0))
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 1, y: 0))
        let gone = addShown(.knob, [DashboardLink(target: target("glow", .mix), from: 0, to: 1)], at: .init(x: 2, y: 0))
        XCTAssertEqual(try controlView(knob).look.title, "Radius")
        XCTAssertFalse(try controlView(button).look.isOn)
        XCTAssertTrue(try controlView(gone).look.isIdle, "its effect is not there")
        engine.set(1, of: on)
        engine.set(0.05, of: radius())
        engine.flush()
        view.updateValues()
        XCTAssertTrue(try controlView(button).look.isOn)
        XCTAssertEqual(try controlView(knob).look.value, 0.5, accuracy: 1e-5)

        // While it turns, the value is where the title was.
        let start = cell(1, 0)
        let target = try hit(start)
        target.mouseDown(with: event(.leftMouseDown, start))
        XCTAssertEqual(try controlView(knob).look.readout, radius().text(for: 0.05))
        target.mouseUp(with: event(.leftMouseUp, start))
        XCTAssertNil(try controlView(knob).look.readout)

        let press = try hit(cell(0, 0))
        press.mouseDown(with: event(.leftMouseDown, cell(0, 0)))
        XCTAssertEqual(value(on), 0, "it acts on the press")
        press.mouseUp(with: event(.leftMouseUp, cell(0, 0)))
        // A Hold button lets go when its view goes away under the pointer.
        model.setMode(.hold, of: button)
        press.mouseDown(with: event(.leftMouseDown, cell(0, 0)))
        XCTAssertEqual(value(on), 1)
        profile.set([])
        view.reconcile()
        XCTAssertEqual(value(on), 0)
    }

    func testMappingModePicksTheControl() async throws {
        let knob = addShown(.knob, at: .init(x: 0, y: 0)), button = addShown(.button, at: .init(x: 1, y: 0))
        try map(button, note: 36)
        XCTAssertNil(try controlView(knob).look.mapping)
        view.mappingButton.performClick(nil)
        XCTAssertTrue(midi.isMappingMode)
        await nextTurn()
        XCTAssertEqual(try controlView(knob).look.mapping, .unmapped)
        XCTAssertEqual(try controlView(button).look.mapping, .mapped("Note 36"))
        try drag(cell(0, 0), NSPoint(x: cell(0, 0).x, y: 0))
        XCTAssertEqual(try control(knob).value, 0, "a press picks, and turns nothing")
        XCTAssertEqual(midi.store.pendingDashboard, try control(knob).mappingTarget)
        await nextTurn()
        XCTAssertEqual(try controlView(knob).look.mapping, .waiting)
        cc(21, 100)
        await nextTurn()
        XCTAssertEqual(try controlView(knob).look.mapping, .mapped("CC 21"))
        window.close()
        XCTAssertFalse(midi.isMappingMode)
        cc(21, 127)
        XCTAssertEqual(try control(knob).value, 1, "it plays with the window closed")
    }

    // MARK: Touching a controller

    /// Stays off the screen, and is open for as long as `whileOpen` runs.
    private final class StandInMenu: NSMenu {
        var whileOpen: (StandInMenu) -> Void = { _ in }
        private(set) var isClosed = false

        override func popUp(positioning item: NSMenuItem?, at location: NSPoint, in view: NSView?) -> Bool {
            whileOpen(self)
            return false
        }

        override func cancelTracking() { isClosed = true }
    }

    func testAnEmptyCellTakesATouch() throws {
        edit()
        XCTAssertTrue(view.strip.waitingBar.isHidden)
        let menu = StandInMenu()
        menu.whileOpen = { [self] menu in
            XCTAssertEqual(menu.items.map(\.title), ["Touch a control, or add", "Knob", "Fader", "Button"])
            XCTAssertEqual(model.waiting?.cell, .init(x: 1, y: 1))
            XCTAssertFalse(menu.isClosed)
            note(36, on: true)
            note(36, on: false)
            XCTAssertTrue(menu.isClosed, "the touch was the choice")
        }
        grid.makeAddMenu = { menu }
        try drag(cell(1, 1))
        XCTAssertEqual(profile.controls.map(\.kind), [.button])
        XCTAssertEqual(profile.controls.map(\.place), [.init(x: 1, y: 1)])
        XCTAssertEqual(try controlView(profile.controls[0].id).look.title, "Note 36 (G1, Ch1)")
        XCTAssertEqual(try controlView(profile.controls[0].id).look.shortTitle, "Note 36")
        XCTAssertEqual(model.waiting?.cell, .init(x: 2, y: 1))
        XCTAssertFalse(view.strip.waitingBar.isHidden)
        XCTAssertEqual(view.strip.waitingBar.text, "Touch a control on your controller")
        XCTAssertTrue(view.strip.waitingBar.moveButton.isHidden)

        // Another cell begins there, and the lit one pressed again ends it.
        let quiet = StandInMenu()
        grid.makeAddMenu = { quiet }
        try drag(cell(0, 2))
        XCTAssertEqual(model.waiting?.cell, .init(x: 0, y: 2))
        XCTAssertEqual(model.waiting?.columns, 0..<8)
        try drag(cell(0, 2))
        XCTAssertNil(model.waiting)
        view.reconcile()
        XCTAssertTrue(view.strip.waitingBar.isHidden)

        // Chosen from the menu, it is one control, and nothing waits.
        let choice = StandInMenu()
        choice.whileOpen = { $0.performActionForItem(at: 1) }
        grid.makeAddMenu = { choice }
        try drag(cell(3, 0))
        XCTAssertEqual(profile.controls.last?.place, .init(x: 3, y: 0))
        XCTAssertNil(model.waiting)
        key("\u{1b}", 53)
        XCTAssertFalse(model.isEditing)
    }

    /// What is being typed counts before the next touch, so one undo takes back only that touch.
    func testATouchEndsTheTyping() throws {
        edit()
        model.startWaiting(at: (0, 0), upTo: 8)
        note(36, on: true)
        view.reconcile()
        XCTAssertTrue(window.makeFirstResponder(view.strip.nameField.textField))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Flash", replacementRange: NSRange(location: 0, length: 0))
        note(37, on: true)
        XCTAssertEqual(profile.controls.map(\.name), ["Flash", ""])
        XCTAssertTrue(window.firstResponder === grid)
        model.undoManager.undo()
        XCTAssertEqual(profile.controls.map(\.name), ["Flash"])
        model.undoManager.undo()
        XCTAssertEqual(profile.controls.map(\.name), [""])
    }

    func testATouchScrollsToItsControl() throws {
        let button = addShown(.button, at: .init(x: 0, y: 0)), last = addShown(.knob, at: .init(x: 0, y: 14))
        try map(button, note: 36)
        edit(last)
        model.startWaiting(at: (1, 14), upTo: 8)
        grid.scrollToVisible(DashboardLook.frame(of: .init(x: 1, y: 14)))
        XCTAssertFalse(grid.visibleRect.contains(try controlView(button).frame))
        note(36, on: true)
        XCTAssertEqual(model.selection, [button])
        XCTAssertTrue(grid.visibleRect.contains(try controlView(button).frame))
        note(37, on: true)
        XCTAssertEqual(model.linkingControl?.place, .init(x: 1, y: 14))
        for frame in [try controlView(try XCTUnwrap(model.linkingControl?.id)).frame, DashboardLook.frame(of: .init(x: 2, y: 14))] {
            XCTAssertTrue(grid.visibleRect.contains(frame))
        }
    }

    func testTheWaitingBar() throws {
        MIDIMappingStore.forDeck(2).setMapping(MIDIMap(action: .playPause, channel: 0, noteOrCC: 40, isCC: false, deviceID: 0, deviceName: "All"))
        edit()
        model.startWaiting(at: (0, 0), upTo: 8)
        view.reconcile()
        let bar = view.strip.waitingBar
        note(40, on: true)
        note(40, on: false)
        view.reconcile()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.text, "Note 40: Deck 2 · Play/Pause uses it")
        XCTAssertTrue(bar.kindPicker.isHidden)
        bar.moveButton.performClick(nil)
        XCTAssertEqual(profile.controls.map(\.kind), [.button])
        XCTAssertFalse(MIDIMappingStore.forDeck(2).hasMapping(for: .playPause))
        view.reconcile()
        XCTAssertFalse(bar.kindPicker.isHidden)
        XCTAssertFalse(view.strip.linkButton.isHidden, "the new one can be linked right away")
        view.strip.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(view.strip.nameField.frame.minY, bar.frame.maxY)
        XCTAssertLessThanOrEqual(bar.kindPicker.frame.maxX, bar.doneButton.frame.minX)
        // Esc ends the waiting first, then the editing.
        window.makeFirstResponder(grid)
        key("\u{1b}", 53)
        XCTAssertNil(model.waiting)
        XCTAssertTrue(model.isEditing)
        model.startWaiting(at: (4, 0), upTo: 8)
        view.reconcile()
        bar.doneButton.performClick(nil)
        XCTAssertNil(model.waiting)
        XCTAssertTrue(model.isEditing)
    }

    // MARK: Arranging

    func testClicksSelectAndDragsMove() throws {
        let a = addShown(.knob, at: .init(x: 0, y: 0)), b = addShown(.knob, at: .init(x: 1, y: 0))
        let big = addShown(.button, at: .init(x: 4, y: 0, width: 2, height: 2))
        edit()
        XCTAssertTrue(try hit(cell(0, 0)) === grid, "nothing turns while editing")
        try drag(cell(0, 0))
        XCTAssertEqual(model.selection, [a])
        XCTAssertTrue(window.firstResponder === grid)
        try drag(cell(1, 0), modifiers: .shift)
        XCTAssertEqual(model.selection, [a, b])
        try drag(cell(1, 0))
        XCTAssertEqual(model.selection, [b], "a click on one of several leaves only it")
        try drag(cell(0, 0), modifiers: .command)
        try drag(cell(0, 0), cell(1, 1), cell(2, 2))
        XCTAssertEqual([place(a), place(b)], [.init(x: 2, y: 2), .init(x: 3, y: 2)])
        XCTAssertEqual(model.selection, [a, b])
        // A press that moves a little is a click.
        let point = cell(2, 2)
        try drag(point, NSPoint(x: point.x + 3, y: point.y))
        XCTAssertEqual(model.selection, [a])
        try drag(cell(2, 2), cell(4, 1))
        XCTAssertEqual(place(a), .init(x: 2, y: 2), "no room there")
        XCTAssertEqual(try controlView(a).frame, DashboardLook.frame(of: .init(x: 2, y: 2)))
        try drag(cell(2, 2), cell(3, 2))
        XCTAssertEqual([place(a), place(b)], [.init(x: 3, y: 2), .init(x: 2, y: 2)], "one on another swaps them")

        // Over empty cells, all it touches.
        try drag(cell(1, 3), cell(4, 1))
        XCTAssertEqual(model.selection, [a, b, big])
        grid.selectAll(nil)
        XCTAssertEqual(model.selection, [a, b, big])
        key("\u{F700}", 126)
        XCTAssertEqual(place(a), .init(x: 3, y: 2), "one cannot go up, so none does")
        key("\u{F701}", 125)
        XCTAssertEqual([place(a), place(b), place(big)], [.init(x: 3, y: 3), .init(x: 2, y: 3), .init(x: 4, y: 1, width: 2, height: 2)])
        model.select([a])
        key("\u{F702}", 123)
        XCTAssertEqual(place(a), .init(x: 3, y: 3), "a key swaps nothing")
        key("\u{7F}", 51)
        XCTAssertNil(profile.control(a))
        view.reconcile()
        XCTAssertNil(grid.controlViews[a])
        key("\u{1B}", 53)
        XCTAssertFalse(model.isEditing)
    }

    func testTheDotSizesTheControl() throws {
        let knob = addShown(.knob, at: .init(x: 0, y: 0))
        _ = addShown(.knob, at: .init(x: 3, y: 0))
        edit(knob)
        let frame = DashboardLook.frame(of: .init(x: 0, y: 0))
        let dot = NSPoint(x: frame.maxX - 1, y: frame.maxY - 1), pitch = DashboardLook.pitch
        try drag(dot, NSPoint(x: dot.x + pitch, y: dot.y), NSPoint(x: dot.x + pitch, y: dot.y + pitch),
                 NSPoint(x: dot.x + pitch * 4, y: dot.y + pitch))
        XCTAssertEqual(place(knob), .init(x: 0, y: 0, width: 3, height: 2), "only as wide as there is room")
        try drag(NSPoint(x: dot.x + pitch * 2, y: dot.y + pitch), NSPoint(x: dot.x, y: dot.y + pitch))
        XCTAssertEqual(place(knob), .init(x: 0, y: 0, width: 1, height: 2))
        model.undoManager.undo()
        model.undoManager.undo()
        XCTAssertEqual(place(knob), .init(x: 0, y: 0), "a drag is one edit")
    }

    func testTheGridScrollsBothWaysAndHasRoomToBuildOn() throws {
        window.setContentSize(NSSize(width: 300, height: 200))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(grid.frame.size, view.scrollView.contentSize, "nothing to scroll")
        _ = addShown(.knob, at: .init(x: 9, y: 6))
        XCTAssertEqual(grid.frame.size, DashboardLook.size(columns: 10, rows: 7))
        edit()
        XCTAssertEqual(grid.frame.size, DashboardLook.size(columns: 12, rows: 9))
        model.setEditing(false)

        // New ones go where the window shows them.
        profile.set([])
        window.setContentSize(NSSize(width: 410, height: 200))
        for _ in 0..<8 { model.add(.knob) }
        XCTAssertEqual(model.controls.map(\.place.x), [0, 1, 2, 3, 4, 5, 6, 0])
        XCTAssertEqual(model.controls.last?.place.y, 1)
    }

    /// Whatever adds it, a new control is one you can see.
    func testNewControlsAreScrolledTo() throws {
        setChain([FXInstance(.blur)])
        window.setContentSize(NSSize(width: 420, height: 200))
        let last = addShown(.knob, at: .init(x: 6, y: 0))
        func isShown(_ ids: Set<UUID>) throws -> Bool {
            try !ids.isEmpty && ids.allSatisfy { grid.visibleRect.contains(try controlView($0).frame) }
        }
        edit(last)
        XCTAssertTrue(try isShown([last]))
        model.duplicateSelection()
        XCTAssertEqual(model.controls.last?.place, .init(x: 7, y: 0))
        XCTAssertFalse(model.selection.contains(last))
        XCTAssertTrue(try isShown(model.selection), "a copy beside it, past the window's edge")

        for y in 0..<6 { for x in 0..<8 where model.controls.isFree(.init(x: x, y: y)) { add(.button, [], at: .init(x: x, y: y)) } }
        model.add(.fader, linkedTo: radius())
        XCTAssertEqual(model.linkingControl?.place.y, 6)
        XCTAssertTrue(try isShown(model.selection), "one added from Effects")
    }

    // MARK: The window

    /// The strip gets its own room under the controls, and gives it back.
    func testEditingGrowsTheWindowByTheStrip() throws {
        let place = NSRect(x: window.screen!.visibleFrame.minX + 60, y: window.screen!.visibleFrame.midY.rounded(), width: 320, height: 240)
        window.setFrame(place, display: false)
        view.editButton.performClick(nil)
        XCTAssertTrue(model.isEditing)
        XCTAssertFalse(view.strip.isHidden)
        XCTAssertEqual(window.frame, NSRect(x: place.minX, y: place.maxY - 240 - DashboardStripView.height,
                                            width: DashboardWindowView.editingWidth, height: 240 + DashboardStripView.height))
        XCTAssertEqual(view.scrollView.frame.height, 240 - DashboardWindowView.headerHeight, "the controls keep their room")
        XCTAssertEqual(controller.layoutFrame, place, "saved without it")
        controller.saveState()
        XCTAssertEqual(UserDefaults.standard.array(forKey: Self.stateKey) as? [Double],
                       [place.minX, place.minY, place.width, place.height])
        view.editButton.performClick(nil)
        XCTAssertEqual(window.frame, place)

        // Moved and made larger meanwhile, it keeps that.
        view.editButton.performClick(nil)
        window.setFrame(window.frame.offsetBy(dx: 20, dy: -10).insetBy(dx: -15, dy: 0), display: false)
        view.editButton.performClick(nil)
        XCTAssertEqual(window.frame, NSRect(x: place.minX + 5, y: place.minY - 10, width: 350, height: 240))
        // Closing ends the editing.
        view.editButton.performClick(nil)
        window.close()
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(UserDefaults.standard.array(forKey: Self.lastFrameKey) as? [Double],
                       [place.minX + 5, place.minY - 10, 350, 240])
    }

    func testItFitsTheControls() throws {
        _ = addShown(.knob, at: .init(x: 0, y: 0))
        let corner = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        view.fitWindow()
        XCTAssertEqual(window.frame.size, DashboardWindowView.size(for: DashboardLook.size(columns: 5, rows: 2)), "not below its smallest")
        _ = addShown(.button, at: .init(x: 5, y: 1, width: 2, height: 2))
        // A double-click on the header, where the system zooms with it.
        window.zoom(nil)
        let fitted = DashboardWindowView.size(for: DashboardLook.size(columns: 7, rows: 3))
        XCTAssertEqual(window.frame.size, fitted)
        XCTAssertEqual(NSPoint(x: window.frame.minX, y: window.frame.maxY), corner)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(grid.frame.size, view.scrollView.contentSize, "all of them show")

        // Fitted while editing, it fits after too.
        profile.set([profile.controls[0]])
        view.fitWindow()
        edit()
        XCTAssertEqual(model.visibleColumns(), 5, "the columns that stay")
        _ = addShown(.button, at: .init(x: 5, y: 1, width: 2, height: 2))
        view.fitWindow()
        XCTAssertEqual(window.frame.size, NSSize(width: DashboardWindowView.editingWidth, height: fitted.height + DashboardStripView.height))
        model.setEditing(false)
        XCTAssertEqual(window.frame.size, fitted)
    }

    /// The strip opens where it shows, and a window with no room for it gets its own size back.
    func testTheStripShowsNearTheScreensEdges() throws {
        let screen = try XCTUnwrap(window.screen).visibleFrame
        let low = NSRect(x: screen.maxX - 490, y: screen.minY + 5, width: 500, height: 300)
        window.setFrame(low, display: false)
        XCTAssertEqual(window.frame, low)
        model.setEditing(true)
        XCTAssertEqual(window.frame, NSRect(x: low.minX, y: screen.minY, width: 500, height: 300 + DashboardStripView.height))
        model.setEditing(false)
        XCTAssertEqual(window.frame, low)

        window.setFrame(screen, display: false)
        let tall = window.frame
        model.setEditing(true)
        XCTAssertEqual(controller.layoutFrame, tall)
        model.setEditing(false)
        XCTAssertEqual(window.frame, tall)
    }

    func testTheEditMenuUndoesTheArranging() throws {
        let undo = NSMenuItem(title: "Undo", action: #selector(DashboardWindowView.undo(_:)), keyEquivalent: "z")
        XCTAssertFalse(view.validateMenuItem(undo))
        let knob = addShown(.knob, at: .init(x: 0, y: 0))
        edit(knob)
        view.endTyping()
        key("\u{F703}", 124)
        XCTAssertTrue(view.validateMenuItem(undo))
        XCTAssertTrue(NSApp.sendAction(#selector(DashboardWindowView.undo(_:)), to: view, from: nil))
        XCTAssertEqual(place(knob), .init(x: 0, y: 0))

        // The name being typed has its own undo.
        window.makeFirstResponder(view.strip.nameField.textField)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Wash", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(try control(knob).name, "")
        view.endTyping()
        XCTAssertEqual(try control(knob).name, "Wash", "leaving the field takes it")
        view.reconcile()
        XCTAssertEqual(try controlView(knob).look.title, "Wash")
        XCTAssertTrue(window.firstResponder === grid)
        view.undo(nil)
        XCTAssertEqual(try control(knob).name, "")
    }

    /// A right-click, or a control added from Effects, selects another one without a click in the
    /// grid: what was typed still names the first.
    func testATypedNameStaysWithItsControl() throws {
        let a = addShown(.knob, at: .init(x: 0, y: 0)), b = addShown(.knob, at: .init(x: 1, y: 0))
        func type(_ text: String) throws {
            window.makeFirstResponder(view.strip.nameField.textField)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }
        edit(a)
        try type("Wash")
        XCTAssertNotNil(grid.menu(for: event(.rightMouseDown, cell(1, 0))))
        view.reconcile()
        XCTAssertEqual(model.selection, [b])
        XCTAssertEqual([try control(a).name, try control(b).name], ["Wash", ""])
        XCTAssertEqual(view.strip.nameField.text, "")
        try type("Drop")
        model.add(.knob)
        view.reconcile()
        XCTAssertEqual(try control(b).name, "Drop")
        // Editing ended by something else.
        model.select([a])
        view.reconcile()
        try type("Hit")
        model.setEditing(false)
        view.reconcile()
        XCTAssertEqual(try control(a).name, "Hit")
        XCTAssertFalse(window.firstResponder is NSTextView)
        // A copy made with the right-click menu has it too, and is undone first.
        edit(a)
        try type("Rise")
        let menu = try XCTUnwrap(grid.menu(for: event(.rightMouseDown, cell(0, 0))))
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Duplicate"))
        view.reconcile()
        XCTAssertEqual(model.controls.filter { $0.name == "Rise" }.count, 2)
        view.undo(nil)
        XCTAssertEqual(model.controls.filter { $0.name == "Rise" }.map(\.id), [a])
    }

    // MARK: Linking

    private func openEffects() throws -> EffectsWindowView {
        PlaylistViewModel.shared.activeDecks = [1: players[0], 2: players[1]]
        let controller = EffectsWindowController(engine: engine, dashboards: dashboards)
        effects = controller
        controller.show(for: 1)
        for effect in players[0].fxChain.effects { controller.model.toggleDisclosure(effect.id) }
        let view = try XCTUnwrap(controller.window?.contentView as? EffectsWindowView)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testTheEffectsWindowLinksTheSelectedControl() async throws {
        setChain([FXInstance(.blur), FXInstance(.transform), FXInstance(.duotone), FXInstance(.blur)])
        let effects = try openEffects()
        let knob = addShown(.knob, at: .init(x: 0, y: 0)), button = addShown(.button, at: .init(x: 1, y: 0))
        XCTAssertTrue(effects.rows.allSatisfy { $0.linkMarkers.isEmpty })
        edit(knob)
        effects.layoutSubtreeIfNeeded()
        let row = effects.rows[3]
        XCTAssertEqual(row.linkMarkers.map(\.mappingTarget), [target("blur", .on, number: 2), target("blur", .mix, number: 2)])
        XCTAssertEqual(row.linkMarkers.map(\.isHidden), [true, false], "a knob has no On/Off")
        let marker = try XCTUnwrap(row.parameters[0].linkMarkers.first)
        XCTAssertTrue(marker.frame.contains(row.parameters[0].control.frame))
        marker.performClick(nil)
        XCTAssertEqual(try control(knob).links.map(\.target), [.effect(radius(number: 2))])
        XCTAssertTrue(marker.isLinked)
        XCTAssertEqual(marker.title, "Radius")
        let axes = effects.rows[1].parameters[0].linkMarkers
        XCTAssertEqual(axes.map(\.mappingTarget), [target("transform", .axis("position", .x)), target("transform", .axis("position", .y))])
        axes[1].performClick(nil)
        XCTAssertEqual(try control(knob).links.count, 2)
        XCTAssertTrue(effects.rows[2].parameters.allSatisfy { $0.linkMarkers.isEmpty }, "colors are no one number")
        marker.performClick(nil)
        XCTAssertEqual(try control(knob).links.map(\.target), [.effect(target("transform", .axis("position", .y)))])

        model.select([button])
        XCTAssertEqual(row.linkMarkers.map(\.isHidden), [false, false])
        XCTAssertFalse(marker.isLinked)
        // More than one selected, or none, links nothing.
        model.select([button, knob])
        XCTAssertTrue(marker.isHidden)
        model.select([button])
        XCTAssertFalse(marker.isHidden)
        // The Effects window's own mapping mode comes first.
        engine.midi.toggleMappingMode()
        await nextTurn()
        XCTAssertTrue(marker.isHidden)
        engine.midi.toggleMappingMode()
        await nextTurn()
        XCTAssertFalse(marker.isHidden)
        // They make way again for the next control that is picked.
        engine.midi.toggleMappingMode()
        await nextTurn()
        model.select([knob])
        await nextTurn()
        XCTAssertFalse(engine.midi.isMappingMode)
        XCTAssertFalse(marker.isHidden)
        effects.model.setAutomating(true)
        XCTAssertTrue(marker.isHidden)
        model.select([button])
        XCTAssertFalse(effects.model.isAutomating)
        XCTAssertFalse(marker.isHidden)
        model.setEditing(false)
        XCTAssertTrue(marker.isHidden)
        XCTAssertTrue(row.linkMarkers.allSatisfy(\.isHidden))
    }

    func testAControlIsAddedFromTheEffectsWindow() throws {
        setChain([FXInstance(.blur), FXInstance(.tile)])
        let effects = try openEffects()
        window.close()
        func item(_ view: NSView) throws -> NSMenuItem {
            try XCTUnwrap(view.menu?.items.first { $0.title == "Add to Dashboard" })
        }
        let radius = try item(effects.rows[0].parameters[0])
        XCTAssertEqual(radius.submenu?.items.map(\.title), ["New Knob", "New Fader", "New Button"])
        let fader = try XCTUnwrap(radius.submenu?.items[1])
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(fader.action), to: fader.target, from: fader))
        XCTAssertTrue(controller.openWindow === window, "the Dashboard opens with it")
        XCTAssertTrue(model.isEditing)
        let added = try XCTUnwrap(model.linkingControl)
        XCTAssertEqual(added.kind, .fader)
        XCTAssertEqual(added.links.map(\.target), [.effect(self.radius())])
        XCTAssertEqual(added.place, .init(x: 0, y: 0, width: 1, height: 3))
        // On/Off can only have a button.
        XCTAssertNil(try item(effects.rows[0].enabled).submenu)
        // A window without a Dashboard offers none.
        let other = EffectsWindowController(engine: engine)
        defer { other.window?.close() }
        other.show(for: 1)
        let plain = try XCTUnwrap(other.window?.contentView as? EffectsWindowView)
        XCTAssertFalse(plain.rows[0].enabled.menu?.items.contains { $0.title == "Add to Dashboard" } ?? false)
        other.model.toggleDisclosure(plain.rows[0].id)
        XCTAssertFalse(plain.rows[0].parameters[0].menu?.items.contains { $0.title == "Add to Dashboard" } ?? false)
    }

    private func choose(_ item: NSMenuItem?) throws {
        let item = try XCTUnwrap(item)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    func testTheStripListsAndLinksByMenu() throws {
        setChain([FXInstance(.blur), FXInstance(.title), FXInstance(.blur)])
        setChain([FXInstance(.invert)], deck: 2)
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 0, y: 0))
        edit(knob)
        let menu = try XCTUnwrap(view.strip.linkMenu())
        // Decks 3 and 4 are not open, but their faders can be linked.
        XCTAssertEqual(menu.items.map(\.title).prefix(5), ["Deck 1", "Deck 2", "Deck 3", "Deck 4", "Master"])
        XCTAssertEqual(menu.items.map(\.state).prefix(5), [.mixed, .off, .off, .off, .off])
        XCTAssertFalse(menu.items.contains { $0.title.hasPrefix("Mini") }, "mini decks only while they are open")
        XCTAssertFalse(menu.items.contains { $0.title == "Playlist" }, "nothing of it for a knob")
        XCTAssertEqual(menu.items[2].submenu?.items.map(\.title), ["Volume", "Rate Fader"])
        let deck = try XCTUnwrap(menu.items[0].submenu)
        XCTAssertEqual(deck.items.map(\.title).prefix(4), ["Volume", "Rate Fader", "Effects", "Blur"])
        XCTAssertTrue(deck.items[2].isSectionHeader)
        XCTAssertEqual(deck.items.last?.title, "Blur 2")
        XCTAssertEqual(deck.items[3].submenu?.items.map(\.title), ["Mix", "Radius"])
        XCTAssertEqual(deck.items[3].submenu?.items.map(\.state), [.off, .on])
        XCTAssertFalse(deck.items[4].submenu?.items.contains { $0.title == "Text" } ?? true)
        try choose(deck.items.last?.submenu?.items[0])
        try choose(deck.items[0])
        XCTAssertEqual(try control(knob).links.map(\.target), [
            .effect(radius()), .effect(target("blur", .mix, number: 2)), .app(.init(surface: 1, action: .volume)),
        ])
        try choose(view.strip.linkMenu()?.items[0].submenu?.items[0])
        XCTAssertEqual(try control(knob).links.count, 2, "chosen again, it is unlinked")
    }

    /// With FX disabled nothing of the effects is offered, and an open mini deck still is.
    func testTheStripOffersNoEffectsWhileFXIsDisabled() throws {
        let mini = PlayerViewModel(miniDeckNumber: 101)
        players.append(mini)
        engine.updateDecks([1: players[0], 2: players[1], 101: mini])
        setChain([FXInstance(.blur)])
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 0, y: 0))
        edit(knob)
        XCTAssertNil(model.reach.absence(of: .effect(radius())))
        engine.setDisabled(true)
        XCTAssertEqual(model.reach.absence(of: .effect(radius())), "FX is disabled in Settings")
        let menu = try XCTUnwrap(view.strip.linkMenu())
        XCTAssertEqual(menu.items.first { $0.title == "Deck 1" }?.submenu?.items.map(\.title), ["Volume", "Rate Fader"])
        XCTAssertTrue(menu.items.contains { $0.title == "Mini 1" })
        engine.setDisabled(false)
        XCTAssertNil(model.reach.absence(of: .effect(radius())))
        XCTAssertEqual(try control(knob).links.count, 1)
    }

    /// A button's menu has everything, and presets.
    func testAButtonsMenuAndRows() throws {
        let library = FXPresetLibrary(directory: url.deletingLastPathComponent().appendingPathComponent("Effect Presets", isDirectory: true))
        let wash = try library.save(named: "Wash", chain: FXChain([FXInstance(.blur)]))
        engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false, presets: library)
        engine.updateDecks([1: players[0]])
        let model = DashboardModel(profile: profile, engine: engine, app: app, midi: midi)
        let strip = DashboardStripView(model: model)
        let button = add(.button, [])
        model.setEditing(true)
        model.select([button])
        strip.reconcile()
        func rows() -> [String] {
            func texts(_ view: NSView) -> [String] {
                ((view as? RoundedControlButton)?.attributedTitle.string).map { [$0] } ?? view.subviews.flatMap(texts)
            }
            return texts(strip).filter { $0.contains("press") || $0.contains("held") || $0.contains("→") }
        }

        let menu = try XCTUnwrap(strip.linkMenu())
        var titles = ["Deck 1", "Deck 2", "Deck 3", "Deck 4", "Master"]
        titles += MappingSurface.all.filter { $0.isAvailable && $0.category != nil && $0.id != 5 }.map { String(localized: $0.title) }
        XCTAssertEqual(menu.items.map(\.title), titles)
        let deck = try XCTUnwrap(menu.items[0].submenu)
        XCTAssertEqual(deck.items.first { $0.title == "Hot Cues" }?.submenu?.items.count, 8)
        for gone in ["Hot Cue Shift", "Open File", "Jog Wheel", "Jog Ring"] { XCTAssertNil(deck.item(withTitle: gone), gone) }
        XCTAssertEqual(deck.items.suffix(2).map(\.title), ["Effects", "Load Preset"])
        XCTAssertNil(menu.items[1].submenu?.item(withTitle: "Load Preset"), "a closed deck has no chain")

        try choose(deck.item(withTitle: "Play/Pause"))
        try choose(deck.item(withTitle: "Cue"))
        try choose(deck.item(withTitle: "Hot Cues")?.submenu?.items[2])
        try choose(deck.item(withTitle: "Load Preset")?.submenu?.item(withTitle: "Wash"))
        XCTAssertEqual(try control(button).links.map(\.target), [
            .app(.init(surface: 1, action: .playPause)), .app(.init(surface: 1, action: .cue)),
            .app(.init(surface: 1, action: .hotCue3)), .preset(.init(scope: .deck(1), id: wash.id)),
        ])
        strip.reconcile()
        XCTAssertEqual(rows(), ["Off → On", "While held", "On each press", "On each press"])
        let again = try XCTUnwrap(strip.linkMenu()?.items[0].submenu)
        XCTAssertEqual(again.item(withTitle: "Hot Cues")?.state, .mixed)
        XCTAssertEqual(again.item(withTitle: "Play/Pause")?.state, .on)
    }

    /// The strip names the inputs of the selected control, whatever the control is called.
    func testTheStripShowsTheInputs() async throws {
        setChain([FXInstance(.blur)])
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 0, y: 0))
        let button = addShown(.button, at: .init(x: 1, y: 0))
        model.rename(knob, to: "CC 99")
        try map(knob, cc: 21)
        let inputs = view.strip.inputs
        edit(knob)
        XCTAssertFalse(inputs.isHidden)
        XCTAssertEqual(inputs.rows.map(\.label.stringValue), ["CC 21 (Ch1)"])
        XCTAssertEqual(inputs.rows[0].devicePopup.titleOfSelectedItem, "All")

        model.select([button])
        await nextTurn()
        XCTAssertTrue(inputs.rows.isEmpty)
        // Mapped meanwhile, as in Settings.
        try map(button, note: 36)
        await nextTurn()
        XCTAssertEqual(view.strip.nameField.textField.placeholderAttributedString?.string, "Note 36 (Ch1)", "named as the input is shown")
        XCTAssertTrue(midi.store.setMapping(MIDIMap(target: .dashboard(try control(button).mappingTarget), oscAddress: "/pad/1")))
        await nextTurn()
        XCTAssertEqual(inputs.rows.map(\.label.stringValue), ["Note 36 (Ch1)", "OSC /pad/1"])
        XCTAssertEqual(inputs.rows.map(\.devicePopup.isHidden), [false, true], "only MIDI has devices")
        view.strip.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(inputs.frame.minY, view.strip.nameField.frame.maxY)
        XCTAssertLessThan(inputs.frame.maxY, view.strip.linkButton.frame.minY)
        XCTAssertLessThanOrEqual(inputs.rows[1].frame.maxY, inputs.bounds.maxY)

        inputs.rows[0].removeButton.performClick(nil)
        await nextTurn()
        XCTAssertEqual(inputs.rows.map(\.label.stringValue), ["OSC /pad/1"])
        model.undoManager.undo()
        await nextTurn()
        XCTAssertEqual(inputs.rows.map(\.label.stringValue), ["Note 36 (Ch1)", "OSC /pad/1"])
        model.undoManager.redo()
        await nextTurn()
        XCTAssertEqual(inputs.rows.map(\.label.stringValue), ["OSC /pad/1"])
        // Used by something else since, it stays there.
        model.undoManager.undo()
        model.undoManager.redo()
        try map(addShown(.button, at: .init(x: 2, y: 0)), note: 36)
        model.undoManager.undo()
        XCTAssertEqual(midi.store.mappings(for: .dashboard(try control(button).mappingTarget)).map(\.kind), [.osc])

        model.select([knob, button])
        await nextTurn()
        XCTAssertTrue(inputs.isHidden)
    }

    /// The strip limits a MIDI input to a device, as Settings does.
    func testTheStripChoosesTheDevice() async throws {
        let service = MIDIService.shared, sources = service.availableSources
        defer { service.availableSources = sources }
        service.availableSources = [MIDIDeviceInfo(endpointRef: 2, name: "X1", uniqueID: 43),
                                    MIDIDeviceInfo(endpointRef: 1, name: "Test", uniqueID: 42)]
        let knob = addShown(.knob, at: .init(x: 0, y: 0))
        try map(knob, cc: 21)
        edit(knob)
        let popup = try XCTUnwrap(view.strip.inputs.rows.first).devicePopup
        XCTAssertEqual(popup.itemTitles, ["All", "Test", "X1"])
        func choose(_ index: Int) {
            popup.selectItem(at: index)
            popup.sendAction(popup.action, to: popup.target)
        }
        func device() throws -> String? { midi.store.mappings(for: .dashboard(try control(knob).mappingTarget)).first?.deviceDisplayName }

        choose(2)
        XCTAssertEqual(try device(), "X1")
        cc(21, 127)
        XCTAssertEqual(try control(knob).value, 0, "another device does not turn it")
        // Its own choice stays there without the device.
        service.availableSources = []
        await nextTurn()
        XCTAssertEqual(popup.itemTitles, ["All", "X1 (Disconnected)"])
        XCTAssertEqual(popup.titleOfSelectedItem, "X1 (Disconnected)")

        choose(0)
        XCTAssertEqual(try device(), "All")
        cc(21, 127)
        XCTAssertEqual(try control(knob).value, 1)
        model.undoManager.undo()
        XCTAssertEqual(try device(), "X1")
        model.undoManager.undo()
        XCTAssertEqual(try device(), "All")
        await nextTurn()
        XCTAssertEqual(popup.titleOfSelectedItem, "All")

        // Undone, only the device goes back: Settings set the encoding since.
        service.availableSources = [MIDIDeviceInfo(endpointRef: 1, name: "Test", uniqueID: 42)]
        await nextTurn()
        choose(1)
        var input = try XCTUnwrap(midi.store.mappings(for: .dashboard(try control(knob).mappingTarget)).first)
        XCTAssertEqual(input.deviceDisplayName, "Test")
        input.relativeMode = .binaryOffset
        XCTAssertTrue(midi.store.setMapping(input))
        model.undoManager.undo()
        input = try XCTUnwrap(midi.store.mappings(for: .dashboard(try control(knob).mappingTarget)).first)
        XCTAssertEqual(input.relativeMode, .binaryOffset)
        XCTAssertEqual(input.deviceDisplayName, "All")
        // Removed there, it stays so.
        await nextTurn()
        choose(1)
        input = try XCTUnwrap(midi.store.mappings(for: .dashboard(try control(knob).mappingTarget)).first)
        XCTAssertEqual(input.deviceDisplayName, "Test")
        midi.store.removeMapping(for: input.target, kind: .midi)
        model.undoManager.undo()
        XCTAssertNil(try device())
    }

    func testDevicesOfTheSameNameKeepTheirPlaces() {
        let sources = (1...8).map { MIDIDeviceInfo(endpointRef: UInt32($0), name: "X1", uniqueID: Int32($0)) }
        for _ in 0..<50 { XCTAssertEqual(MIDIDeviceOption.all(from: sources.shuffled()).map(\.id), Array(1...8)) }
    }

    /// Dragging a link's end in the strip moves the effect along, and is one edit.
    func testALinksEndsAreDragged() throws {
        setChain([FXInstance(.blur)])
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 0, y: 0))
        engine.set(0.1, of: radius())
        edit(knob)
        func find(_ view: NSView) -> DashboardLinkRangeView? {
            (view as? DashboardLinkRangeView) ?? view.subviews.lazy.compactMap(find).first
        }
        let range = try XCTUnwrap(find(view.strip))
        range.superview?.layoutSubtreeIfNeeded()
        func mouse(_ type: NSEvent.EventType, _ fraction: CGFloat) -> NSEvent {
            let point = NSPoint(x: 5 + (range.bounds.width - 10) * fraction, y: range.bounds.midY)
            return NSEvent.mouseEvent(with: type, location: range.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        range.mouseDown(with: mouse(.leftMouseDown, 0.95))
        for fraction in [0.9, 0.7, 0.6] { range.mouseDragged(with: mouse(.leftMouseDragged, fraction)) }
        range.mouseUp(with: mouse(.leftMouseUp, 0.6))
        XCTAssertEqual(try XCTUnwrap(control(knob).links.first?.to), 0.06, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.06, accuracy: 1e-4)
        range.mouseDown(with: mouse(.leftMouseDown, 0.1))
        range.mouseUp(with: mouse(.leftMouseUp, 0.1))
        XCTAssertEqual(try XCTUnwrap(control(knob).links.first?.from), 0.01, accuracy: 1e-4)
        model.undoManager.undo()
        model.undoManager.undo()
        XCTAssertEqual(try control(knob).links.first, DashboardLink(target: radius(), from: 0, to: 0.1))
    }

    /// Values on the move reach the window once a turn, and only while it shows.
    func testAClosedWindowDoesNoWork() async throws {
        setChain([FXInstance(.blur)])
        let knob = addShown(.knob, [DashboardLink(target: radius(), from: 0, to: 0.1)], at: .init(x: 0, y: 0))
        // Once it counts as visible, it goes on doing so for some milliseconds after it closed. That
        // comes as an event, and not at all with the display asleep.
        let deadline = Date().addingTimeInterval(1)
        while !window.occlusionState.contains(.visible), Date() < deadline {
            let event = NSApplication.shared.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true)
            if let event { NSApp.sendEvent(event) }
        }
        window.close()
        await nextTurn()
        let before = try controlView(knob).look.value
        engine.set(0.1, of: radius())
        engine.flush()
        await nextTurn()
        XCTAssertEqual(try controlView(knob).look.value, before)
        controller.showWindow()
        XCTAssertEqual(try controlView(knob).look.value, 1)
    }
}
