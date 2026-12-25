import AppKit
import Combine
import SwiftUI

/// The deck window's content: the video, the title row, the scene that holds the waveform, the
/// still image controls, the web importer or the preflight, the timeline, the controls, the rate
/// fader and the hot cue row. The deck starts with its window and stops when the window closes.
final class DeckWindowRootView: DeckModelView {
    static let background = DeckLayout.background
    private static let sceneTransitionDuration: TimeInterval = 0.22

    let deck: DeckController
    private let presentation = HotCuePresentation()
    private let importModel = DeckWebVideoImportModel()

    private let resizer = DeckHotCueWindowResizer { AppDelegate.deckMinimumSize(for: $0, hotCueHeight: $1) }
    private let videoOverlay: DeckVideoOverlayView
    private let titleRow: DeckTitleRowView
    private var windowDrag = WindowHeaderDrag()
    private let sceneView = DeckSceneView()
    private let waveformStrip: DeckWaveformStripView
    private var stillControls: DeckStillImageControlsView?
    private var importHost: NSView?
    private var preflightHost: NSView?
    private let lockNotice = DeckMediaLockedNoticeView()
    private let overviewBar: DeckOverviewBarView
    private let statusLine: DeckStatusLineView
    private let controlsRow: DeckControlsRowView
    private let rateFader: DeckRateFaderView
    private let hotCueReveal: DeckHotCueRevealView

    private var scene: Scene = .waveform
    private var isImportShown = false
    private var isPreflightShown = false
    private var isStillImageShown = false
    private var isLockNoticeShown = false
    private var isHotCueExpanded = false
    /// The Dual Deck window's content while the deck's parts are there; nil while they are here.
    private weak var partsHost: NSView?
    var hiddenWindow: NSWindow? { didSet { if hiddenWindow == nil { isNew = false } } }
    /// Opened with its window hidden, which has not been shown since.
    private var isNew = false
    /// The panel's height while the window grows for the hot cues; `nil` fills the window.
    private var panelHeight: CGFloat?
    private var layoutSize: NSSize = .zero

    enum Scene { case preflight, webImport, stillImage, waveform }

    init(deck: DeckController) {
        self.deck = deck
        let player = deck.player
        let waveform = Self.shownWaveform(player: player, waveform: deck.waveform)
        videoOverlay = DeckVideoOverlayView(player: player, midi: deck.midi)
        titleRow = DeckTitleRowView(player: player, servers: SyphonServerBrowser.shared.$servers.eraseToAnyPublisher(),
                                    updater: .shared)
        waveformStrip = DeckWaveformStripView(player: player, midi: deck.midi, waveform: waveform)
        overviewBar = DeckOverviewBarView(player: player, sync: deck.sync, waveform: waveform)
        statusLine = DeckStatusLineView(player: player, sync: deck.sync)
        controlsRow = DeckControlsRowView(player: player, midi: deck.midi, sync: deck.sync,
                                          revealProgress: presentation.$revealHeight
                                              .map { $0 / HotCuePresentation.expandedHeight }
                                              .eraseToAnyPublisher())
        rateFader = DeckRateFaderView(player: player, midi: deck.midi, settings: .shared,
                                      beatGrid: waveform.map { $0?.beatGrid }.removeDuplicates(by: ===)
                                          .eraseToAnyPublisher())
        hotCueReveal = DeckHotCueRevealView(player: player, midi: deck.midi, presentation: presentation)
        super.init(frame: NSRect(x: 0, y: 0, width: AppDelegate.deckMinWidth, height: AppDelegate.deckMinHeight))
        wantsLayer = true
        layer?.backgroundColor = Self.background.cgColor

        addSubview(resizer)
        addSubview(videoOverlay)
        addSubview(titleRow)
        addSubview(sceneView)
        sceneView.addSubview(waveformStrip)
        sceneView.addSubview(lockNotice)
        addSubview(overviewBar)
        addSubview(statusLine)
        addSubview(controlsRow)
        addSubview(rateFader)

        videoOverlay.makeAudioOutputPicker = { [weak player] dismiss in
            guard let player else { return nil }
            let selection = Binding(get: { player.deckAudioOutput }, set: { player.deckAudioOutput = $0 })
            let controller = NSHostingController(rootView: AudioOutputPopover(selection: selection, dismiss: dismiss))
            controller.sizingOptions = .preferredContentSize
            return controller
        }
        titleRow.actions = DeckTitleRowView.Actions(
            toggleURLImport: { [weak self] in self?.importModel.isPresented.toggle() },
            showWebBrowser: { [weak player] in
                guard let player else { return }
                DeckWebBrowser.show(for: player)
            },
            showWebBrowserWindow: { WebBrowserWindowController.shared.showWindow() },
            newDeck: { AppDelegate.openNewDeck() },
            newMiniDeck: { MiniDeckWindows.openNew() },
            deckWindows: Self.menuEntries(.decks),
            showPlaylist: { PlaylistWindowController.shared.showWindow() },
            showEffects: { [weak player] in EffectsWindowController.shared.show(for: player?.syphonInstanceNumber) },
            showMasterOutput: { MasterOutputWindowController.shared.showWindow() },
            showMasterLayers: { LayersWindowController.showWithMasterOutput() },
            toolWindows: Self.menuEntries(.control),
            showDashboard: { DashboardWindows.shared.showFront() },
            showSettings: { SettingsWindowController.shared.showWindow() },
            closeWindow: { [weak self] in self?.window?.close() }
        )
        sceneView.onLayout = { [weak self] in self?.layoutScene() }
        // The tempo the fader shows: the linked browser tab's while its input is active.
        rateFader.onStepTempo = { [weak deck, weak player] doubling in
            guard let deck, let player else { return }
            if player.browserInputActive {
                player.linkedBrowserTab?.analysis.stepBeatGridTempo(doubling: doubling)
            } else {
                deck.waveform.stepBeatGridTempo(doubling: doubling)
            }
        }
        controlsRow.onToggleHotCues = { [weak self] in self?.toggleHotCues() }
        controlsRow.onShowEffects = { [weak self] in self?.titleRow.actions.showEffects() }
        resizer.onRevealHeightChange = { [weak self] height in
            guard let self else { return }
            self.presentation.reveal(to: height)
            self.updateHotCueReveal()
        }
        resizer.onPanelHeightChange = { [weak self] height in
            self?.panelHeight = height
            self?.needsLayout = true
        }

        registerForDraggedTypes(NSPasteboard.deckMediaTypes)
        observe(player.$isStillImage)
        observe(player.$isPDF)
        // A longer page number widens a PDF's controls row, which the video makes room for.
        observe(player.$pdfPageCount)
        observe(player.mediaLoadPreflight.$state)
        observe(player.$isMediaChangeBlockedNoticeVisible)
        observe(importModel.$isPresented)
        importModel.follow(player)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func menuEntries(_ section: ToolWindow.MenuSection) -> [DeckTitleRowView.ToolWindowEntry] {
        ToolWindow.all.filter { $0.section == section }.map { window in
            .init(title: window.title, symbol: window.symbol, show: { window.controller.showWindow() })
        }
    }

    /// The waveform a deck shows: the linked browser tab's while its input is active.
    private static func shownWaveform(player: PlayerViewModel,
                                      waveform: WaveformViewModel) -> AnyPublisher<WaveformData?, Never> {
        Publishers.CombineLatest3(player.$browserInputActive, player.webSound.$waveformData, waveform.$waveformData)
            .map { browserActive, browserData, fileData in browserActive ? browserData : fileData }
            .eraseToAnyPublisher()
    }

    // MARK: Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            deck.start()
        } else {
            // The window is closing: its delegate takes the deck out of it.
            hiddenWindow = nil
            resizer.stopAnimation()
            videoOverlay.stop()
            deck.stop()
        }
    }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        let preflightActive = player.mediaLoadPreflight.isActive
        let preflightStarted = preflightActive && !isPreflightShown
        let importToggled = importModel.isPresented != isImportShown
        isPreflightShown = preflightActive
        isImportShown = importModel.isPresented
        titleRow.isURLImportPresented = isImportShown

        if player.isStillImage != isStillImageShown {
            isStillImageShown = player.isStillImage
            if isStillImageShown {
                overviewBar.removeFromSuperview()
                statusLine.removeFromSuperview()
            } else {
                let host = partsHost ?? self
                host.addSubview(overviewBar, positioned: .below, relativeTo: controlsRow)
                host.addSubview(statusLine, positioned: .below, relativeTo: controlsRow)
            }
        }
        let newScene: Scene = preflightActive ? .preflight
            : isImportShown ? .webImport
            : player.isStillImage ? .stillImage
            : .waveform
        if newScene != scene {
            // Only opening or closing the importer slides the scenes; the rest swap at once.
            setScene(newScene, animated: importToggled && !preflightStarted && window != nil)
        }
        setLockNoticeShown(player.isMediaChangeBlockedNoticeVisible)
        setNeedsPartsLayout()

        // A load that needs checking replaces the importer.
        if preflightStarted, importModel.isPresented { importModel.isPresented = false }
    }

    private func toggleHotCues() {
        isHotCueExpanded.toggle()
        controlsRow.isHotCueExpanded = isHotCueExpanded
        hotCueReveal.isExpanded = isHotCueExpanded
        resizer.setExpanded(isHotCueExpanded)
        updateHotCueReveal()
        // Folding the row lets go of SHIFT, which only the row shows.
        if !isHotCueExpanded { deck.midi.setLocalHotCueShiftHeld(false) }
    }

    /// The hot cue row is in the window while it is unfolded or still folding.
    private func updateHotCueReveal() {
        let shown = isHotCueExpanded || presentation.revealHeight > 0
        if shown, hotCueReveal.superview == nil {
            addSubview(hotCueReveal)
        } else if !shown, hotCueReveal.superview != nil {
            hotCueReveal.removeFromSuperview()
        }
        needsLayout = true
        hotCueReveal.needsLayout = true
    }

    // MARK: Scenes

    private func sceneContent(_ scene: Scene) -> NSView {
        switch scene {
        case .waveform:
            return waveformStrip
        case .stillImage:
            if let stillControls { return stillControls }
            let view = DeckStillImageControlsView(player: player)
            stillControls = view
            return view
        case .webImport:
            if let importHost { return importHost }
            let host = Self.host(DeckWebVideoImportHost(model: importModel, player: player))
            importHost = host
            return host
        case .preflight:
            if let preflightHost { return preflightHost }
            let host = Self.host(MediaLoadPreflightView(preflight: player.mediaLoadPreflight).ignoresSafeArea())
            preflightHost = host
            return host
        }
    }

    private func existingSceneContent(_ scene: Scene) -> NSView? {
        switch scene {
        case .waveform: return waveformStrip
        case .stillImage: return stillControls
        case .webImport: return importHost
        case .preflight: return preflightHost
        }
    }

    private static func host<Content: View>(_ view: Content) -> NSView {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        return host
    }

    /// Shows `newScene`. Animated, the importer slides in from the trailing edge as the scene
    /// it covers slides out to the leading edge, both fading, and the reverse on closing.
    private func setScene(_ newScene: Scene, animated: Bool) {
        let oldScene = scene
        scene = newScene
        let outgoing = sceneContent(oldScene)
        let incoming = sceneContent(newScene)
        sceneView.addSubview(incoming, positioned: .below, relativeTo: lockNotice)
        let target = sceneFrame(for: newScene)
        guard animated, oldScene != .preflight, newScene != .preflight else {
            // Stops a slide still under way.
            sceneView.departing[ObjectIdentifier(incoming)] = nil
            incoming.layer?.removeAllAnimations()
            incoming.frame = target
            incoming.alphaValue = 1
            removeScene(oldScene)
            return
        }
        let width = sceneView.bounds.width
        let incomingOffset = newScene == .webImport ? width : -width
        let outgoingOffset = oldScene == .webImport ? width : -width
        if sceneView.departing[ObjectIdentifier(incoming)] == nil {
            incoming.frame = target.offsetBy(dx: incomingOffset, dy: 0)
            incoming.alphaValue = 0
        } else if let shown = incoming.layer?.presentation() {
            // Turning back mid-slide: from where it is on screen.
            incoming.frame = target.offsetBy(dx: shown.frame.minX - target.minX, dy: 0)
            incoming.alphaValue = CGFloat(shown.opacity)
        }
        sceneView.departing[ObjectIdentifier(incoming)] = nil
        sceneView.departing[ObjectIdentifier(outgoing)] = outgoingOffset
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.sceneTransitionDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            incoming.animator().frame = target
            incoming.animator().alphaValue = 1
            outgoing.animator().frame = sceneFrame(for: oldScene).offsetBy(dx: outgoingOffset, dy: 0)
            outgoing.animator().alphaValue = 0
        } completionHandler: { [weak self, weak outgoing] in
            guard let self else { return }
            self.setNeedsPartsLayout()
            guard let outgoing, self.sceneView.departing[ObjectIdentifier(outgoing)] != nil else { return }
            self.sceneView.departing[ObjectIdentifier(outgoing)] = nil
            self.removeScene(oldScene)
        }
    }

    /// Takes a scene out of the window, unless it is showing again. The importer and the
    /// preflight start afresh each time, as SwiftUI made them.
    private func removeScene(_ removed: Scene) {
        guard removed != scene, let view = existingSceneContent(removed) else { return }
        sceneView.departing[ObjectIdentifier(view)] = nil
        view.removeFromSuperview()
        view.alphaValue = 1
        switch removed {
        case .webImport: importHost = nil
        case .preflight: preflightHost = nil
        case .stillImage, .waveform: break
        }
    }

    private func sceneFrame(for scene: Scene) -> NSRect {
        // The Dual Deck window gives the scene the waveform's own place.
        scene == .waveform && partsHost == nil ? currentLayout().waveform : sceneView.bounds
    }

    // MARK: Lock notice

    private func setLockNoticeShown(_ shown: Bool) {
        guard shown != isLockNoticeShown else { return }
        isLockNoticeShown = shown
        lockNotice.setShown(shown, animated: window != nil)
    }

    // MARK: Layout

    private func currentLayout() -> DeckLayout {
        DeckLayout(size: bounds.size, panelHeight: panelHeight, revealHeight: presentation.revealHeight,
                   isStillImage: player.isStillImage, isPDF: player.isPDF, pdfPageCount: player.pdfPageCount,
                   scale: window?.backingScaleFactor ?? 2)
    }

    override func layout() {
        super.layout()
        if resizer.frame != bounds {
            resizer.frame = bounds
            resizer.needsLayout = true
        }
        guard partsHost == nil else { return }
        let layout = currentLayout()
        videoOverlay.frame = layout.video
        titleRow.frame = layout.titleRow
        sceneView.frame = layout.scene
        overviewBar.frame = layout.overviewBar
        statusLine.frame = layout.statusLine
        controlsRow.frame = layout.controlsRow
        rateFader.frame = layout.rateFader
        layoutScene()
        if hotCueReveal.superview != nil {
            hotCueReveal.frame = layout.hotCues
            hotCueReveal.row.labelWidth = layout.videoWidth
            hotCueReveal.needsLayout = true
        }
    }

    private func layoutScene() {
        lockNotice.frame = sceneView.bounds
        // A sliding scene is placed when its slide ends.
        if !isSceneAnimating { sceneContent(scene).frame = sceneFrame(for: scene) }
    }

    private func setNeedsPartsLayout() {
        needsLayout = true
        // This view does not lay out in its hidden window.
        if partsHost != nil { sceneView.needsLayout = true }
    }

    private var isSceneAnimating: Bool { !sceneView.departing.isEmpty }

    // MARK: Dropping media

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.deckMediaURL == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.deckMediaURL == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = sender.draggingPasteboard.deckMediaURL else { return false }
        openDropped(url)
        return true
    }
}

// MARK: - In the Dual Deck Window

extension DeckWindowRootView: DualDeckGuest {
    var player: PlayerViewModel { deck.player }
    var midi: MIDIViewModel { deck.midi }

    var parts: DeckParts {
        DeckParts(videoOverlay: videoOverlay, titleRow: titleRow, scene: sceneView, waveformStrip: waveformStrip,
                  overviewBar: overviewBar, statusLine: statusLine, controlsRow: controlsRow, rateFader: rateFader)
    }

    /// Back to front, as they were added.
    private var partViews: [NSView] {
        [videoOverlay, titleRow, sceneView] + (isStillImageShown ? [] : [overviewBar, statusLine]) + [controlsRow, rateFader]
    }

    var isUnused: Bool { isNew && player.isEmpty }

    /// For a deck that opens in the Dual Deck window: its own window waits, hidden.
    func openHidden(in window: NSWindow) {
        hiddenWindow = window
        isNew = true
    }

    func lendParts(to host: NSView) {
        partsHost = host
        parts.setInDualDeck(true)
        for view in partViews { host.addSubview(view) }
        sceneView.needsLayout = true
    }

    func takeBackParts() {
        guard partsHost != nil else { return }
        partsHost = nil
        parts.setInDualDeck(false)
        for view in partViews { addSubview(view) }
        needsLayout = true
    }

    func openDropped(_ url: URL) {
        guard player.openDropped(url) else { return }
        // An importer still open would cover the file; for a link it shows the download.
        if url.isFileURL { importModel.isPresented = false }
    }
}

/// Holds the scene views, clipped to the scene, and the ones sliding out.
private final class DeckSceneView: NSView {
    /// Views sliding out, by how far they move.
    var departing: [ObjectIdentifier: CGFloat] = [:]
    /// Places the scene, also where the deck's own window does not lay it out.
    var onLayout: () -> Void = {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        onLayout()
    }
}

// MARK: - Window Dragging

extension DeckWindowRootView {
    /// Whether a point is in the margin under the title bar, which moves the window as the
    /// title bar did before the window stopped moving by it. The video preview reaching up
    /// there is not margin.
    private func isUnderTitleBar(_ point: NSPoint) -> Bool {
        guard let window, !videoOverlay.frame.contains(point) else { return false }
        return point.y < window.frame.height - window.contentLayoutRect.height
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isUnderTitleBar(convert(event.locationInWindow, from: nil))
    }

    /// A Command-press moves the window without bringing it forward, as the title bar does.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    override func mouseDown(with event: NSEvent) {
        guard let window, isUnderTitleBar(convert(event.locationInWindow, from: nil)) else {
            windowDrag.cancel()
            return super.mouseDown(with: event)
        }
        windowDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, windowDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard windowDrag.mouseUp() else { return super.mouseUp(with: event) }
    }
}

// MARK: - Web importer

private struct DeckWebVideoImportHost: View {
    @ObservedObject var model: DeckWebVideoImportModel
    let player: PlayerViewModel

    var body: some View {
        WebVideoImportView(playerViewModel: player, urlText: $model.urlText, isPresented: $model.isPresented,
                           onEdit: model.beginEditing)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .ignoresSafeArea()
    }
}
