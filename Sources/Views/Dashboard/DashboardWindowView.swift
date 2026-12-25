import AppKit
import Combine

/// The Dashboard window's content. A 34 pt header with the profile's name and menu, its OFF | ON
/// switch, +, the pencil that starts editing and 🔗; the controls, which scroll both ways; and while
/// editing a strip for the selected one.
@MainActor
final class DashboardWindowView: HeaderMovedWindowView, NSMenuItemValidation {
    /// The header and the hairline under it, as in the Layers window.
    static let headerHeight = WindowChrome.headerHeight + 1
    static let defaultSize = size(for: DashboardLook.size(columns: 8, rows: 4))
    /// One row of controls, as wide as the header needs.
    static let minimumSize = size(for: NSSize(width: DashboardLook.size(columns: 5, rows: 1).width,
                                              height: DashboardLook.size(columns: 1, rows: 1).height))
    /// What the strip's rows need.
    static let editingWidth: CGFloat = 400
    private static let toolSize = NSSize(width: 24, height: WindowChrome.headerControlHeight)

    /// The window's content around that much of the grid.
    static func size(for grid: NSSize) -> NSSize { NSSize(width: grid.width, height: grid.height + headerHeight) }

    let model: DashboardModel
    /// Makes the window as large as the controls.
    var fitWindow: () -> Void = {} { didSet { grid.fitWindow = fitWindow } }
    /// The menu of the profile's name.
    var makeProfileMenu: () -> NSMenu = { NSMenu() }

    let profileButton = DashboardProfileButton()
    let onOffSwitch = OnOffSwitch()
    let addButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: toolSize)
    let editButton = ToolbarControlButton(symbol: "pencil", pointSize: 11, weight: .medium, size: toolSize)
    let mappingButton: InputMappingButton
    private let headerSeparator = NSView()
    let scrollView = NSScrollView()
    let grid: DashboardGridView
    let strip: DashboardStripView
    private let emptyLabel = DeckPassiveLabel("Add a knob, a fader or a button with +", font: .systemFont(ofSize: 11), color: DashboardLook.dimText)

    private var needsValues = false
    private var occlusionObserver: NSObjectProtocol?

    init(model: DashboardModel) {
        self.model = model
        grid = DashboardGridView(model: model)
        strip = DashboardStripView(model: model)
        mappingButton = InputMappingButton(midi: model.midi, pointSize: 11, size: Self.toolSize)
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor

        profileButton.onPress = { [weak self] in self?.showProfileMenu() }
        onOffSwitch.toolTip = "OFF: MIDI, OSC and keys do nothing here"
        onOffSwitch.onToggle = { [weak self] in self?.model.setOn($0) }
        addButton.toolTip = "Add a control"
        addButton.onPress = { [weak self] in self?.showAddMenu() }
        editButton.onPress = { [weak self] in
            guard let self else { return }
            self.endTyping()
            self.model.setEditing(!self.model.isEditing)
        }
        // What is typed counts before mapping mode ends the editing.
        mappingButton.onToggle = { [weak self] in self?.reconcile() }
        headerSeparator.wantsLayer = true
        headerSeparator.layer?.backgroundColor = FXLook.hairline.cgColor
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.documentView = grid
        strip.endTyping = { [weak self] in self?.endTyping() }
        model.revealSelection = { [weak self] in self?.revealSelection() }
        model.onTouch = { [weak self] in
            self?.grid.closeAddMenu()
            // The name that was being typed is an edit before the touch, and is undone after it.
            self?.endTyping()
        }

        for view in [profileButton, onOffSwitch, addButton, editButton, mappingButton, headerSeparator, scrollView, emptyLabel, strip] { addSubview(view) }

        observe(model.changes)
        observe(model.midi.dashboardMappingChanges)
        // The strip's menu of devices.
        observe(MIDIService.shared.$availableSources)
        model.valueChanges.sink { [weak self] in self?.setNeedsValues() }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        profileButton.name = model.profile.name
        onOffSwitch.isOn = model.isOn
        // As the layers are in their window. Not while the controls are worked on.
        scrollView.alphaValue = model.isOn || model.isEditing || model.midi.isMappingMode ? 1 : 0.52
        editButton.isActive = model.isEditing
        editButton.toolTip = model.isEditing ? "Done" : "Edit the controls"
        strip.isHidden = !model.isEditing
        emptyLabel.isHidden = model.isEditing || !model.controls.isEmpty
        needsLayout = true
        layoutSubtreeIfNeeded()
        grid.reconcile()
        strip.reconcile()
    }

    /// Values change hundreds of times a second: the controls look at theirs once on the next turn,
    /// and only while the window shows.
    private func setNeedsValues() {
        guard !needsValues, isShown else { return }
        needsValues = true
        DispatchQueue.main.async { [weak self] in self?.updateValues() }
    }

    func updateValues() {
        needsValues = false
        grid.updateValues()
        if model.isEditing { strip.updateValues() }
    }

    /// A window that has just closed still counts as visible in its occlusion state for some milliseconds.
    private var isShown: Bool {
        guard let window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = occlusionObserver { NotificationCenter.default.removeObserver(observer) }
        occlusionObserver = nil
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsValues() }
        }
    }

    /// What is typed in the name field counts, and the grid has the keys.
    func endTyping() {
        guard let window else { return }
        if model.isEditing {
            window.makeFirstResponder(grid)
        } else if window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
    }

    private func showProfileMenu() {
        endTyping()
        profileButton.popUp(makeProfileMenu(), at: NSPoint(x: 0, y: profileButton.bounds.height + 4))
    }

    private func showAddMenu() {
        endTyping()
        let menu = NSMenu()
        for item in DashboardGridView.addItems({ [weak self] in self?.model.add($0) }) { menu.addItem(item) }
        addButton.popUp(menu, at: NSPoint(x: 0, y: addButton.bounds.height + 4))
    }

    private func revealSelection() {
        reconcile()
        let frames = model.controls.filter { model.selection.contains($0.id) }.map { DashboardLook.frame(of: $0.place) }
        guard let first = frames.first else { return }
        let area = frames.dropFirst().reduce(first) { $0.union($1) }
        // Where the next touch goes, if there is room for both.
        if let cell = model.waiting?.cell { grid.scrollToVisible(DashboardLook.frame(of: cell)) }
        grid.scrollToVisible(area.insetBy(dx: -DashboardLook.padding, dy: -DashboardLook.padding))
        // Without the padding where there is no room for it.
        grid.scrollToVisible(area)
    }

    /// The columns that a window of that width has room for.
    static func columns(in width: CGFloat) -> Int {
        max(Int((width - DashboardLook.padding * 2 + DashboardLook.gap) / DashboardLook.pitch), 1)
    }

    // MARK: Undo

    @objc func undo(_ sender: Any?) { undoManagerForKeys?.undo() }
    @objc func redo(_ sender: Any?) { undoManagerForKeys?.redo() }

    /// What is being typed has its own undo.
    private var undoManagerForKeys: UndoManager? {
        if let editor = window?.firstResponder as? NSTextView { return editor.undoManager }
        return model.isEditing ? model.undoManager : nil
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return undoManagerForKeys?.canUndo ?? false
        case #selector(redo(_:)): return undoManagerForKeys?.canRedo ?? false
        default: return true
        }
    }

    // MARK: Layout

    override var headerDecorations: [NSView] { [headerSeparator] }

    override func mouseDown(with event: NSEvent) {
        endTyping()
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isInHeader(convert(event.locationInWindow, from: nil)) else { return super.menu(for: event) }
        let menu = NSMenu()
        menu.addItem(DeckClosureMenuItem(title: "Fit Window to Controls") { [weak self] in self?.fitWindow() })
        return menu
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let barMidY = WindowChrome.headerHeight / 2
        let toolY = (barMidY - Self.toolSize.height / 2).rounded()
        var x = width - 6
        for button in [mappingButton, editButton, addButton] {
            x -= Self.toolSize.width
            button.setFrame(shape: NSRect(origin: NSPoint(x: x, y: toolY), size: Self.toolSize))
            x -= ToolbarButtonLook.spacing
        }
        // The name starts where the other windows' titles do, and its highlight before it.
        let nameX = WindowChrome.trafficLightInset - DashboardProfileButton.inset
        let nameWidth = max(min(profileButton.fittingWidth, x - 6 - OnOffSwitch.size.width - 2 - nameX), 0)
        profileButton.setFrame(shape: NSRect(x: nameX, y: toolY, width: nameWidth, height: Self.toolSize.height))
        onOffSwitch.frame = NSRect(origin: NSPoint(x: nameX + nameWidth + 2, y: toolY), size: OnOffSwitch.size)
        headerSeparator.frame = NSRect(x: 0, y: Self.headerHeight - 1, width: width, height: 1)

        let stripHeight = strip.isHidden ? 0 : DashboardStripView.height
        let gridHeight = max(bounds.height - Self.headerHeight - stripHeight, 0)
        scrollView.frame = NSRect(x: 0, y: Self.headerHeight, width: width, height: gridHeight)
        scrollView.tile()
        grid.visibleSize = scrollView.contentSize
        strip.frame = NSRect(x: 0, y: bounds.height - DashboardStripView.height, width: width, height: DashboardStripView.height)
        let empty = emptyLabel.intrinsicContentSize
        emptyLabel.frame = NSRect(x: ((width - empty.width) / 2).rounded(), y: Self.headerHeight + ((gridHeight - empty.height) / 2).rounded(),
                                  width: ceil(empty.width), height: ceil(empty.height))
    }
}

/// The profile's name in place of a title, with the menu to change it (#334). Not mappable, so
/// without a border.
final class DashboardProfileButton: ToolbarControlButton {
    static let inset: CGFloat = 6
    private static let gap: CGFloat = 5
    private static let chevronWidth: CGFloat = 8

    var name = "" {
        didSet {
            guard name != oldValue else { return }
            toolTip = name
            needsDisplay = true
        }
    }

    init() { super.init(symbol: nil) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var label: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.88),
            .paragraphStyle: style,
        ])
    }

    /// Its width with the whole name.
    var fittingWidth: CGFloat { Self.inset * 2 + ceil(label.size().width) + Self.gap + Self.chevronWidth }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let label = label
        let height = ceil(label.size().height)
        // As high as the other windows' titles.
        label.draw(in: NSRect(x: Self.inset, y: (bounds.midY - height / 2).rounded() - PlaylistWindowLayout.toolbarTitleRaise,
                              width: max(bounds.width - Self.inset * 2 - Self.gap - Self.chevronWidth, 0), height: height))
        SymbolImageCache.draw("chevron.down", pointSize: 7, weight: .bold, color: .white.withAlphaComponent(0.5),
                              centeredIn: NSRect(x: bounds.maxX - Self.inset - Self.chevronWidth, y: 0,
                                                 width: Self.chevronWidth, height: bounds.height),
                              scale: window?.backingScaleFactor ?? 2)
    }
}

extension MIDIViewModel {
    /// Like `mappingChanges`, for the Dashboard's. Sends before the value is stored.
    var dashboardMappingChanges: AnyPublisher<Void, Never> {
        Publishers.Merge3(store.$mappings.map { _ in () }, store.$isMappingMode.map { _ in () }, store.$pendingDashboard.map { _ in () })
            .eraseToAnyPublisher()
    }
}
