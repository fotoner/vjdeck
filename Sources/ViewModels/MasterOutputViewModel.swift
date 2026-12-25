import AppKit
import Combine
import QuartzCore

enum MasterBlendMode: Int32, CaseIterable, Identifiable {
    case cut = 0
    case crossfade = 1
    case addition = 2
    case wipe = 3
    case glitch = 4
    case prism = 5
    case shatter = 6
    case bloom = 7
    case echoTrail = 8
    case filmBurn = 9
    case datamosh = 10
    case lumaMelt = 12
    case lumaMeltVertical = 20
    case venetian = 13
    case liquidGlass = 14
    case strobeCut = 15
    case projection = 21
    case pixelSort = 17
    case solarize = 18
    case tunnel = 19
    case panelSnap = 26
    case panelSlide = 29
    case impactCut = 27

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .cut:       return "Cut"
        case .crossfade: return "Crossfade"
        case .addition:  return "Addition"
        case .wipe:      return "Wipe"
        case .glitch:    return "Glitch"
        case .prism:     return "Prism"
        case .shatter:   return "Shatter"
        case .bloom:     return "Bloom"
        case .echoTrail: return "Echo Trail"
        case .filmBurn:  return "Film Burn"
        case .datamosh:  return "Datamosh"
        case .lumaMelt:  return "Luma Melt"
        case .lumaMeltVertical: return "Luma Melt V"
        case .venetian:  return "Venetian"
        case .liquidGlass: return "Liquid Glass"
        case .strobeCut: return "Strobe Cut"
        case .projection: return "Projection Sorcery"
        case .pixelSort: return "Pixel Sort"
        case .solarize:  return "Solarize"
        case .tunnel:    return "Tunnel"
        case .panelSnap: return "Panel Snap"
        case .panelSlide: return "Panel Slide"
        case .impactCut: return "Impact Cut"
        }
    }

    /// Where there is no room: the two longest names lose their second word.
    var shortLabel: String {
        switch self {
        case .projection: return "Projection"
        case .liquidGlass: return "Liquid"
        default: return label
        }
    }
}

@MainActor
final class MasterOutputViewModel: ObservableObject {
    struct RenderSnapshot {
        let crossfade: Float
        let transitionDirection: Float
        let transitionOrigin: Float
        let blendMode: Int32
        let masterOpacity: Float
        let fxChain: FXChain
        /// The chain waiting to take over from it at a beat.
        let nextFXChain: FXChain?
        let playerA: PlayerViewModel?
        let playerB: PlayerViewModel?
        let layerStack: MasterLayerStack
        let layerPlayers: [Int: PlayerViewModel]
    }

    private struct RenderState {
        var crossfade: Float = 0.5
        var transitionDirection: Float = 1.0
        var transitionOrigin: Float = 0.5
        var blendMode: Int32 = MasterBlendMode.crossfade.rawValue
        var masterOpacity: Float = 1.0
        var fx = FXChainTurn()
        var playerA: PlayerViewModel?
        var playerB: PlayerViewModel?
        var layerStack = MasterLayerStack()
        var layerPlayers: [Int: PlayerViewModel] = [:]
        /// → A or → B on its way: it places the crossfader instead of `crossfade`.
        var fade: MasterFade?
        var next: Next?

        /// What presses waiting for Quantize change at its moment (#243), or cues at their time,
        /// besides `fx`, which keeps its own.
        struct Next {
            let moment: BeatMoment
            var masterOpacity: Float?
            var layers: NextLayers?
            var fade: MasterFade?
        }

        /// For a frame that shows once `next`'s moment has come.
        mutating func takeNext() {
            guard let next else { return }
            if let opacity = next.masterOpacity { masterOpacity = opacity }
            if let layers = next.layers {
                layerStack = layers.stack
                layerPlayers = layers.players
            }
            if let fade = next.fade {
                let start = next.moment.due ?? CACurrentMediaTime()
                fade.begin(from: self.fade?.value(at: start) ?? crossfade, at: start)
                self.fade = fade
            }
        }
    }

    private struct NextLayers {
        let stack: MasterLayerStack
        let players: [Int: PlayerViewModel]
    }

    private static let deckAKey = "masterOutputDeckA"
    private static let deckBKey = "masterOutputDeckB"
    private static let crossfadeKey = "masterOutputCrossfade"
    private static let blendModeKey = "masterOutputBlendMode"
    private static let layerStackKey = "masterOutputLayerStack"
    private static let fadeBeatsKey = "masterOutputFadeBeats"

    /// Saved deck numbers to apply once decks register (survives Picker resets)
    private var pendingDeckA: Int?
    private var pendingDeckB: Int?

    @Published var deckA: Int? {
        didSet {
            if deckA != nil { pendingDeckA = nil }
            UserDefaults.standard.set(deckA ?? 0, forKey: Self.deckAKey)
        }
    }
    @Published var deckB: Int? {
        didSet {
            if deckB != nil { pendingDeckB = nil }
            UserDefaults.standard.set(deckB ?? 0, forKey: Self.deckBKey)
        }
    }
    /// Setting it is a hand on the fader: a fade on its way, or waiting to begin, stops there.
    /// During a fade it follows a few times a second; `fader` moves with every frame.
    @Published var crossfade: Float = 0.5 {
        didSet {
            guard !isFollowingFade else { return }
            let now = Date().timeIntervalSinceReferenceDate
            // The fade's place now, which `crossfade` may be a little behind.
            let previous = fade?.value(at: CACurrentMediaTime()) ?? oldValue
            endFade()
            if waitingFade != nil {
                waitingFade = nil
                quantizer.cancel(.crossfader)
            }
            updateRenderState { state in
                if crossfade > previous {
                    if state.transitionDirection < 0.0 || now - lastCrossfadeChangeTime > Self.transitionGestureResetInterval {
                        state.transitionOrigin = previous
                    }
                    state.transitionDirection = 1.0
                } else if crossfade < previous {
                    if state.transitionDirection > 0.0 || now - lastCrossfadeChangeTime > Self.transitionGestureResetInterval {
                        state.transitionOrigin = previous
                    }
                    state.transitionDirection = -1.0
                }
                state.crossfade = crossfade
                state.fade = nil
                state.next?.fade = nil
            }
            if crossfade != previous {
                lastCrossfadeChangeTime = now
            }
            fader.show(crossfade)
            refreshLook()
            debounceCrossfadeSave()
        }
    }
    let fader = MasterFaderPosition()

    /// How many beats → A and → B take; 0 goes there at once.
    static let fadeLengths = [0, 1, 2, 4, 8, 16]
    @Published var fadeBeats: Int = 0 {
        didSet { UserDefaults.standard.set(fadeBeats, forKey: Self.fadeBeatsKey) }
    }

    static func fadeLengthTitle(_ beats: Int) -> String {
        beats == 0 ? "Instant" : beats == 1 ? "1 beat" : "\(beats) beats"
    }

    /// The beats alone, where there is no room; Instant is 0.
    static func fadeLengthShortTitle(_ beats: Int) -> String { "\(beats)" }

    /// "8 beats (2 bars)", for the menu.
    static func fadeLengthMenuTitle(_ beats: Int) -> String {
        let bars = beats / 4
        return fadeLengthTitle(beats) + (bars == 0 ? "" : bars == 1 ? " (1 bar)" : " (\(bars) bars)")
    }
    @Published var blendMode: MasterBlendMode = .crossfade {
        didSet {
            updateRenderState { $0.blendMode = blendMode.rawValue }
            UserDefaults.standard.set(blendMode.rawValue, forKey: Self.blendModeKey)
        }
    }
    /// Setting it takes the place of an On/Off press that waits.
    @Published var masterOpacity: Float = 1.0 {
        didSet {
            if waitingMasterOpacity != nil {
                waitingMasterOpacity = nil
                quantizer.cancel(.master)
            }
            updateRenderState {
                $0.masterOpacity = masterOpacity
                $0.next?.masterOpacity = nil
            }
        }
    }

    /// Presses here wait for its beat or bar while it is on (#243).
    let quantizer: BeatQuantizer
    /// How → A, → B and Master's On/Off look, where that is not what they are now.
    struct PressLook: Equatable {
        /// The end of the fader whose button is lit: a fade goes there, or waits to.
        var crossfadeTarget: Float?
        /// A waiting On/Off shows this turn by turn with what it is.
        var masterIsOn: Bool?
    }
    @Published private(set) var pressLook = PressLook()
    /// The fade on its way, and the one waiting to begin.
    private var fade: MasterFade?
    private var waitingFade: MasterFade?
    private var fadeTimer: DispatchSourceTimer?
    private var isFollowingFade = false
    private var lastFadeFollow: CFTimeInterval = 0
    private var waitingMasterOpacity: Float?
    /// Layers that wait to be shown (true) or hidden.
    private var waitingLayers: [UUID: Bool] = [:]
    /// The layers once those have changed, as the renderer has them.
    private var nextLayers: NextLayers?
    @Published var isActive: Bool = false
    @Published private(set) var layerStack: MasterLayerStack = MasterLayerStack()
    /// Live display subtitle per open deck (loaded file, Syphon server, Browser title, or "Empty"),
    /// so Layers UI reads everything from this view model without touching `PlaylistViewModel.shared`.
    @Published private(set) var deckSubtitles: [Int: String] = [:]

    var isLayersModeEnabled: Bool {
        layerStack.isEnabled
    }

    /// Render-thread state — written from main, snapshotted by the display-link queue.
    nonisolated(unsafe) private var renderState = RenderState()
    private let renderStateLock = NSLock()

    private static let transitionGestureResetInterval: TimeInterval = 0.18
    private var lastCrossfadeChangeTime: TimeInterval = 0
    private var cancellables = Set<AnyCancellable>()
    private var deckSubtitleCancellables = Set<AnyCancellable>()
    private var crossfadeSaveWork: DispatchWorkItem?
    private var layerStackSaveWork: DispatchWorkItem?
    private var knownDecks = Set<Int>()
    /// Tracks decks in the order they were opened so newly created decks append at the bottom.
    private var deckCreationOrder: [Int] = []

    /// Until the decks saved last session have reopened, layers of decks that have not opened yet
    /// stay in the saved tree instead of being taken out (and later re-added at the bottom).
    private enum InitialDeckRestore {
        /// Ends at the first deck list that is not empty (view models made after launch, tests).
        case automatic
        /// The app is reopening its decks one by one; ends at `finishInitialDeckRestore()`.
        case explicit
        case finished
    }
    private var initialDeckRestore: InitialDeckRestore = .automatic
    /// The layer list changed while the initial deck restore held its save back; it is saved
    /// when the restore finishes even if that last sync changes nothing more.
    private var layerStackChangedDuringInitialDeckRestore = false

    var isAwaitingInitialDeckRestore: Bool { initialDeckRestore != .finished }
    private struct WeakRenderer { weak var value: MasterMixerRenderer? }
    private var fxRenderers: [WeakRenderer] = []

    var playerA: PlayerViewModel? {
        guard let a = deckA else { return nil }
        return PlaylistViewModel.shared.activeDecks[a]
    }

    var playerB: PlayerViewModel? {
        guard let b = deckB else { return nil }
        return PlaylistViewModel.shared.activeDecks[b]
    }

    @Published private(set) var availableDeckNumbers: [Int] = []

    /// The decks layers can show: decks 1–4 and the mini decks.
    private var layerDecks: [Int: PlayerViewModel] {
        Self.mergedDecks(PlaylistViewModel.shared.activeDecks, MiniDeckRegistry.shared.decks)
    }

    private static func mergedDecks(_ decks: [Int: PlayerViewModel],
                                    _ miniDecks: [Int: PlayerViewModel]) -> [Int: PlayerViewModel] {
        decks.merging(miniDecks) { deck, _ in deck }
    }

    /// The layer that shows a deck or mini deck, if it is in the tree.
    func regularLayer(forDeck deck: Int) -> MasterRegularLayer? {
        layerStack.regularLayer(forDeck: deck)
    }

    init(quantizer: BeatQuantizer? = nil) {
        self.quantizer = quantizer ?? .shared
        // Read saved values — store as pending until decks actually register
        pendingDeckA = Self.savedDeck(forKey: Self.deckAKey, default: 1)
        pendingDeckB = Self.savedDeck(forKey: Self.deckBKey, default: 2)

        let savedCrossfade = UserDefaults.standard.object(forKey: Self.crossfadeKey) != nil
            ? UserDefaults.standard.float(forKey: Self.crossfadeKey)
            : 0.5
        self.crossfade = savedCrossfade.isFinite
            ? max(0, min(1, savedCrossfade))
            : 0.5
        self.blendMode = UserDefaults.standard.object(forKey: Self.blendModeKey) != nil
            ? MasterBlendMode(rawValue: Int32(UserDefaults.standard.integer(forKey: Self.blendModeKey))) ?? .crossfade
            : .crossfade

        if let data = UserDefaults.standard.data(forKey: Self.layerStackKey),
           let decoded = try? JSONDecoder().decode(MasterLayerStack.self, from: data) {
            self.layerStack = decoded
        } else {
            self.layerStack = MasterLayerStack()
        }

        updateRenderState { state in
            state.crossfade = crossfade
            state.transitionOrigin = crossfade
            state.blendMode = blendMode.rawValue
            state.masterOpacity = masterOpacity
            state.layerStack = layerStack
            state.fx = FXChainTurn(fxChain)
        }
        fader.show(crossfade)
        if case let beats = UserDefaults.standard.integer(forKey: Self.fadeBeatsKey), Self.fadeLengths.contains(beats) {
            fadeBeats = beats
        }
        self.quantizer.changes
            .sink { [weak self] in self?.refreshLook() }
            .store(in: &cancellables)

        // Watch deck registration — apply pending assignments when decks appear
        // Mini decks show only as layers; A/B and its menus keep to decks 1–4.
        Publishers.CombineLatest(PlaylistViewModel.shared.$activeDecks, MiniDeckRegistry.shared.$decks)
            .map { decks, miniDecks in Self.mergedDecks(decks, miniDecks) }
            .sink { [weak self] decks in
                // Quitting: AppKit closes the deck windows after the save at quit, and each deck
                // unregisters. Those are not the user's closes, so A/B and the layers stay saved.
                guard let self, !AppTermination.hasBegun else { return }
                let current = Set(decks.keys)
                let removed = self.knownDecks.subtracting(current)
                let added = current.subtracting(self.knownDecks).sorted()
                self.knownDecks = current
                self.deckCreationOrder.removeAll { !current.contains($0) }
                self.deckCreationOrder.append(contentsOf: added)

                // Clear A/B only for decks that were registered then removed
                if let a = self.deckA, removed.contains(a) {
                    self.deckA = nil
                }
                if let b = self.deckB, removed.contains(b) {
                    self.deckB = nil
                }

                // Apply pending assignments when their deck registers
                if let pa = self.pendingDeckA, current.contains(pa) {
                    self.deckA = pa
                    self.pendingDeckA = nil
                }
                if let pb = self.pendingDeckB, current.contains(pb) {
                    self.deckB = pb
                    self.pendingDeckB = nil
                }

                if self.initialDeckRestore == .automatic && !decks.isEmpty {
                    self.initialDeckRestore = .finished
                }

                // Use the sink's decks param — activeDecks hasn't updated yet (@Published uses willSet)
                self.availableDeckNumbers = decks.keys.filter { !MiniDeckNumbers.isMini($0) }.sorted()
                self.observeDeckSubtitles(decks)
                self.applyDeckChange(decks)
            }
            .store(in: &cancellables)
    }

    /// The deck saved for A or B: `defaultDeck` when nothing was saved yet, nil for a saved `None`
    /// (0). A pre-release build saved its removed Browser source as -1, which also falls back to
    /// `defaultDeck`; deck numbers start at 1.
    private static func savedDeck(forKey key: String, default defaultDeck: Int) -> Int? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return defaultDeck }
        let saved = defaults.integer(forKey: key)
        if saved > 0 { return saved }
        return saved == 0 ? nil : defaultDeck
    }

    /// Call before the app reopens last session's decks: layers of decks that have not reopened
    /// yet keep their place, id and group state until `finishInitialDeckRestore()`.
    func beginInitialDeckRestore() {
        guard initialDeckRestore == .automatic else { return }
        initialDeckRestore = .explicit
    }

    /// Call once last session's decks have reopened: layers of decks that did not come back are
    /// taken out (and remembered), and the layer list is saved.
    func finishInitialDeckRestore() {
        guard initialDeckRestore != .finished else { return }
        initialDeckRestore = .finished
        applyDeckChange(layerDecks)
    }

    // MARK: - Layouts

    var layoutState: LayoutState.Master {
        .init(deckA: deckA ?? pendingDeckA, deckB: deckB ?? pendingDeckB, crossfade: fade?.target ?? crossfade,
              blendMode: blendMode.rawValue, fadeBeats: fadeBeats, opacity: masterOpacity, layers: layerStack)
    }

    /// Replaces everything set on Master Output and in the Layers window with a layout's. Its decks
    /// open in `openDecks`, after all others closed, and take their places as at launch.
    func restore(_ saved: LayoutState.Master, openDecks: () -> Void) {
        // Nothing pressed before must change it afterwards.
        disarmCues()
        for id in waitingLayers.keys { quantizer.cancel(.layer(id)) }
        waitingLayers = [:]
        crossfade = min(max(saved.crossfade, 0), 1)
        masterOpacity = min(max(saved.opacity, 0), 1)
        if let mode = MasterBlendMode(rawValue: saved.blendMode) { blendMode = mode }
        if Self.fadeLengths.contains(saved.fadeBeats) { fadeBeats = saved.fadeBeats }

        initialDeckRestore = .explicit
        deckA = nil
        deckB = nil
        pendingDeckA = saved.deckA
        pendingDeckB = saved.deckB
        applyLayerStack(saved.layers, debounceSave: true)
        openDecks()
        finishInitialDeckRestore()
        savePersistentState()
    }

    private func observeDeckSubtitles(_ decks: [Int: PlayerViewModel]) {
        deckSubtitleCancellables.removeAll()
        refreshDeckSubtitles(from: decks)
        for (number, player) in decks {
            // @Published emits in willSet: build the subtitle from the emitted values,
            // not from the player's properties, which still hold the previous ones.
            Self.subtitlePublisher(for: player)
                .sink { [weak self] next in
                    guard let self, self.deckSubtitles[number] != next else { return }
                    self.deckSubtitles[number] = next
                }
                .store(in: &deckSubtitleCancellables)
        }
    }

    private static func subtitlePublisher(for player: PlayerViewModel) -> AnyPublisher<String, Never> {
        let syphon = Publishers.CombineLatest(player.$syphonInputActive, player.$syphonInputServerName)
        let browser = Publishers.CombineLatest(player.$browserInputActive, player.$browserInputTitle)
        let file = Publishers.CombineLatest(player.$isVideoLoaded, player.$videoTitle)
        return Publishers.CombineLatest3(syphon, browser, file)
            .map { syphon, browser, file in
                subtitle(
                    syphonActive: syphon.0,
                    syphonServerName: syphon.1,
                    browserActive: browser.0,
                    browserTitle: browser.1,
                    isVideoLoaded: file.0,
                    videoTitle: file.1
                )
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    private func refreshDeckSubtitles(from decks: [Int: PlayerViewModel]) {
        var next: [Int: String] = [:]
        for (number, player) in decks {
            next[number] = Self.subtitle(for: player)
        }
        if deckSubtitles != next {
            deckSubtitles = next
        }
    }

    private static func subtitle(for player: PlayerViewModel) -> String {
        subtitle(
            syphonActive: player.syphonInputActive,
            syphonServerName: player.syphonInputServerName,
            browserActive: player.browserInputActive,
            browserTitle: player.browserInputTitle,
            isVideoLoaded: player.isVideoLoaded,
            videoTitle: player.videoTitle
        )
    }

    private static func subtitle(
        syphonActive: Bool,
        syphonServerName: String?,
        browserActive: Bool,
        browserTitle: String,
        isVideoLoaded: Bool,
        videoTitle: String
    ) -> String {
        if syphonActive {
            return "[Syphon] \(syphonServerName ?? "")"
        }
        if browserActive {
            return browserTitle.isEmpty ? "[Browser]" : "[Browser] \(browserTitle)"
        }
        if isVideoLoaded && !videoTitle.isEmpty {
            return videoTitle
        }
        return "Empty"
    }

    private(set) var fxChain = FXChain()
    /// Whether an effect is on: the FX button is cyan.
    @Published private(set) var hasActiveFX = false
    /// Settings' Disable FX: the chain is kept and draws nothing, and the window has no FX button.
    @Published private(set) var isFXDisabled = false
    /// What the renderers run.
    private var drawnFXChain: FXChain { isFXDisabled ? FXChain() : fxChain }
    /// That, with the chain that waits for a beat.
    private(set) var drawnFX = FXChainTurn()
    /// The sound its effects react to (#131), set by `FXAudioModel`.
    nonisolated let fxAudio = FXAudioListener()

    #if VJDECK_TESTING
    /// Chains received, so tests can tell one replacement from several.
    private(set) var fxChainSetCount = 0
    #endif

    /// Every edit also reaches each Master renderer's processor, like a deck's
    /// `setChain`, so bypass resets Feedback trails and Strobe phase even while
    /// Master draws nothing. `next` takes over at a beat (#243); `fxChain` stays the one set
    /// until then.
    func setFXChain(_ chain: FXChain, next: FXChainNext? = nil) {
        #if VJDECK_TESTING
        fxChainSetCount += 1
        #endif
        fxChain = chain
        drawFXChain(next: next)
    }

    func setFXDisabled(_ isDisabled: Bool) {
        guard isDisabled != isFXDisabled else { return }
        isFXDisabled = isDisabled
        drawFXChain(next: nil)
    }

    private func drawFXChain(next: FXChainNext?) {
        let chain = drawnFXChain
        let next = isFXDisabled ? nil : next
        let active = !chain.steps.isEmpty
        if hasActiveFX != active { hasActiveFX = active }
        let turn = FXChainTurn(chain, next: next)
        drawnFX = turn
        updateRenderState { $0.fx = turn }
        // Past its moment, frames already run the next one.
        let running = if let next, next.moment.hasBegun { next.chain } else { chain }
        for renderer in fxRenderers { renderer.value?.prepareFX(for: running) }
    }

    /// The preview and fullscreen renderers each keep their own FX history.
    func attachFXRenderer(_ renderer: MasterMixerRenderer) {
        fxRenderers.removeAll { $0.value == nil || $0.value === renderer }
        fxRenderers.append(WeakRenderer(value: renderer))
        renderer.prepareFX(for: drawnFXChain, always: true)
    }

    /// A deck about to open for one side does not also take the side it was saved for.
    func forgetSavedSide(ofDeck number: Int) {
        if pendingDeckA == number { pendingDeckA = nil }
        if pendingDeckB == number { pendingDeckB = nil }
    }

    func setDeckA(_ number: Int?) {
        pendingDeckA = nil
        deckA = number
        applyDeckChange(layerDecks)
    }

    func setDeckB(_ number: Int?) {
        pendingDeckB = nil
        deckB = number
        applyDeckChange(layerDecks)
    }

    // MARK: - Master Layers

    func setLayersModeEnabled(_ enabled: Bool) {
        guard layerStack.isEnabled != enabled else { return }
        var updated = layerStack
        updated.isEnabled = enabled
        applyLayerStack(updated, debounceSave: false)
    }

    func toggleLayersMode() {
        setLayersModeEnabled(!layerStack.isEnabled)
    }

    @discardableResult
    func addGroupLayer(intoGroup groupID: UUID? = nil) -> UUID {
        var updated = layerStack
        let id = updated.addGroupLayer(intoGroup: groupID)
        applyLayerStack(updated, debounceSave: false)
        return id
    }

    /// Removes a group layer by promoting its children back into the parent list.
    /// Live deck layers and the A-B Mixer layer are never deleted here (close a deck window to remove it).
    @discardableResult
    func removeGroupLayer(id: UUID) -> Bool {
        guard case .group = layerStack.node(for: id) else { return false }
        var updated = layerStack
        guard updated.remove(id: id, deleteChildren: false) else { return false }
        applyLayerStack(updated, debounceSave: false)
        return true
    }

    @discardableResult
    func moveLayer(id: UUID, to destination: MasterLayerStack.MoveDestination) -> Bool {
        var updated = layerStack
        guard updated.move(id: id, destination: destination) else { return false }
        applyLayerStack(updated, debounceSave: false)
        return true
    }

    func setLayerEnabled(id: UUID, enabled: Bool) {
        updateLayer(id: id, debounceSave: false) { $0.enabled = enabled }
    }

    func toggleLayerEnabled(id: UUID) {
        updateLayer(id: id, debounceSave: false) { $0.enabled.toggle() }
    }

    /// The layer's eye button, here, on a mini deck or mapped: shows or hides the layer, or while
    /// Quantize is on waits to. Pressed again while it waits, it no longer does.
    func pressLayerEnabled(id: UUID) {
        quantizer.settle()
        guard quantizer.isOn else { return toggleLayerEnabled(id: id) }
        guard let layer = layerStack.node(for: id) else { return }
        guard !stopWaiting(forLayer: id) else { return }
        waitingLayers[id] = !layer.enabled
        nextLayers = layersAfterWait(from: layerStack, decks: layerDecks)
        let moment = quantizer.wait(for: .layer(id)) { [weak self] in self?.applyWaitingLayers() }
        updateNext(at: moment) { $0.layers = nextLayers }
    }

    /// Shows or hides the layer now, in place of what it waits for.
    func setLayerEnabledNow(id: UUID, enabled: Bool) {
        quantizer.settle()
        stopWaiting(forLayer: id)
        setLayerEnabled(id: id, enabled: enabled)
    }

    /// False when it did not wait.
    @discardableResult
    private func stopWaiting(forLayer id: UUID) -> Bool {
        guard waitingLayers.removeValue(forKey: id) != nil else { return false }
        quantizer.cancel(.layer(id))
        nextLayers = layersAfterWait(from: layerStack, decks: layerDecks)
        updateRenderState { $0.next?.layers = nextLayers }
        return true
    }

    /// What the eye of a layer that waits shows now, where that is not what it is.
    func waitingLayerLook(id: UUID) -> Bool? {
        guard let enabled = waitingLayers[id], quantizer.showsNext(.layer(id)) == true else { return nil }
        return enabled
    }

    /// Whether a layer that waits will show; nil when it does not wait.
    func waitingLayerState(id: UUID) -> Bool? { waitingLayers[id] }

    /// All waiting layers at once: they change in the same frame.
    private func applyWaitingLayers() {
        guard !waitingLayers.isEmpty else { return }
        waitingLayers = [:]
        if let nextLayers { applyLayerStack(nextLayers.stack, debounceSave: false) }
    }

    /// The layers once those that wait have changed; nil when none waits.
    var nextLayerStack: MasterLayerStack? { nextLayers?.stack }

    /// `stack` once the waiting layers have changed; nil when none waits.
    private func layersAfterWait(from stack: MasterLayerStack, decks: [Int: PlayerViewModel]) -> NextLayers? {
        guard !waitingLayers.isEmpty else { return nil }
        var next = stack
        for (id, enabled) in waitingLayers { _ = next.update(id: id) { $0.enabled = enabled } }
        if next.isABMixerEnabled != stack.isABMixerEnabled { syncDecks(in: &next, with: decks) }
        return NextLayers(stack: next, players: Self.resolvedLayerPlayers(for: next, from: decks))
    }

    func setLayerOpacity(id: UUID, opacity: Float) {
        updateLayer(id: id, debounceSave: true) { $0.opacity = opacity }
    }

    func setLayerBlendMode(id: UUID, blendMode: MasterLayerBlendMode) {
        updateLayer(id: id, debounceSave: false) { $0.blendMode = blendMode }
    }

    func setLayerAlphaMode(id: UUID, alphaMode: MasterLayerAlphaMode) {
        updateLayer(id: id, debounceSave: false) { $0.alphaMode = alphaMode }
    }

    func toggleLayerAlphaMode(id: UUID) {
        updateLayer(id: id, debounceSave: false) { $0.alphaMode = $0.alphaMode.toggled }
    }

    func toggleGroupExpanded(id: UUID) {
        var updated = layerStack
        guard updated.toggleGroupExpanded(id: id) else { return }
        applyLayerStack(updated, debounceSave: false)
    }

    @discardableResult
    func renameLayer(id: UUID, to name: String) -> Bool {
        var updated = layerStack
        guard updated.rename(id: id, to: name) else { return false }
        applyLayerStack(updated, debounceSave: false)
        return true
    }

    func replaceLayerStack(_ stack: MasterLayerStack) {
        var normalized = stack
        normalized.ensureABLayerExists()
        // Layers already out of the tree stay remembered, in their slots, unless the new stack
        // brings its own.
        normalized.adoptRememberedLayers(from: layerStack)
        let decks = layerDecks
        syncDecks(in: &normalized, with: decks)
        applyLayerStack(normalized, decks: decks, debounceSave: false)
    }

    private func activeABDeckNumbers(for stack: MasterLayerStack) -> Set<Int> {
        guard stack.isABMixerEnabled else { return [] }
        var abDecks = Set<Int>()
        if let a = deckA { abDecks.insert(a) }
        if let b = deckB { abDecks.insert(b) }
        return abDecks
    }

    /// Mirrors open decks and the A/B assignment into `stack`, keeping layers of decks that have
    /// not reopened yet while the initial deck restore runs.
    @discardableResult
    private func syncDecks(in stack: inout MasterLayerStack, with decks: [Int: PlayerViewModel]) -> Bool {
        let ordered = deckCreationOrder.filter { decks[$0] != nil }
        let openDecks = ordered.count == decks.count ? ordered : decks.keys.sorted()
        return stack.syncDecks(
            openDecks: openDecks,
            abDecks: activeABDeckNumbers(for: stack),
            keepUnopenedDecks: isAwaitingInitialDeckRestore
        )
    }

    /// A deck opened or closed, or A/B changed: the layer list, the A/B players and the layer
    /// players reach the renderer together, so no frame sees a deck in both or in neither.
    private func applyDeckChange(_ decks: [Int: PlayerViewModel]) {
        var updated = layerStack
        let changed = syncDecks(in: &updated, with: decks)
        if changed {
            layerStack = updated
        }
        publishDeckRenderState(stack: updated, decks: decks)
        if isAwaitingInitialDeckRestore {
            if changed { layerStackChangedDuringInitialDeckRestore = true }
        } else if changed || layerStackChangedDuringInitialDeckRestore {
            saveLayerStackNow()
        }
    }

    private func updateLayer(id: UUID, debounceSave: Bool, _ mutate: (inout MasterLayerNode) -> Void) {
        var updated = layerStack
        guard updated.update(id: id, mutate) else { return }
        if updated.isABMixerEnabled != layerStack.isABMixerEnabled {
            syncDecks(in: &updated, with: layerDecks)
        }
        applyLayerStack(updated, debounceSave: debounceSave)
    }

    private func applyLayerStack(
        _ updated: MasterLayerStack,
        decks: [Int: PlayerViewModel]? = nil,
        debounceSave: Bool
    ) {
        layerStack = updated
        let d = decks ?? layerDecks
        let players = Self.resolvedLayerPlayers(for: updated, from: d)
        nextLayers = layersAfterWait(from: updated, decks: d)
        updateRenderState { state in
            state.layerStack = updated
            state.layerPlayers = players
            state.next?.layers = nextLayers
        }
        if debounceSave {
            debounceLayerStackSave()
        } else {
            saveLayerStackNow()
        }
    }

    private static func resolvedLayerPlayers(
        for stack: MasterLayerStack,
        from decks: [Int: PlayerViewModel]
    ) -> [Int: PlayerViewModel] {
        guard stack.isEnabled else { return [:] }
        var result: [Int: PlayerViewModel] = [:]
        for number in stack.activeRegularDeckNumbers() {
            if let player = decks[number] {
                result[number] = player
            }
        }
        return result
    }

    // MARK: - Presses that Quantize holds back, and fades (#243)

    /// Master's On/Off button, here or mapped. Pressed again while it waits, it no longer does.
    func pressMasterToggle() {
        quantizer.settle()
        let target: Float = masterOpacity > 0 ? 0 : 1
        guard quantizer.isOn else {
            masterOpacity = target
            return
        }
        if waitingMasterOpacity != nil {
            waitingMasterOpacity = nil
            quantizer.cancel(.master)
            updateRenderState { $0.next?.masterOpacity = nil }
        } else {
            waitingMasterOpacity = target
            let moment = quantizer.wait(for: .master) { [weak self] in self?.masterOpacity = target }
            updateNext(at: moment) { $0.masterOpacity = target }
        }
        refreshLook()
    }

    /// Where a mappable fader stands, 0–1, or whether something is on, 1 or 0: now, or once a press
    /// that waits has come. → A and → B are on while the fader goes there.
    func value(of action: MIDIAction, afterWait: Bool = false) -> Float? {
        switch action {
        // Moves with every frame of a fade.
        case .masterCrossfade: return afterWait ? waitingFade?.target ?? fader.value : fader.value
        case .masterCrossfadeA: return pressLook.crossfadeTarget == 0 ? 1 : 0
        case .masterCrossfadeB: return pressLook.crossfadeTarget == 1 ? 1 : 0
        case .masterOpacity: return afterWait ? waitingMasterOpacity ?? masterOpacity : masterOpacity
        case .masterToggle:
            let isOn = afterWait ? waitingMasterOpacity.map { $0 > 0 } : pressLook.masterIsOn
            return isOn ?? (masterOpacity > 0) ? 1 : 0
        default: return nil
        }
    }

    /// Sent when one of those may be different, just before it is.
    var valueChanges: AnyPublisher<Void, Never> {
        Publishers.Merge3(fader.$value.map { _ in () }, $masterOpacity.map { _ in () }, $pressLook.map { _ in () })
            .eraseToAnyPublisher()
    }

    /// → A (0) or → B (1), here or mapped: the fader goes there over `fadeBeats`, from the next
    /// beat or bar while Quantize is on. Pressed again while it waits, it no longer does.
    func pressCrossfade(to target: Float) {
        quantizer.settle()
        if let waiting = waitingFade {
            waitingFade = nil
            quantizer.cancel(.crossfader)
            updateRenderState { $0.next?.fade = nil }
            refreshLook()
            if waiting.target == target { return }
        }
        // There, or on its way there.
        guard (fade?.target ?? crossfade) != target else { return }
        let next = MasterFade(to: target, length: .beats(Double(fadeBeats)), clock: quantizer.clock)
        guard quantizer.isOn else { return begin(next, at: CACurrentMediaTime()) }
        waitingFade = next
        let moment = quantizer.wait(for: .crossfader) { [weak self] in
            guard let self, let next = self.waitingFade else { return }
            self.waitingFade = nil
            self.begin(next, at: self.quantizer.moment?.due ?? CACurrentMediaTime())
        }
        updateNext(at: moment) { $0.fade = next }
        refreshLook()
    }

    private func begin(_ next: MasterFade, at time: CFTimeInterval) {
        guard !next.length.isInstant else {
            crossfade = next.target
            return
        }
        next.begin(from: fade?.value(at: time) ?? crossfade, at: time)
        fade = next
        let from = next.from
        updateRenderState { state in
            state.fade = next
            state.next?.fade = nil
            state.transitionOrigin = from
            state.transitionDirection = next.target > from ? 1 : -1
        }
        if fadeTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: 1.0 / 60, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.followFade() } }
            timer.resume()
            fadeTimer = timer
        }
        refreshLook()
    }

    /// How often `crossfade` follows a fade, for what depends on it (the BPM Clock's source).
    private static let fadeFollowInterval: CFTimeInterval = 0.1

    /// Brings the main thread's side of a fade up to `now`, and ends it once every frame still to
    /// come shows its end.
    func followFade(at now: CFTimeInterval = BeatQuantizer.shownNow()) {
        guard let fade else { return }
        let value = fade.value(at: now)
        fader.show(value)
        let ended = fade.hasEnded(at: now)
        guard ended || now - lastFadeFollow >= Self.fadeFollowInterval else { return }
        lastFadeFollow = now
        isFollowingFade = true
        crossfade = value
        isFollowingFade = false
        if ended { endFade() }
        updateRenderState { state in
            state.crossfade = value
            if ended { state.fade = nil }
        }
        if ended {
            lastCrossfadeChangeTime = Date().timeIntervalSinceReferenceDate
            refreshLook()
            debounceCrossfadeSave()
        }
    }

    private func endFade() {
        fade = nil
        fadeTimer?.cancel()
        fadeTimer = nil
    }

    private func refreshLook() {
        var look = PressLook()
        if let waitingFade, quantizer.showsNext(.crossfader) == true {
            look.crossfadeTarget = waitingFade.target
        } else {
            look.crossfadeTarget = fade?.target
        }
        if let waitingMasterOpacity, quantizer.showsNext(.master) == true { look.masterIsOn = waitingMasterOpacity > 0 }
        if look != pressLook { pressLook = look }
    }

    // MARK: - Cues

    /// What cues that run together change here: how it is after them, not presses.
    struct CueChange {
        struct Layer {
            /// Nil: the A/B layer.
            let deck: Int?
            var enabled: Bool?
            var opacity: Float?
        }
        var opacity: Float?
        var fade: (target: Float, length: MasterFade.Length)?
        var layers: [Layer] = []
    }

    /// The cues' change that the renderer has already, and turns to at its moment.
    private struct ArmedCues {
        let moment: BeatMoment
        let fade: MasterFade?
    }
    private var armedCues: ArmedCues?

    /// Gives the renderer what `runCues` will change at `time`, so it changes in the frame that
    /// shows then however late the main thread is. Not while something waits for Quantize, which
    /// has the renderer's one moment; a press that starts to wait takes it back.
    func armCues(_ change: CueChange, at time: CFTimeInterval) {
        disarmCues()
        guard quantizer.moment == nil else { return }
        let moment = BeatMoment(clock: quantizer.clock, period: 1)
        moment.come(at: time)
        let fade = cueFade(for: change)
        let layers = change.layers.isEmpty ? nil : layersAfterCues(change.layers)
        armedCues = ArmedCues(moment: moment, fade: fade)
        updateNext(at: moment) { next in
            next.masterOpacity = change.opacity
            next.fade = fade
            next.layers = layers
        }
    }

    /// The armed cues will not run, or not then.
    func disarmCues() {
        guard let armed = armedCues else { return }
        armedCues = nil
        updateRenderState { if $0.next?.moment === armed.moment { $0.next = nil } }
    }

    /// Makes the change as of `time`. It takes the place of a press on the same control that waits.
    func runCues(_ change: CueChange, at time: CFTimeInterval) {
        quantizer.settle()
        // All in one frame also when it was not armed.
        if armedCues == nil { armCues(change, at: time) }
        // None was armed with the fader there already: it may have moved since.
        let fade = armedCues?.fade ?? cueFade(for: change)
        if let opacity = change.opacity { masterOpacity = opacity }
        if change.fade != nil, waitingFade != nil {
            waitingFade = nil
            quantizer.cancel(.crossfader)
            updateRenderState { if $0.next?.moment !== armedCues?.moment { $0.next?.fade = nil } }
            refreshLook()
        }
        if let fade { begin(fade, at: time) }
        if !change.layers.isEmpty {
            let stack = layersAfterCues(change.layers).stack
            for layer in change.layers {
                guard let id = layerID(layer.deck, in: stack), layer.enabled != nil,
                      waitingLayers.removeValue(forKey: id) != nil else { continue }
                quantizer.cancel(.layer(id))
            }
            applyLayerStack(stack, debounceSave: false)
        }
        disarmCues()
    }

    /// Nil when the fader is there already.
    private func cueFade(for change: CueChange) -> MasterFade? {
        guard let (target, length) = change.fade, fade != nil || crossfade != target else { return nil }
        return MasterFade(to: target, length: length, clock: quantizer.clock)
    }

    /// Where the fader is going, in the order it gets there: a fade on its way, and one that waits.
    var fadeTargets: [Float] { [fade?.target, waitingFade?.target].compactMap { $0 } }

    /// The layers as cues will have them.
    func layerStack(after changes: [CueChange.Layer]) -> MasterLayerStack { layersAfterCues(changes).stack }

    private func layersAfterCues(_ changes: [CueChange.Layer]) -> NextLayers {
        let decks = layerDecks
        var stack = layerStack
        func apply(_ change: CueChange.Layer) {
            guard let id = layerID(change.deck, in: stack) else { return }
            _ = stack.update(id: id) { layer in
                if let enabled = change.enabled { layer.enabled = enabled }
                if let opacity = change.opacity { layer.opacity = opacity }
            }
        }
        // The A/B layer first: hidden, it gives its decks layers of their own.
        changes.filter { $0.deck == nil }.forEach(apply)
        if stack.isABMixerEnabled != layerStack.isABMixerEnabled { syncDecks(in: &stack, with: decks) }
        changes.filter { $0.deck != nil }.forEach(apply)
        return NextLayers(stack: stack, players: Self.resolvedLayerPlayers(for: stack, from: decks))
    }

    private func layerID(_ deck: Int?, in stack: MasterLayerStack) -> UUID? {
        guard let deck else { return stack.abLayer?.id }
        return stack.regularLayer(forDeck: deck)?.id
    }

    private func updateNext(at moment: BeatMoment, _ change: (inout RenderState.Next) -> Void) {
        updateRenderState { state in
            var next = state.next.flatMap { $0.moment === moment ? $0 : nil } ?? RenderState.Next(moment: moment)
            change(&next)
            state.next = next
        }
    }

    @Published var availableScreens: [NSScreen] = NSScreen.screens
    @Published var fullscreenDisplayID: CGDirectDisplayID? = nil

    var isFullscreen: Bool { fullscreenDisplayID != nil }

    func refreshScreens() {
        availableScreens = NSScreen.screens
    }

    func activate() {
        isActive = true
        publishDeckRenderState(stack: layerStack, decks: layerDecks)
    }

    func deactivate() {
        isActive = false
        updateRenderState { state in
            state.playerA = nil
            state.playerB = nil
            state.layerPlayers = [:]
            state.next?.layers = nil
        }
    }

    func savePersistentState() {
        crossfadeSaveWork?.cancel()
        crossfadeSaveWork = nil
        layerStackSaveWork?.cancel()
        layerStackSaveWork = nil
        // A deck still waiting to register (saved choice or the default 1/2 on a first launch)
        // stays the choice; only an explicit None (`setDeckA/B(nil)` clears pending) saves 0.
        UserDefaults.standard.set(deckA ?? pendingDeckA ?? 0, forKey: Self.deckAKey)
        UserDefaults.standard.set(deckB ?? pendingDeckB ?? 0, forKey: Self.deckBKey)
        UserDefaults.standard.set(fade?.target ?? crossfade, forKey: Self.crossfadeKey)
        UserDefaults.standard.set(blendMode.rawValue, forKey: Self.blendModeKey)
        saveLayerStackNow()
    }

    // MARK: - Private

    #if VJDECK_TESTING
    /// Sees every render-state write, so tests can check no frame reads a half-applied change.
    nonisolated(unsafe) var renderStateWriteObserver: ((RenderSnapshot) -> Void)?
    #endif

    nonisolated private func updateRenderState(_ update: (inout RenderState) -> Void) {
        renderStateLock.lock()
        update(&renderState)
        renderStateLock.unlock()
        #if VJDECK_TESTING
        if let observer = renderStateWriteObserver { observer(renderSnapshot()) }
        #endif
    }

    /// What a frame that shows at `time` draws: with presses that waited for a beat by then, and
    /// a fade where it is then.
    nonisolated func renderSnapshot(at time: CFTimeInterval = CACurrentMediaTime()) -> RenderSnapshot {
        renderStateLock.lock()
        var state = renderState
        renderStateLock.unlock()
        // Without the lock: the beat of a followed deck takes locks of its own.
        let waiting = state.fx.next
        let fxChain = state.fx.chain(at: time)
        if let waiting, state.fx.next == nil {
            // The next chain took over for good (`FXChainTurn.chain(at:)`).
            renderStateLock.lock()
            if renderState.fx.next?.chain.version == waiting.chain.version { renderState.fx = state.fx }
            renderStateLock.unlock()
        }
        if let next = state.next, next.moment.hasCome(at: time) { state.takeNext() }
        if let fade = state.fade {
            let from = fade.from
            state.crossfade = fade.value(at: time)
            state.transitionOrigin = from
            state.transitionDirection = fade.target > from ? 1 : -1
        }
        return RenderSnapshot(
            crossfade: state.crossfade,
            transitionDirection: state.transitionDirection,
            transitionOrigin: state.transitionOrigin,
            blendMode: state.blendMode,
            masterOpacity: state.masterOpacity,
            fxChain: fxChain,
            nextFXChain: state.fx.next?.chain,
            playerA: state.playerA,
            playerB: state.playerB,
            layerStack: state.layerStack,
            layerPlayers: state.layerPlayers
        )
    }

    /// Writes the layer list with the A/B and layer players resolved from `decks` in one step.
    /// Pass the $activeDecks sink's decks there (willSet timing).
    private func publishDeckRenderState(stack: MasterLayerStack, decks: [Int: PlayerViewModel]) {
        let layerPlayers = Self.resolvedLayerPlayers(for: stack, from: decks)
        let playerA = deckA.flatMap { decks[$0] }
        let playerB = deckB.flatMap { decks[$0] }
        nextLayers = layersAfterWait(from: stack, decks: decks)
        updateRenderState { state in
            state.layerStack = stack
            state.layerPlayers = layerPlayers
            state.next?.layers = nextLayers
            state.playerA = playerA
            state.playerB = playerB
        }
    }

    private func debounceCrossfadeSave() {
        crossfadeSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(self.crossfade, forKey: Self.crossfadeKey)
        }
        crossfadeSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func debounceLayerStackSave() {
        layerStackSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveLayerStackNow()
        }
        layerStackSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func saveLayerStackNow() {
        layerStackSaveWork?.cancel()
        layerStackSaveWork = nil
        layerStackChangedDuringInitialDeckRestore = false
        if let data = try? JSONEncoder().encode(layerStack) {
            UserDefaults.standard.set(data, forKey: Self.layerStackKey)
        }
    }
}
