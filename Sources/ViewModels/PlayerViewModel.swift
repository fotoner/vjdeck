import Foundation
import Combine
import CoreAudio
import CoreMedia
import CoreVideo
import QuartzCore

enum AudioProcessingState {
    case idle, processing, ready
}

@MainActor
final class PlayerViewModel: ObservableObject {
    @Published var playbackState: PlaybackState = .idle
    /// The beat grid the deck shows: the routed tab's while one plays here, else the file's.
    /// The deck controller keeps it; the BPM Clock follows it.
    @Published var shownBeatGrid: BeatGrid?
    /// What effects that react to the deck's sound (#131) hear of what it plays: the routed
    /// tab's while one plays here, else the file's. The deck's or mini deck's controller keeps it.
    @Published var shownSound = DeckSound.none
    /// Something reacts to a sound that is still `unread`: the mini deck's controller reads it then.
    @Published var needsSound = false
    /// Observed only by the views that move with playback time.
    let playbackClock = PlaybackClock()
    var currentTimeSeconds: Double { playbackClock.seconds }
    @Published var durationSeconds: Double = 0
    @Published var videoTitle: String = "No media loaded"
    @Published var isVideoLoaded: Bool = false
    /// A file is on its way here, and may leave the picture of the one before until it is there.
    @Published private(set) var isOpeningFile = false
    @Published private(set) var isMediaLoadLocked = false
    /// Play on Load: a video opened here plays as soon as it can. Kept for the deck's number.
    @Published private(set) var playsOnLoad = false
    @Published private(set) var isMediaChangeBlockedNoticeVisible = false
    @Published private(set) var isStillImage: Bool = false
    @Published private(set) var isPDF: Bool = false
    @Published private(set) var pdfPageIndex: Int = 0
    @Published private(set) var pdfPageCount: Int = 0
    @Published private(set) var isPDFPageLoading: Bool = false
    @Published private(set) var stillImageRotationPeriod: Double = 5
    @Published private(set) var stillImageZoomPercent: Double = 100
    @Published private(set) var stillImageIsMirrored = false
    @Published var isLooping: Bool = true {
        didSet {
            playerService.isLooping = isLooping
            if let tab = linkedBrowserTab, !isApplyingBrowserState, tab.isLooping != isLooping {
                tab.setLoop(isLooping)
            }
        }
    }
    @Published var audioProcessing: AudioProcessingState = .idle
    @Published var loadedVideoURL: URL?
    /// Original web URL for the loaded cached media, used by playlist history.
    @Published private(set) var loadedWebSourceURL: URL?
    /// Original media URL used only when FFmpeg audio extraction failed to produce
    /// a synthetic in-memory PCM handle for waveform/sync preparation.
    @Published var fallbackAudioSourceURL: URL?
    /// The loaded video's extracted sound, for the waveform and Auto Sync. Nil until it is there.
    @Published var earlyAudioURL: URL?
    /// The loaded file has a sound to play: more than an empty audio track. Until its sound is
    /// extracted, whether it has an audio track.
    private(set) var mediaHasSound = false
    @Published private(set) var webVideoDownloadState: WebVideoDownloadState = .idle
    /// The last web video asked for, which `webVideoDownloadState` is about.
    private(set) var webVideoRequest: WebVideoRequest?
    #if DEBUG
    @Published var debugFrameSourceText: String = ""
    #endif

    let renderer: MetalRenderer?
    let playerService = VideoPlayerService()
    let syphonService: SyphonOutputService?
    /// The deck's picture and what draws it, for the display links: they use it without this model.
    /// What changes here that a frame shows is passed on to it.
    nonisolated let frameOutput: DeckFrameOutput
    @Published var syphonInstanceNumber: Int = 1
    private var syphonNameObserver: AnyCancellable?
    private var frameCacheObserver: AnyCancellable?
    private var masterResolutionObserver: AnyCancellable?
    private var outputBackgroundObserver: AnyCancellable?
    private var playbackRateRangeObserver: AnyCancellable?
    /// A mini deck's player: see `init(webVideoDownloadService:miniDeckNumber:)`.
    let isMiniDeck: Bool
    /// The rate fader's range from Settings: the Deck's, or the mini decks' own.
    var rateRange: DeckPlaybackRate.Range {
        isMiniDeck ? AppSettings.shared.miniDeckPlaybackRateRange : AppSettings.shared.playbackRateRange
    }
    private var timelinePreviewCacheObserver: AnyCancellable?
    private var hotCueCacheObserver: AnyCancellable?
    private var hotCueSourceIdentifier: String?
    private var syphonRestartWork: DispatchWorkItem?
    private var loadTask: Task<Void, Never>?
    #if VJDECK_TESTING
    final class LoadCompletionForTesting: @unchecked Sendable {
        private let lock = NSLock()
        private var complete = false

        var isComplete: Bool { lock.withLock { complete } }
        func markComplete() { lock.withLock { complete = true } }
    }

    private var loadCompletionForTesting: LoadCompletionForTesting?
    var expectedLoadIDForTesting: Int? { currentLoadID() }
    var currentLoadCompletionForTesting: LoadCompletionForTesting? { loadCompletionForTesting }
    #endif
    let mediaLoadPreflight = MediaLoadPreflight()
    private var mediaLoadPreflightObserver: AnyCancellable?
    private var mediaChangeBlockedNoticeTask: Task<Void, Never>?
    private var mediaCacheLeases: [UUID: WebVideoCacheLease] = [:]
    private var webVideoDownloadTask: Task<Void, Never>?
    private var webVideoRequestID: UUID?
    private var pdfPageTask: Task<Void, Never>?
    private var pendingLoadRequestID: UUID?
    private var webSourceURLsByLoadID: [Int: URL] = [:]
    private struct PlaylistLoadContext {
        let itemID: UUID
        var displayTitle: String
    }
    private var pendingPlaylistLoad: PlaylistLoadContext?
    private var preflightPlaylistLoad: PlaylistLoadContext?
    private var loadedPlaylistItemID: UUID?
    private var nextLoadID: Int = 0
    /// The load Play on Load may start, which no cue's is.
    private var loadIDToPlay: Int?
    private let defaults: UserDefaults
    /// Video-only clock: the newest time from the display link, and whether a
    /// main-actor update is already queued to apply it.
    nonisolated(unsafe) private var latestVideoClockTime: Double = 0
    nonisolated(unsafe) private var latestVideoClockLoadID = 0
    nonisolated(unsafe) private var videoClockUpdateQueued = false
    private let videoClockLock = NSLock()
    private let webVideoDownloadService: WebVideoDownloadService

    // Syphon input
    @Published var syphonInputActive = false
    @Published var syphonInputServerName: String?
    var syphonInputServerUUID: String?
    private(set) var fxChain = FXChain()
    /// What the renderer has: the chain that runs and the one that waits for a beat, none with FX disabled.
    private(set) var drawnFX = FXChainTurn()
    /// The sound its effects react to (#131), set by `FXAudioModel`.
    nonisolated let fxAudio = FXAudioListener()
    @Published private(set) var hasActiveFX = false
    /// Settings' Disable FX: the chain is kept and draws nothing, and the deck has no FX button.
    @Published private(set) var isFXDisabled = false
    private var syphonRetireObserver: Any?

    // Web Browser live input (pinned to a specific tab ID)
    @Published var browserInputActive = false
    @Published private(set) var browserInputTabID: UUID?
    @Published var browserInputTitle: String = "Web Browser"
    private var browserAvailabilityObserver: AnyCancellable?
    private var browserActiveTabsObserver: AnyCancellable?
    private var browserTabTitlesObserver: AnyCancellable?
    /// While a tab is routed here, the Deck's transport controls its video (see WebBrowserDeckLink).
    private var browserLink: WebBrowserDeckLink?
    /// The Deck's own loop, rate, volume and mute, which mirror the tab while linked.
    private var deckSettingsBeforeBrowserLink: (isLooping: Bool, baseRate: Float, volume: Float, isMuted: Bool)?
    /// Set while copying the tab's state in, so it is not sent back to the tab.
    private var isApplyingBrowserState = false
    /// The routed tab has a video the Deck controls.
    @Published private(set) var browserVideoLinked = false
    /// The routed tab's waveform, beat grid and reference audio.
    let webSound = DeckWebSound()
    /// Published so views showing the timeline's edit controls follow it.
    @Published private(set) var browserVideoSeekable = false

    /// The Web Browser tab whose video the Deck's transport controls.
    var linkedBrowserTab: WebBrowserTab? { browserLink?.tab }

    /// Media the transport, timeline and rate controls act on: a loaded file or a routed tab's video.
    var hasPlayableTimeline: Bool {
        (isVideoLoaded && !isStillImage) || browserVideoLinked
    }

    /// Nothing is loaded, routed or on its way to the deck.
    var isEmpty: Bool {
        !isVideoLoaded && !isLiveExternalInputActive && !isOpeningFile && !mediaLoadPreflight.isActive
            && pendingLoadRequestID == nil
    }

    private var isLiveExternalInputActive: Bool {
        syphonInputActive || browserInputActive
    }

    var syphonFullName: String {
        SyphonOutputService.serverName(baseName: AppSettings.shared.syphonBaseName, number: syphonInstanceNumber)
    }

    // Independent waveform position timer — decoupled from video display link
    private var waveformTimer: Timer?
    private var previewSeekStartPosition: Double?

    #if DEBUG
    nonisolated(unsafe) private var latestDebugFrameSourceText = ""
    private let debugFrameSourceLock = NSLock()
    #endif

    /// Markers as normalized positions (0–1)
    @Published var markers: [Double] = []

    @Published private(set) var hotCues: [Double?] = HotCueSlots.empty

    /// Normalized section that playback starts, ends, and loops within; nil plays the whole file.
    @Published private(set) var playbackRange: PlaybackRange?

    private func restartSyphon() {
        guard let service = syphonService else { return }
        let name = service.restart(baseName: AppSettings.shared.syphonBaseName)
        syphonInstanceNumber = service.instanceNumber
        print("[Syphon] Restarted as: \(name)")
    }

    /// `miniDeckNumber` makes a mini deck's player: it takes that number and publishes its Syphon
    /// server as "<base> M1"…, outside the decks' numbers 1–4. A deck's player takes `deckNumber`
    /// when it is free, else the lowest free deck number.
    init(webVideoDownloadService: WebVideoDownloadService = WebVideoDownloadService(), miniDeckNumber: Int? = nil,
         deckNumber: Int? = nil, defaults: UserDefaults = .standard) {
        self.webVideoDownloadService = webVideoDownloadService
        self.defaults = defaults
        let renderer = MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue)
        self.renderer = renderer
        let service = renderer.map { SyphonOutputService(device: $0.device) }
        self.syphonService = service
        let frameOutput = DeckFrameOutput(playerService: playerService, renderer: renderer,
                                          syphonService: service, fxAudio: fxAudio)
        self.frameOutput = frameOutput
        isMiniDeck = miniDeckNumber != nil
        if let service {
            if let miniDeckNumber {
                _ = service.start(miniDeckNumber: miniDeckNumber, baseName: AppSettings.shared.syphonBaseName)
            } else {
                _ = service.startWithAutoName(baseName: AppSettings.shared.syphonBaseName, preferredNumber: deckNumber)
            }
            self.syphonInstanceNumber = service.instanceNumber
        } else if let miniDeckNumber {
            self.syphonInstanceNumber = miniDeckNumber
        }
        playsOnLoad = Self.numbersPlayingOnLoad(in: defaults).contains(syphonInstanceNumber)
        playerService.delegate = self
        mediaLoadPreflightObserver = mediaLoadPreflight.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }

        hotCueCacheObserver = NotificationCenter.default.publisher(for: WaveformCache.hotCuesDidChange)
            .sink { [weak self] notification in
                guard let identifier = notification.object as? String else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.reloadHotCuesFromCache(matching: identifier)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.reloadHotCuesFromCache(matching: identifier)
                    }
                }
            }

        // Starts following the device list and the output chosen in
        // Settings: a missing device falls back to the system default and a
        // reconnected one comes back.
        _ = outputController
        // A narrower fader range pulls a rate that is now out of reach back to its end.
        // `@Published` delivers before `AppSettings` stores the value, so pass the new range on.
        let rangeSetting = isMiniDeck ? AppSettings.shared.$miniDeckPlaybackRateRangePercent
            : AppSettings.shared.$playbackRateRangePercent
        playbackRateRangeObserver = rangeSetting
            .dropFirst()
            .sink { [weak self] percent in
                guard let self else { return }
                let range = DeckPlaybackRate.Range(percent: percent)
                if let state = self.browserLink?.state {
                    // A linked tab keeps its own rate; the fader only shows it within the new range.
                    self.applyLinkedBrowserState(state, rateRange: range)
                    return
                }
                let base = self.basePlaybackRate
                if DeckPlaybackRate.clamped(base, in: range) != base {
                    self.setBasePlaybackRate(base, in: range)
                }
            }
        // Effects need no more of a picture than Master shows. `@Published`
        // delivers before `AppSettings` stores the value, so pass the new one on.
        masterResolutionObserver = AppSettings.shared.$masterResolution
            .sink { [weak frameOutput] height in
                frameOutput?.setCoverSize(width: height * 16 / 9, height: height)
            }
        outputBackgroundObserver = AppSettings.shared.$outputBackground
            .sink { [weak frameOutput] in frameOutput?.setBackground($0) }
        frameCacheObserver = AppSettings.shared.$frameCacheMB
            .dropFirst()
            .sink { [weak self] budgetMB in
                guard let self, self.isVideoLoaded else { return }
                self.playerService.setFrameCacheBudget(budgetMB)
            }
        timelinePreviewCacheObserver = AppSettings.shared.$timelinePreviewCacheMB
            .dropFirst()
            .sink { [weak self] budgetMB in
                guard let self, self.isVideoLoaded else { return }
                self.playerService.setTimelinePreviewCacheBudget(budgetMB)
            }

        // Independent timer for UI time display (decoupled from video display link)
        // Added to .common mode so it fires during mouse drag (fader/scratch tracking)
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let t = self.playerService.audioCurrentTime {
                MainActor.assumeIsolated {
                    self.playbackClock.advance(to: t)
                }
            } else {
                MainActor.assumeIsolated {
                    self.advanceBrowserClock()
                }
            }
        }
        RunLoop.current.add(timer, forMode: .common)
        waveformTimer = timer

        // React to shared Syphon name changes (debounced, only on actual change)
        syphonNameObserver = AppSettings.shared.$syphonBaseName
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.syphonRestartWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.restartSyphon()
                }
                self?.syphonRestartWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }

        // Auto-disconnect Syphon input when the connected server retires
        syphonRetireObserver = NotificationCenter.default.addObserver(
            forName: .SyphonServerRetire,
            object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self = self,
                      let userInfo = notification.userInfo as? [String: Any],
                      let uuid = userInfo[SyphonServerDescriptionUUIDKey] as? String,
                      uuid == self.syphonInputServerUUID else { return }
                self.disconnectSyphonInput()
            }
        }

        // Auto-disconnect Web Browser input if the browser window or bound tab closes
        browserAvailabilityObserver = WebBrowserCaptureService.shared.$isAvailable
            .dropFirst()
            .sink { [weak self] available in
                guard let self, !available, self.browserInputActive else { return }
                self.disconnectBrowserInput()
            }
        browserActiveTabsObserver = WebBrowserCaptureService.shared.$activeTabIDs
            .dropFirst()
            .sink { [weak self] activeIDs in
                guard let self,
                      self.browserInputActive,
                      let boundTabID = self.browserInputTabID,
                      !activeIDs.contains(boundTabID) else { return }
                self.disconnectBrowserInput()
            }
        browserTabTitlesObserver = WebBrowserCaptureService.shared.$tabTitles
            .sink { [weak self] titles in
                guard let self,
                      let boundTabID = self.browserInputTabID,
                      let title = titles[boundTabID] else { return }
                self.browserInputTitle = title
            }
    }

    // MARK: - Public API

    private func beginExpectedLoad() -> Int {
        nextLoadID += 1
        let loadID = nextLoadID
        frameOutput.setExpectedCallbackLoadID(loadID)
        return loadID
    }

    private func clearExpectedLoad() {
        frameOutput.setExpectedCallbackLoadID(nil)
    }

    nonisolated private func acceptsCallback(loadID: Int) -> Bool {
        frameOutput.acceptsCallback(loadID: loadID)
    }

    /// The file load the deck plays or is loading, from any thread; nil without one.
    nonisolated func currentLoadID() -> Int? {
        frameOutput.expectedLoadID()
    }

    #if DEBUG
    nonisolated private func updateDebugFrameSource(_ source: VideoFrameSource, loadID: Int) {
        guard XcodeDebugMode.isEnabled else { return }

        let text = source.debugLabel
        debugFrameSourceLock.lock()
        let shouldUpdate = latestDebugFrameSourceText != text
        if shouldUpdate {
            latestDebugFrameSourceText = text
        }
        debugFrameSourceLock.unlock()

        guard shouldUpdate else { return }
        Task { @MainActor [weak self] in
            guard let self, self.acceptsCallback(loadID: loadID), XcodeDebugMode.isEnabled else { return }
            self.debugFrameSourceText = text
        }
    }
    #endif

    func toggleMediaLoadLock() {
        isMediaLoadLocked.toggle()
        if !isMediaLoadLocked {
            dismissMediaChangeBlockedNotice()
        }
    }

    private static let playsOnLoadKey = "decksPlayingOnLoad"

    /// The numbers of the decks and mini decks with Play on Load on.
    private static func numbersPlayingOnLoad(in defaults: UserDefaults) -> Set<Int> {
        Set(defaults.array(forKey: playsOnLoadKey) as? [Int] ?? [])
    }

    /// Changes what the next video does, or the one being opened; one already here goes on as it is.
    func togglePlaysOnLoad() {
        playsOnLoad.toggle()
        var numbers = Self.numbersPlayingOnLoad(in: defaults)
        if playsOnLoad { numbers.insert(syphonInstanceNumber) } else { numbers.remove(syphonInstanceNumber) }
        defaults.set(numbers.sorted(), forKey: Self.playsOnLoadKey)
    }

    /// The numbers with Play on Load on, for a layout. Set before its decks open: each reads its own.
    static var savedNumbersPlayingOnLoad: [Int] {
        get { numbersPlayingOnLoad(in: .standard).sorted() }
        set { UserDefaults.standard.set(newValue, forKey: playsOnLoadKey) }
    }

    /// What is set on the deck, for a layout. While a tab is routed here, the deck's own.
    var layoutState: LayoutState.Deck {
        let own = deckSettingsBeforeBrowserLink ?? (isLooping, basePlaybackRate, volume, isMuted)
        return .init(volume: own.volume, isMuted: own.isMuted, isLooping: own.isLooping, rate: own.baseRate,
                     isMediaLoadLocked: isMediaLoadLocked, audioOutput: deckAudioOutput.selection)
    }

    /// Sets a deck that a layout just opened.
    func restore(_ saved: LayoutState.Deck) {
        volume = min(max(saved.volume, 0), 1)
        isMuted = saved.isMuted
        isLooping = saved.isLooping
        setBasePlaybackRate(saved.rate)
        if isMediaLoadLocked != saved.isMediaLoadLocked { toggleMediaLoadLock() }
        let output = saved.audioOutput.map(DeckAudioOutput.init) ?? .appDefault
        if deckAudioOutput != output { deckAudioOutput = output }
    }

    var isMediaChangeBlocked: Bool {
        isMediaLoadLocked && playbackState == .playing
    }

    private func permitMediaChangeOrPresentNotice() -> Bool {
        guard isMediaChangeBlocked else {
            dismissMediaChangeBlockedNotice()
            return true
        }

        isMediaChangeBlockedNoticeVisible = true
        mediaChangeBlockedNoticeTask?.cancel()
        mediaChangeBlockedNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.isMediaChangeBlockedNoticeVisible = false
            self?.mediaChangeBlockedNoticeTask = nil
        }
        return false
    }

    private func dismissMediaChangeBlockedNotice() {
        mediaChangeBlockedNoticeTask?.cancel()
        mediaChangeBlockedNoticeTask = nil
        isMediaChangeBlockedNoticeVisible = false
    }

    /// Asks for the file to open; tests answer it themselves. Runs until the panel closes.
    var chooseMediaFile: (_ videoOnly: Bool) -> URL? = { FilePanels.chooseMediaFile(videoOnly: $0) }

    /// `videoOnly` is a mini deck's: no images or PDFs.
    func openFile(videoOnly: Bool = false) {
        guard permitMediaChangeOrPresentNotice(), let url = chooseMediaFile(videoOnly) else { return }
        loadVideo(url: url)
    }

    /// Reserves the next media load before an asynchronous source, such as an
    /// item provider, has resolved its URL. Any direct load or newer reservation
    /// supersedes this request.
    func beginPendingLoad() -> UUID? {
        guard permitMediaChangeOrPresentNotice() else { return nil }
        cancelWebVideoLoad()
        pendingPlaylistLoad = nil
        let requestID = UUID()
        pendingLoadRequestID = requestID
        return requestID
    }

    @discardableResult
    func cancelPendingLoad(_ requestID: UUID) -> Bool {
        guard pendingLoadRequestID == requestID else { return false }
        pendingLoadRequestID = nil
        return true
    }

    @discardableResult
    func loadVideo(
        url: URL,
        resolving requestID: UUID,
        displayTitle: String? = nil,
        cacheLease: WebVideoCacheLease? = nil,
        webSourceURL: URL? = nil,
        playlistItemID: UUID? = nil
    ) -> Bool {
        guard pendingLoadRequestID == requestID else {
            if let cacheLease {
                WebVideoCache.shared.releaseLease(cacheLease)
            }
            return false
        }
        guard permitMediaChangeOrPresentNotice() else {
            pendingLoadRequestID = nil
            pendingPlaylistLoad = nil
            if let cacheLease {
                WebVideoCache.shared.releaseLease(cacheLease)
            }
            return false
        }
        cancelWebVideoLoad(invalidatePendingRequest: false)
        pendingLoadRequestID = nil
        prepareVideoLoad(
            url: url,
            displayTitle: displayTitle,
            preacquiredCacheLease: cacheLease,
            webSourceURL: webSourceURL,
            playlistItemID: playlistItemID
        )
        return true
    }

    /// `holdsPicture`: false for a deck nobody sees, whose old picture must not come up if it is
    /// shown before the file is there. `checksLength`: false for a file whose length is known not to
    /// need a confirmation; it opens before this returns, instead of once its length was read.
    /// `allowsPlayOnLoad`: false for a cue, which says itself whether the file plays.
    @discardableResult
    func loadVideo(
        url: URL,
        displayTitle: String? = nil,
        playlistItemID: UUID? = nil,
        holdsPicture: Bool = true,
        checksLength: Bool = true,
        allowsPlayOnLoad: Bool = true
    ) -> Bool {
        guard permitMediaChangeOrPresentNotice() else { return false }
        cancelWebVideoLoad()
        pendingLoadRequestID = nil
        prepareVideoLoad(url: url, displayTitle: displayTitle, playlistItemID: playlistItemID, holdsPicture: holdsPicture,
                         checksLength: checksLength, allowsPlayOnLoad: allowsPlayOnLoad)
        return true
    }

    /// Media is on its way in: downloading, waiting for the long-video confirmation, or loading up to
    /// its first frame.
    var isChangingMedia: Bool {
        if mediaLoadPreflight.isActive || pendingLoadRequestID != nil { return true }
        guard let load = currentLoadID() else { return false }
        return !hasFrame(ofLoad: load)
    }

    private func hasFrame(ofLoad loadID: Int) -> Bool {
        isVideoLoaded && frameOutput.hasPicture(ofLoad: loadID)
    }

    /// Loads media whose length the caller has checked, skipping the check that would ask the person
    /// at the deck. `check` runs after the last look at the disk, right before the deck gives up what it
    /// has, and stops the load by throwing. Nobody sees the deck, so it does not hold its old picture,
    /// and the media stays paused also with Play on Load. Returns the load to follow with
    /// `checkedLoadProgress(_:)`.
    func loadCheckedMedia(url: URL, displayTitle: String?, playlistItemID: UUID?, check: () throws -> Void) throws -> Int? {
        let mediaKind = MediaFileSupport.kind(for: url)
        let cacheLease = WebVideoCache.shared.acquireLease(for: url)
        do {
            try check()
        } catch {
            if let cacheLease { WebVideoCache.shared.releaseLease(cacheLease) }
            throw error
        }
        cancelWebVideoLoad()
        pendingLoadRequestID = nil
        setPendingPlaylistLoad(itemID: playlistItemID, displayTitle: displayTitle)
        performVideoLoad(url: url, displayTitle: displayTitle, mediaKind: mediaKind, preacquiredCacheLease: cacheLease,
                         holdsPicture: false, allowsPlayOnLoad: false)
        return currentLoadID()
    }

    enum CheckedLoadProgress {
        case loading
        /// The deck has this load's first frame.
        case shown
        case failed
        /// Another load or a live input took the deck.
        case replaced
    }

    func checkedLoadProgress(_ loadID: Int) -> CheckedLoadProgress {
        guard let current = currentLoadID() else { return isLiveExternalInputActive ? .replaced : .failed }
        guard current == loadID else { return .replaced }
        return hasFrame(ofLoad: loadID) ? .shown : .loading
    }

    @discardableResult
    func startWebVideoLoad(
        urlString: String,
        displayTitle: String? = nil,
        playlistItemID: UUID? = nil
    ) -> Bool {
        guard permitMediaChangeOrPresentNotice() else { return false }
        // Asked for again while it downloads: starting over would only take longer.
        if webVideoDownloadState.isActive, webVideoRequest?.urlString == urlString { return true }
        cancelWebVideoLoad()
        setPendingPlaylistLoad(itemID: playlistItemID, displayTitle: displayTitle)
        let requestID = UUID()
        webVideoRequest = WebVideoRequest(id: requestID, urlString: urlString, displayTitle: displayTitle,
                                          playlistItemID: playlistItemID)
        pendingLoadRequestID = requestID
        webVideoRequestID = requestID
        webVideoDownloadState = .validating
        let service = webVideoDownloadService

        webVideoDownloadTask = Task { [weak self] in
            do {
                let result = try await service.download(urlString: urlString) { [weak self] state in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.webVideoRequestID == requestID,
                              self.pendingLoadRequestID == requestID else { return }
                        self.webVideoDownloadState = state
                    }
                }
                do {
                    try Task.checkCancellation()
                } catch {
                    if let lease = result.cacheLease {
                        WebVideoCache.shared.releaseLease(lease)
                    }
                    throw error
                }
                guard let self,
                      self.webVideoRequestID == requestID,
                      self.pendingLoadRequestID == requestID else {
                    if let lease = result.cacheLease {
                        WebVideoCache.shared.releaseLease(lease)
                    }
                    return
                }
                self.webVideoDownloadTask = nil
                self.webVideoRequestID = nil
                self.webVideoDownloadState = .idle
                let latestDisplayTitle = self.pendingPlaylistLoad?.itemID == playlistItemID
                    ? self.pendingPlaylistLoad?.displayTitle
                    : displayTitle
                self.loadVideo(
                    url: result.localURL,
                    resolving: requestID,
                    displayTitle: latestDisplayTitle ?? result.title,
                    cacheLease: result.cacheLease,
                    webSourceURL: result.sourceURL,
                    playlistItemID: playlistItemID
                )
            } catch is CancellationError {
                guard let self, self.webVideoRequestID == requestID else { return }
                self.webVideoDownloadTask = nil
                self.webVideoRequestID = nil
                if self.pendingLoadRequestID == requestID {
                    self.pendingLoadRequestID = nil
                }
                self.pendingPlaylistLoad = nil
                self.webVideoDownloadState = .idle
            } catch {
                guard let self,
                      self.webVideoRequestID == requestID,
                      self.pendingLoadRequestID == requestID else { return }
                self.webVideoDownloadTask = nil
                self.webVideoRequestID = nil
                self.pendingLoadRequestID = nil
                self.pendingPlaylistLoad = nil
                self.webVideoDownloadState = .failed(
                    error.localizedDescription.isEmpty
                        ? "The web video could not be loaded."
                        : error.localizedDescription
                )
            }
        }
        return true
    }

    /// Tries the last web video again, for the playlist entry it came from if there is one.
    @discardableResult
    func retryWebVideoLoad() -> Bool {
        guard let request = webVideoRequest else { return false }
        return startWebVideoLoad(urlString: request.urlString, displayTitle: request.displayTitle,
                                 playlistItemID: request.playlistItemID)
    }

    func cancelWebVideoLoad() {
        mediaLoadPreflight.cancel()
        cancelWebVideoLoad(invalidatePendingRequest: true)
        pendingPlaylistLoad = nil
    }

    func updatePlaylistItemDisplayTitle(itemID: UUID, displayTitle: String) {
        if preflightPlaylistLoad?.itemID == itemID {
            preflightPlaylistLoad?.displayTitle = displayTitle
            mediaLoadPreflight.updateTitle(displayTitle)
        }
        if pendingPlaylistLoad?.itemID == itemID {
            pendingPlaylistLoad?.displayTitle = displayTitle
        }
        if loadedPlaylistItemID == itemID {
            videoTitle = displayTitle
        }
    }

    private func setPendingPlaylistLoad(itemID: UUID?, displayTitle: String?) {
        guard let itemID, let displayTitle else {
            pendingPlaylistLoad = nil
            return
        }
        pendingPlaylistLoad = PlaylistLoadContext(
            itemID: itemID,
            displayTitle: displayTitle
        )
    }

    private func cancelWebVideoLoad(invalidatePendingRequest: Bool) {
        let requestID = webVideoRequestID
        webVideoDownloadTask?.cancel()
        webVideoDownloadTask = nil
        webVideoRequestID = nil
        if invalidatePendingRequest,
           let requestID,
           pendingLoadRequestID == requestID {
            pendingLoadRequestID = nil
        }
        webVideoDownloadState = .idle
    }

    private func finishMediaCacheTransition(keeping retainedLease: WebVideoCacheLease?) {
        for lease in mediaCacheLeases.values where lease.id != retainedLease?.id {
            WebVideoCache.shared.releaseLease(lease)
        }
        mediaCacheLeases.removeAll()
        if let retainedLease {
            mediaCacheLeases[retainedLease.id] = retainedLease
        }
    }

    private func takeMediaCacheLeases() -> [WebVideoCacheLease] {
        let leases = Array(mediaCacheLeases.values)
        mediaCacheLeases.removeAll()
        return leases
    }

    nonisolated private static func releaseMediaCacheLeases(
        _ leases: [WebVideoCacheLease]
    ) {
        for lease in leases {
            WebVideoCache.shared.releaseLease(lease)
        }
    }

    private func prepareVideoLoad(
        url: URL,
        displayTitle: String?,
        preacquiredCacheLease: WebVideoCacheLease? = nil,
        webSourceURL: URL? = nil,
        playlistItemID: UUID? = nil,
        holdsPicture: Bool = true,
        checksLength: Bool = true,
        allowsPlayOnLoad: Bool = true
    ) {
        mediaLoadPreflight.cancel()
        // Keep cached web media alive while the confirmation is pending.
        let lease = preacquiredCacheLease ?? WebVideoCache.shared.acquireLease(for: url)
        if let playlistItemID, let displayTitle {
            preflightPlaylistLoad = PlaylistLoadContext(itemID: playlistItemID, displayTitle: displayTitle)
        }
        let load = { [weak self] in
            guard let self, self.permitMediaChangeOrPresentNotice() else {
                self?.preflightPlaylistLoad = nil
                if let lease { WebVideoCache.shared.releaseLease(lease) }
                return
            }
            self.pendingPlaylistLoad = self.preflightPlaylistLoad
            self.preflightPlaylistLoad = nil
            self.performVideoLoad(
                url: url,
                displayTitle: self.pendingPlaylistLoad?.displayTitle ?? displayTitle,
                preacquiredCacheLease: lease,
                webSourceURL: webSourceURL,
                holdsPicture: holdsPicture,
                allowsPlayOnLoad: allowsPlayOnLoad
            )
        }
        if !checksLength || MediaFileSupport.kind(for: url).isStillVisual {
            load()
        } else {
            mediaLoadPreflight.check(
                url: url,
                title: displayTitle ?? url.lastPathComponent,
                onLoad: load,
                onCancel: { [weak self] in
                    self?.preflightPlaylistLoad = nil
                    if let lease { WebVideoCache.shared.releaseLease(lease) }
                }
            )
        }
    }

    private func performVideoLoad(
        url: URL,
        displayTitle: String?,
        mediaKind knownKind: MediaKind? = nil,
        preacquiredCacheLease: WebVideoCacheLease? = nil,
        webSourceURL: URL? = nil,
        holdsPicture: Bool,
        allowsPlayOnLoad: Bool
    ) {
        // A caller that knows the kind has looked at the disk, for the lease too.
        let loadCacheLease = preacquiredCacheLease
            ?? (knownKind == nil ? WebVideoCache.shared.acquireLease(for: url) : nil)
        if let loadCacheLease {
            mediaCacheLeases[loadCacheLease.id] = loadCacheLease
        }
        let mediaKind = knownKind ?? MediaFileSupport.kind(for: url)
        disconnectSyphonInput()
        disconnectBrowserInput()
        pdfPageTask?.cancel()
        pdfPageTask = nil
        let previousTask = loadTask
        previousTask?.cancel()
        let loadID = beginExpectedLoad()
        loadIDToPlay = allowsPlayOnLoad ? loadID : nil
        // The deck, Master and Syphon keep the picture until the file has one.
        resetVideoState(holdsPicture: holdsPicture)
        isOpeningFile = true
        if let webSourceURL {
            webSourceURLsByLoadID[loadID] = webSourceURL
        }
        // Clear loadedVideoURL immediately so SwiftUI's .onChange(loadedVideoURL)
        // fires stopSync() now instead of waiting for the new delegate to flip it.
        loadedVideoURL = nil
        audioProcessing = mediaKind.isStillVisual ? .idle : .processing
        markerSourceURL = url
        let service = playerService
        let settingsSnapshot = AppSettings.shared.snapshot
        let outputDevice = outputController.selection
        #if VJDECK_TESTING
        let completionForTesting = LoadCompletionForTesting()
        loadCompletionForTesting = completionForTesting
        #endif
        loadTask = Task.detached(priority: .userInitiated) { [weak self, previousTask, service, url, mediaKind, loadID, settingsSnapshot, outputDevice, displayTitle, loadCacheLease] in
            #if VJDECK_TESTING
            defer { completionForTesting.markComplete() }
            #endif
            // Serialize: wait for previous load/cleanup to finish before mutating
            // shared playerService state. FFmpeg subprocess terminates on cancel
            // via withTaskCancellationHandler, so this is bounded.
            _ = await previousTask?.value
            do {
                try Task.checkCancellation()
                try await service.loadVideo(
                    url: url,
                    kind: mediaKind,
                    loadID: loadID,
                    settingsSnapshot: settingsSnapshot,
                    outputDevice: outputDevice,
                    displayTitle: displayTitle,
                    saved: { WaveformCache.loadSaved(for: url) }
                )
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard let self, self.acceptsCallback(loadID: loadID) else { return }
                    self.finishMediaCacheTransition(keeping: loadCacheLease)
                    self.finishAudioProcessing()
                }
            } catch is CancellationError {
                return
            } catch {
                print("Failed to load media: \(error)")
                await MainActor.run { [weak self] in
                    guard let self, self.acceptsCallback(loadID: loadID) else { return }
                    self.finishMediaCacheTransition(keeping: nil)
                    self.webSourceURLsByLoadID.removeValue(forKey: loadID)
                    self.pendingPlaylistLoad = nil
                    self.audioProcessing = .idle
                    self.clearExpectedLoad()
                    self.isOpeningFile = false
                    self.frameOutput.clearHeldPicture()
                }
            }
        }
    }

    func togglePlayPause() {
        if let tab = linkedBrowserTab {
            if browserVideoLinked { tab.togglePlayPause() }
            return
        }
        if isStillImage {
            if playbackState == .playing {
                pauseStillImageRotation()
            } else {
                startStillImageRotation()
            }
            return
        }
        playerService.togglePlayPause()
        syncPlaybackStateFromService()
        if audioProcessing == .ready { audioProcessing = .idle }
    }

    func play() {
        if let tab = linkedBrowserTab {
            if browserVideoLinked { tab.setPlaying(true) }
            return
        }
        if isStillImage {
            startStillImageRotation()
            return
        }
        playInternal()
    }

    func pause() {
        if let tab = linkedBrowserTab {
            if browserVideoLinked { tab.setPlaying(false) }
            return
        }
        if isStillImage {
            pauseStillImageRotation()
            return
        }
        playerService.pause()
        syncPlaybackStateFromService()
    }

    private func playInternal() {
        if isStillImage {
            startStillImageRotation()
            return
        }
        playerService.play()
        syncPlaybackStateFromService()
        if audioProcessing == .ready { audioProcessing = .idle }
    }

    private func syncPlaybackStateFromService() {
        playbackState = playerService.state
    }

    func setStillImageRotationPeriod(_ seconds: Double) {
        guard isStillImage else { return }
        let clamped = min(30, max(0.5, seconds))
        frameOutput.setStillImageRotationPeriod(clamped, at: CACurrentMediaTime())
        stillImageRotationPeriod = clamped
    }

    func toggleStillImageMirror() {
        guard isStillImage else { return }
        stillImageIsMirrored.toggle()
        frameOutput.setStillImageMirrored(stillImageIsMirrored)
    }

    func setStillImageZoomPercent(_ percent: Double) {
        guard isStillImage else { return }
        let clamped = min(300, max(25, percent))
        stillImageZoomPercent = clamped
        frameOutput.setStillImageZoomScale(Float(clamped / 100))
    }

    var canShowPreviousPDFPage: Bool {
        isPDF && !isPDFPageLoading && pdfPageIndex > 0
    }

    var canShowNextPDFPage: Bool {
        isPDF && !isPDFPageLoading && pdfPageIndex + 1 < pdfPageCount
    }

    func showPreviousPDFPage() {
        showPDFPage(at: pdfPageIndex - 1)
    }

    func showNextPDFPage() {
        showPDFPage(at: pdfPageIndex + 1)
    }

    private func showPDFPage(at pageIndex: Int) {
        guard isPDF,
              !isPDFPageLoading,
              pageIndex >= 0,
              pageIndex < pdfPageCount,
              pageIndex != pdfPageIndex,
              let loadID = currentLoadID() else { return }

        isPDFPageLoading = true
        let service = playerService
        pdfPageTask = Task.detached(priority: .userInitiated) { [weak self, service] in
            do {
                let didShowPage = try service.showPDFPage(at: pageIndex, loadID: loadID)
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard let self, self.acceptsCallback(loadID: loadID) else { return }
                    if didShowPage {
                        self.pdfPageIndex = pageIndex
                    }
                    self.isPDFPageLoading = false
                    self.pdfPageTask = nil
                }
            } catch is CancellationError {
                return
            } catch {
                print("Failed to render PDF page \(pageIndex + 1): \(error)")
                await MainActor.run { [weak self] in
                    guard let self, self.acceptsCallback(loadID: loadID) else { return }
                    self.isPDFPageLoading = false
                    self.pdfPageTask = nil
                }
            }
        }
    }

    private func startStillImageRotation() {
        guard isStillImage, playbackState != .playing else { return }
        frameOutput.startStillImageRotation(at: CACurrentMediaTime())
        playbackState = .playing
    }

    private func pauseStillImageRotation() {
        guard isStillImage else { return }
        frameOutput.pauseStillImageRotation(at: CACurrentMediaTime())
        playbackState = .paused
    }

    // MARK: - DJ Cue

    /// Persistent cue marker in raw audio sample seconds. Defaults to 0.0
    /// when a track loads without a cached cue. Set explicitly via CUE press
    /// at a non-cue position (Pioneer-style). Stored raw — not latency-
    /// compensated — so seek-back is symmetric.
    @Published private(set) var cuePoint: Double? = 0.0
    @Published private(set) var isCueHeld: Bool = false
    @Published private(set) var cuePlayLocked: Bool = false

    /// Tolerance for "near cue marker" — paused presses inside this window
    /// trigger hold-preview; outside it relocate the marker.
    private static let cueNearTolerance: Double = 0.2

    /// True when the deck is in cue-preview mode — playing only because CUE is
    /// held, not as a committed play. Use this to keep the play button showing
    /// the play icon during preview.
    var isCuePreviewing: Bool { isCueHeld && !cuePlayLocked }

    private var currentAudioTime: Double {
        playerService.audioCurrentTime ?? currentTimeSeconds
    }

    /// Where CUE actually takes playback: a cue outside the playback range
    /// acts at the in point, and the saved cue is left unchanged.
    private var reachableCuePoint: Double? {
        guard let cue = cuePoint, playbackRange != nil, durationSeconds > 0 else { return cuePoint }
        return playbackStartPosition(cue / durationSeconds) * durationSeconds
    }

    private var isAtCueMarker: Bool {
        guard let cue = reachableCuePoint else { return false }
        return abs(currentAudioTime - cue) < Self.cueNearTolerance
    }

    func cuePress() {
        // A routed tab's CUE is the playback bar's CUE, so both share one cue point.
        if let tab = linkedBrowserTab {
            // A scratch seek still waiting lands first: paused, CUE takes the time shown.
            browserLink?.flushScrubSeek()
            tab.cuePress()
            return
        }
        guard !isStillImage else { return }
        if playbackState == .playing {
            // Rule 3: jump to cue marker, pause. If no marker exists yet,
            // place one at the current position without changing playback.
            guard let cue = reachableCuePoint else {
                cuePoint = currentAudioTime
                frameOutput.setCuePoint(currentAudioTime)
                saveCuePointToCache()
                return
            }
            playerService.pause()
            syncPlaybackStateFromService()
            let cmTime = CMTimeMakeWithSeconds(cue, preferredTimescale: 600)
            playerService.seek(to: cmTime)
            return
        }

        // Paused
        if isAtCueMarker {
            // Rule 2: at cue marker → hold-preview, snap back on release.
            isCueHeld = true
            cuePlayLocked = false
            playInternal()
        } else {
            // Rule 1: not at marker → set marker here, do not play.
            cuePoint = currentAudioTime
            frameOutput.setCuePoint(currentAudioTime)
            saveCuePointToCache()
        }
    }

    func cueRelease() {
        if let tab = linkedBrowserTab {
            // Going back to the cue point: a scratch seek still waiting must not land after it.
            if tab.isCueHeld, tab.isCuePreviewing { browserLink?.cancelPendingScrubSeek() }
            tab.cueRelease()
            return
        }
        guard isCueHeld else { return }
        let shouldSnapBack = !cuePlayLocked
        let cue = reachableCuePoint
        isCueHeld = false
        cuePlayLocked = false
        guard shouldSnapBack, let cue else { return }
        playerService.pause()
        syncPlaybackStateFromService()
        let cmTime = CMTimeMakeWithSeconds(cue, preferredTimescale: 600)
        playerService.seek(to: cmTime)
    }

    /// Called when the play button is tapped during a cue hold — commits to
    /// playback so releasing CUE does not snap back.
    func cueLockPlay() {
        if let tab = linkedBrowserTab {
            // Play during a held CUE commits playback on the tab (see WebBrowserTab.togglePlayPause).
            if tab.isCueHeld { tab.togglePlayPause() }
            return
        }
        guard isCueHeld else { return }
        cuePlayLocked = true
        if playbackState != .playing {
            playInternal()
        }
    }

    /// Takes `cueLockPlay` back while CUE is still held: releasing it snaps back.
    func cueUnlockPlay() {
        if isCueHeld { cuePlayLocked = false }
    }

    func stop() {
        if let tab = linkedBrowserTab {
            guard browserVideoLinked else { return }
            tab.setPlaying(false, holdsShownTime: false)
            if hasSeekableTimeline {
                seek(toNormalized: playbackRange?.start ?? 0)
            }
            return
        }
        if isStillImage {
            resetStillImagePlayback()
            return
        }
        playerService.stop()
        syncPlaybackStateFromService()
    }

    // MARK: - Cues of the Cue List

    // Unlike the deck's buttons these say how the deck is to be, whatever it does now: none sets
    // or moves a cue point.

    /// Plays from where it is. A held CUE no longer brings it back.
    func playForCue() {
        if isCueHeld || linkedBrowserTab?.isCueHeld == true { cueLockPlay() } else { play() }
    }

    /// Paused at the cue point.
    func returnToCuePoint() {
        guard hasSeekableTimeline else { return pause() }
        pause()
        let seconds = linkedBrowserTab?.cuePointSeconds ?? reachableCuePoint ?? 0
        seek(toNormalized: seconds / durationSeconds)
    }

    /// Plays from the hot cue. False when the slot is empty. `saved`: where the file has it, for a
    /// deck that only just opened it.
    func playHotCue(at index: Int, saved: Double? = nil) -> Bool {
        guard hasSeekableTimeline, hotCues.indices.contains(index), let position = hotCues[index] ?? saved,
              seek(toNormalized: playbackStartPosition(position)) else { return false }
        playForCue()
        return true
    }

    /// Back to where playing the file starts. Nothing moves when it is there already.
    func returnToStart() {
        if isStillImage { return resetStillImagePlayback() }
        let start = playbackRange?.start ?? 0
        guard hasSeekableTimeline,
              playbackState == .playing || abs(normalizedPosition - start) * durationSeconds > 0.02 else { return }
        seek(toNormalized: start)
    }

    func resetStillImagePlayback() {
        guard isStillImage else { return }
        frameOutput.resetStillImage()
        stillImageZoomPercent = 100
        playbackState = .paused
    }

    func setNormalize(_ enabled: Bool) {
        playerService.setNormalize(enabled)
    }

    func setMasterTempo(_ enabled: Bool) {
        playerService.setMasterTempo(enabled)
    }

    func cleanup() {
        dismissMediaChangeBlockedNotice()
        cancelWebVideoLoad()
        pendingLoadRequestID = nil
        pendingPlaylistLoad = nil
        loadedPlaylistItemID = nil
        let previousTask = loadTask
        let cacheLeases = takeMediaCacheLeases()
        previousTask?.cancel()
        loadTask = nil
        pdfPageTask?.cancel()
        pdfPageTask = nil
        clearExpectedLoad()
        waveformTimer?.invalidate()
        waveformTimer = nil
        // Cancel pending Syphon restart
        syphonRestartWork?.cancel()
        syphonRestartWork = nil
        syphonNameObserver?.cancel()
        syphonNameObserver = nil
        frameCacheObserver?.cancel()
        frameCacheObserver = nil
        masterResolutionObserver?.cancel()
        masterResolutionObserver = nil
        outputBackgroundObserver?.cancel()
        outputBackgroundObserver = nil
        playbackRateRangeObserver?.cancel()
        playbackRateRangeObserver = nil
        hotCueCacheObserver?.cancel()
        hotCueCacheObserver = nil
        outputController.stop()

        // Syphon & Web Browser input cleanup
        disconnectSyphonInput()
        disconnectBrowserInput()
        browserAvailabilityObserver?.cancel()
        browserAvailabilityObserver = nil
        browserActiveTabsObserver?.cancel()
        browserActiveTabsObserver = nil
        browserTabTitlesObserver?.cancel()
        browserTabTitlesObserver = nil
        if let observer = syphonRetireObserver {
            NotificationCenter.default.removeObserver(observer)
            syphonRetireObserver = nil
        }

        // Clear pixel buffer first to prevent render-after-cleanup
        frameOutput.clearPicture()

        // Retire the Syphon server now: a deck reopened under the same number
        // right away must not meet this one still publishing under its name.
        syphonService?.stop()
        syphonService?.releaseNumber()

        // Defer service teardown until the in-flight load task exits so libav C
        // contexts aren't freed while loadVideo is still using them. Capture the
        // service strongly so it's cleaned up even if the view model is gone.
        let svc = playerService
        Task.detached {
            _ = await previousTask?.value
            svc.cleanup()
            Self.releaseMediaCacheLeases(cacheLeases)
        }
    }

    @Published private(set) var basePlaybackRate: Float = DeckPlaybackRate.defaultRate
    @Published private(set) var currentRate: Float = DeckPlaybackRate.defaultRate {
        didSet { syncRenderTempo() }
    }
    @Published private(set) var activeNudgeRate: Float?
    /// The rate the waveform's scale follows (see `syncRenderTempo`): the deck's
    /// tempo readout multiplies a track's BPM by it.
    @Published private(set) var sustainedTempo: Double = 1
    /// The shown track's BPM where the deck is in it, at the deck's tempo; nil without beats.
    var playingBPM: Double? {
        shownBeatGrid.map { $0.tempos.bpm(at: currentTimeSeconds) * sustainedTempo }
    }
    @Published var volume: Float = 1.0 {
        didSet {
            if let tab = linkedBrowserTab {
                if !isApplyingBrowserState { tab.setVolume(Double(volume)) }
                return
            }
            if !isMuted { playerService.setVolume(volume) }
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            if let tab = linkedBrowserTab {
                if !isApplyingBrowserState, tab.isPageMuted != isMuted { tab.setMuted(isMuted) }
                return
            }
            playerService.setVolume(isMuted ? 0 : volume)
        }
    }
    /// Set by the deck's output menu. Every set applies, so choosing the
    /// current output again re-applies it.
    @Published var deckAudioOutput: DeckAudioOutput = .appDefault {
        didSet {
            outputController.select(deckAudioOutput)
            saveDeckAudioOutput()
        }
    }
    private lazy var outputController = DeckAudioOutputController(
        deviceSnapshots: AudioDeviceMonitor.shared.$snapshot.eraseToAnyPublisher(),
        appDefault: AppSettings.shared.$selectedOutputDevice.eraseToAnyPublisher()
    ) { [weak self] deviceID, onlyIfNeeded in
        self?.playerService.setOutputDevice(deviceID, onlyIfNeeded: onlyIfNeeded)
    }

    private var wasPlayingBeforeNudge = false
    private var isNudging = false
    private var autoSyncPlaybackRate: Float? {
        didSet {
            // Ended, also by a tab link taking the Deck over: the scale leaves the tempo it matched.
            guard autoSyncPlaybackRate == nil, oldValue != nil else { return }
            autoSyncTempo = nil
            syncRenderTempo()
        }
    }
    /// The tempo Auto Sync matched, without the phase correction its rate adds; nil when unknown.
    private var autoSyncTempo: Float?

    /// Gives the waveform's scale the deck's tempo: the rate it plays at,
    /// without a nudge or Auto Sync's phase correction, which only push the
    /// waveform along faster or slower. A nudge sets the rate after marking
    /// itself active and is released before the sustained rate comes back.
    private func syncRenderTempo() {
        guard activeNudgeRate == nil, !isNudging else { return }
        let tempo = Double(abs(autoSyncPlaybackRate != nil ? autoSyncTempo ?? currentRate : currentRate))
        frameOutput.setTempo(tempo)
        if sustainedTempo != tempo { sustainedTempo = tempo }
    }

    private var sustainedPlaybackRate: Float {
        DeckPlaybackRate.resolvedRate(
            base: basePlaybackRate,
            autoSyncRate: autoSyncPlaybackRate,
            in: rateRange
        )
    }

    private func applySustainedPlaybackRate() {
        let rate = sustainedPlaybackRate
        currentRate = rate
        playerService.setRate(rate)
    }

    /// Changes the deck's sustained playback rate without entering the temporary
    /// nudge/scrub mode used by the waveform edges and mapped slow/fast controls.
    func setBasePlaybackRate(_ rate: Float) {
        setBasePlaybackRate(rate, in: rateRange)
    }

    private func setBasePlaybackRate(_ rate: Float, in range: DeckPlaybackRate.Range) {
        let rate = DeckPlaybackRate.clamped(rate, in: range)
        basePlaybackRate = rate

        if let tab = linkedBrowserTab {
            guard browserVideoLinked else { return }
            // The tab keeps a held nudge in control and applies this rate on release.
            // Float → Double would send 1.0499999523 for 1.05.
            tab.setPlaybackRate((Double(rate) * 10_000).rounded() / 10_000)
            // While Auto Sync drives the video, the shown rate is its rate (see applyLinkedBrowserState).
            if !isNudging, tab.autoSyncRate == nil { currentRate = rate }
            return
        }

        // Keep an active nudge in control until it is released. Its release path
        // will pick up the latest fader position.
        guard !isNudging else { return }

        // Auto Sync owns the actual rate while active. Keep only the newly
        // selected fader value so it can be restored when sync ends.
        guard autoSyncPlaybackRate == nil else { return }
        currentRate = rate
        guard isVideoLoaded, !isLiveExternalInputActive, !isStillImage else { return }
        applySustainedPlaybackRate()
    }

    /// Gives Auto Sync temporary ownership of the actual playback rate. Start
    /// from unity because its drift controller emits absolute rates around 1.0.
    func beginSyncRateControl() {
        guard autoSyncPlaybackRate == nil else { return }
        autoSyncPlaybackRate = 1.0
        if let tab = linkedBrowserTab {
            // The tab keeps a held nudge in control and applies this rate on release.
            tab.setAutoSyncRate(1.0)
            return
        }
        guard !isNudging else { return }
        currentRate = 1.0
        guard isVideoLoaded,
              !isLiveExternalInputActive,
              !isStillImage else { return }
        applySustainedPlaybackRate()
    }

    /// Applies the absolute rate emitted by Auto Sync. A manual nudge keeps
    /// control until release, then the most recent sync rate takes over.
    /// `tempo` is the tempo it matched, which the waveform's scale follows;
    /// nil uses the rate.
    func setSyncPlaybackRate(_ rate: Float, tempo: Float? = nil) {
        guard autoSyncPlaybackRate != nil,
              rate.isFinite,
              rate > 0 else { return }
        autoSyncPlaybackRate = rate
        autoSyncTempo = tempo.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let tab = linkedBrowserTab {
            tab.setAutoSyncRate(Double(rate))
            // The tab's rate comes back only when it differs; the tempo may change without it.
            syncRenderTempo()
            return
        }

        guard !isNudging else { return }
        currentRate = rate
        guard isVideoLoaded,
              !isLiveExternalInputActive,
              !isStillImage else { return }
        playerService.setSoftSyncRate(rate)
    }

    /// Releases Auto Sync ownership and restores the operator's stored fader
    /// rate. If a nudge is held, its release path performs the restoration.
    func endSyncRateControl() {
        guard autoSyncPlaybackRate != nil else { return }
        autoSyncPlaybackRate = nil
        if let tab = linkedBrowserTab {
            tab.setAutoSyncRate(nil)
            // The tab's own rate, as its next report shows it; the waveform's
            // scale leaves the tempo Auto Sync matched even if the rate is unchanged.
            if !isNudging { currentRate = Float(tab.effectivePlaybackRate) }
            return
        }
        guard !isNudging else { return }
        currentRate = basePlaybackRate
        guard isVideoLoaded,
              !isLiveExternalInputActive,
              !isStillImage else { return }
        applySustainedPlaybackRate()
    }

    /// Applies a temporary slow/fast nudge. Passing 1.0 releases the nudge and
    /// returns playback to the sustained rate selected by the rate fader.
    func setRate(_ rate: Float) {
        setTemporaryNudgeRate(rate == 1.0 ? nil : rate)
    }

    /// Jog-wheel pitch bends need to be able to apply an exact 1.0x rate while
    /// remaining in temporary-control mode, so release is represented by nil.
    func setJogNudgeRate(_ rate: Float?) {
        setTemporaryNudgeRate(rate)
    }

    private func setTemporaryNudgeRate(_ rate: Float?) {
        if browserLink != nil {
            setBrowserNudgeRate(rate)
            return
        }
        guard !isLiveExternalInputActive, !isStillImage else { return }

        if let rate, rate.isFinite, rate > 0 {
            activeNudgeRate = rate
            currentRate = rate
            if !isNudging {
                isNudging = true
                wasPlayingBeforeNudge = playbackState == .playing
            }

            if !wasPlayingBeforeNudge {
                // Stopped: left=reverse, right=forward scrub
                let scrubRate: Float = rate < 1.0 ? -(1.0 - rate) * 5.0 : rate
                playerService.startScrub(rate: scrubRate)
                syncPlaybackStateFromService()
            } else {
                // Playing: left=0.8x slow, right=1.2x fast
                playerService.setRate(rate)
            }
        } else {
            // Released
            activeNudgeRate = nil
            if isNudging, !wasPlayingBeforeNudge {
                playerService.stopScrub()
                syncPlaybackStateFromService()
            }
            isNudging = false
            applySustainedPlaybackRate()
        }
    }

    @discardableResult
    func seek(toNormalized position: Double) -> Bool {
        if let link = browserLink {
            guard hasSeekableTimeline else { return false }
            let targetPosition = clampedToPlaybackRange(position)
            updateVisiblePosition(toNormalized: targetPosition)
            link.seek(toSeconds: targetPosition * durationSeconds)
            return true
        }
        let targetPosition = clampedToPlaybackRange(position)
        let previousPosition = normalizedPosition
        updateVisiblePosition(toNormalized: targetPosition)
        guard playerService.seek(toNormalized: targetPosition) else {
            updateVisiblePosition(toNormalized: previousPosition)
            return false
        }
        return true
    }

    /// DJ scratch seek — updates position and renders frame while paused, with audio
    func scratchSeek(toNormalized position: Double) {
        let targetPosition = clampedToPlaybackRange(position)
        if let link = browserLink {
            guard hasSeekableTimeline else { return }
            updateVisiblePosition(toNormalized: targetPosition)
            link.scrubSeek(toSeconds: targetPosition * durationSeconds)
            return
        }
        updateVisiblePosition(toNormalized: targetPosition)
        playerService.scratchSeek(toNormalized: targetPosition)
    }

    func beginPreviewSeek() {
        if previewSeekStartPosition == nil {
            previewSeekStartPosition = normalizedPosition
        }
        guard browserLink == nil else { return }
        playerService.beginPreviewSeek()
    }

    func updatePreviewSeek(toNormalized position: Double) {
        if previewSeekStartPosition == nil {
            previewSeekStartPosition = normalizedPosition
        }
        let targetPosition = clampedToPlaybackRange(position)
        if let link = browserLink {
            guard hasSeekableTimeline else { return }
            updateVisiblePosition(toNormalized: targetPosition)
            link.scrubSeek(toSeconds: targetPosition * durationSeconds)
            return
        }
        updateVisiblePosition(toNormalized: targetPosition)
        playerService.updatePreviewSeek(toNormalized: targetPosition)
    }

    func endPreviewSeek(toNormalized position: Double) {
        let targetPosition = clampedToPlaybackRange(position)
        let fallbackPosition = previewSeekStartPosition
        previewSeekStartPosition = nil
        if browserLink != nil {
            seek(toNormalized: targetPosition)
            return
        }
        updateVisiblePosition(toNormalized: targetPosition)
        guard playerService.endPreviewSeek(toNormalized: targetPosition) else {
            if let fallbackPosition {
                updateVisiblePosition(toNormalized: fallbackPosition)
            }
            return
        }
    }

    func commitPreviewSeek() {
        let fallbackPosition = previewSeekStartPosition
        previewSeekStartPosition = nil
        if let link = browserLink {
            link.flushScrubSeek()
            return
        }
        guard playerService.commitPreviewSeek() else {
            if let fallbackPosition {
                updateVisiblePosition(toNormalized: fallbackPosition)
            }
            return
        }
    }

    private func updateVisiblePosition(toNormalized position: Double) {
        guard durationSeconds > 0 else { return }
        playbackClock.jump(to: position * durationSeconds)
        frameOutput.setNormalizedPosition(position)
    }

    func refinePausedScrubFrame(toNormalized position: Double) {
        guard isVideoLoaded, !isStillImage,
              playbackState == .paused || playbackState == .stopped else { return }
        playerService.refinePausedScrubFrame(toNormalized: clampedToPlaybackRange(position))
    }

    /// The normalized position the scratch starts from, where the waveform
    /// shows it; nil for a deck without audio, or a web tab whose waveform
    /// does not show its video running (see `WebBrowserDeckClock.heldTime`).
    @discardableResult
    func startScratch(initialDisplacementSeconds: Double = 0) -> Double? {
        if let link = browserLink {
            // A web scratch is a run of seeks; it moves on from where the waveform shows the
            // video, which draws ahead of the page by its delay to the screen.
            // Only while the page plays it: paused (a CUE just went back), a frame of it playing
            // drawn before the pause reached the waveform shows a time from before.
            guard durationSeconds > 0, link.tab?.detectedMedia?.isPlaying == true,
                  let seconds = link.clock.heldTime(at: CACurrentMediaTime()) else { return nil }
            return clampedToPlaybackRange(seconds / durationSeconds)
        }
        // Started whatever the duration, as `endScratch` always follows.
        let seconds = playerService.startScratch(initialDisplacementSeconds: initialDisplacementSeconds)
        guard let seconds, durationSeconds > 0 else { return nil }
        return seconds / durationSeconds
    }

    func endScratch() {
        if let link = browserLink {
            link.flushScrubSeek()
            return
        }
        playerService.endScratch()
    }

    @discardableResult
    func unloadVideo() -> Bool {
        guard permitMediaChangeOrPresentNotice() else { return false }
        cancelWebVideoLoad()
        pendingLoadRequestID = nil
        pendingPlaylistLoad = nil
        loadedPlaylistItemID = nil
        let previousTask = loadTask
        let cacheLeases = takeMediaCacheLeases()
        previousTask?.cancel()
        pdfPageTask?.cancel()
        pdfPageTask = nil
        clearExpectedLoad()
        // Immediate UI updates so all observers see a consistent "unloaded"
        // state in a single SwiftUI tick (no split between loadedVideoURL and
        // isVideoLoaded changes).
        resetVideoState()
        loadedVideoURL = nil
        videoTitle = "No media loaded"
        audioProcessing = .idle
        markerSourceURL = nil
        // Defer only the playerService teardown behind the load task so libav
        // C contexts aren't freed while loadVideo is still using them.
        let svc = playerService
        #if VJDECK_TESTING
        let completionForTesting = LoadCompletionForTesting()
        loadCompletionForTesting = completionForTesting
        #endif
        loadTask = Task.detached(priority: .utility) { [previousTask, svc, cacheLeases] in
            #if VJDECK_TESTING
            defer { completionForTesting.markComplete() }
            #endif
            _ = await previousTask?.value
            svc.cleanup()
            Self.releaseMediaCacheLeases(cacheLeases)
        }
        return true
    }

    /// `holdsPicture`: another file is being opened, so the picture on screen stays as it is until
    /// that file's first one (`playerDidLoadVideo`), or until it fails to open.
    private func resetVideoState(holdsPicture: Bool = false) {
        let wasPlaying = playbackState == .playing
        #if DEBUG
        debugFrameSourceLock.lock()
        latestDebugFrameSourceText = ""
        debugFrameSourceLock.unlock()
        debugFrameSourceText = ""
        #endif
        isVideoLoaded = false
        isOpeningFile = false
        mediaHasSound = false
        isStillImage = false
        isPDF = false
        pdfPageIndex = 0
        pdfPageCount = 0
        isPDFPageLoading = false
        stillImageRotationPeriod = 5
        stillImageZoomPercent = 100
        stillImageIsMirrored = false
        // Released first, so the waveform's scale takes the rate.
        activeNudgeRate = nil
        isNudging = false
        wasPlayingBeforeNudge = false
        currentRate = basePlaybackRate
        fallbackAudioSourceURL = nil
        loadedWebSourceURL = nil
        loadedPlaylistItemID = nil
        webSourceURLsByLoadID.removeAll()
        savedWaveform = nil
        hotCuesChangedWhileOpening = false
        playbackState = .idle
        durationSeconds = 0
        playbackClock.jump(to: 0)
        markers = []
        hotCues = HotCueSlots.empty
        playbackRange = nil
        playerService.setPlaybackRange(nil)
        earlyAudioURL = nil
        cuePoint = 0.0
        frameOutput.clearMedia(holdsPicture: holdsPicture, wasPlaying: wasPlaying)
        isCueHeld = false
        cuePlayLocked = false
    }

    // MARK: - Syphon Input

    func connectSyphonInput(_ serverInfo: SyphonServerInfo) {
        guard permitMediaChangeOrPresentNotice() else { return }
        disconnectSyphonInput()
        disconnectBrowserInput()
        guard let device = renderer?.device else { return }
        let client = SyphonMetalClient(
            serverDescription: serverInfo.description,
            device: device,
            options: nil,
            newFrameHandler: nil
        )
        guard client.isValid else { return }
        unloadVideo()
        frameOutput.connectSyphonInput(client)
        syphonInputActive = true
        syphonInputServerName = serverInfo.displayName
        syphonInputServerUUID = serverInfo.id
    }

    func disconnectSyphonInput() {
        frameOutput.disconnectSyphonInput()
        syphonInputActive = false
        syphonInputServerName = nil
        syphonInputServerUUID = nil
    }

    // MARK: - Web Browser Input

    /// Shows a Web Browser tab on this Deck. Passing the tab also links the Deck's transport to the
    /// tab's video: play, CUE, loop, seeking, rate, nudges, jog, volume, hot cues, markers and the
    /// playback range all act on it, and the Deck shows its state.
    @discardableResult
    func connectBrowserInput(tab: WebBrowserTab) -> Bool {
        connectBrowserInput(tabID: tab.id, title: tab.title, linking: tab)
    }

    @discardableResult
    func connectBrowserInput(tabID: UUID, title: String? = nil) -> Bool {
        connectBrowserInput(tabID: tabID, title: title, linking: nil)
    }

    private func connectBrowserInput(tabID: UUID, title: String?, linking tab: WebBrowserTab?) -> Bool {
        guard permitMediaChangeOrPresentNotice() else { return false }
        let wasBrowserInput = browserInputActive
        if !wasBrowserInput {
            disconnectSyphonInput()
            unloadVideo()
        }
        frameOutput.connectBrowserInput(tabID: tabID)
        browserInputTabID = tabID
        browserInputTitle = title ?? WebBrowserCaptureService.shared.title(for: tabID)
        browserInputActive = true
        if let tab {
            linkBrowserTab(tab)
        } else {
            unlinkBrowserTab()
        }
        return true
    }

    func disconnectBrowserInput() {
        unlinkBrowserTab()
        frameOutput.disconnectBrowserInput()
        // Drop active flag before clearing tabID so CombineLatest observers never
        // observe a transient (active: true, tabID: nil) state.
        browserInputActive = false
        browserInputTabID = nil
    }

    private func linkBrowserTab(_ tab: WebBrowserTab) {
        guard browserLink?.tab !== tab else { return }
        if browserLink == nil {
            deckSettingsBeforeBrowserLink = (isLooping, basePlaybackRate, volume, isMuted)
            // A file's Auto Sync stops on the next view update; until then its rate and seek
            // callbacks must not reach this tab (another Deck may be syncing it).
            autoSyncPlaybackRate = nil
        } else {
            endBrowserLink()
        }
        browserLink = WebBrowserDeckLink(tab: tab) { [weak self] state in
            self?.applyLinkedBrowserState(state)
        }
        frameOutput.setBrowserVideoClock(browserLink?.clock)
        if let state = browserLink?.state {
            applyLinkedBrowserState(state)
        }
    }

    /// Ends the link and gives the Deck back its own loop, rate, volume and mute.
    private func unlinkBrowserTab() {
        guard browserLink != nil else { return }
        endBrowserLink()
        if let saved = deckSettingsBeforeBrowserLink {
            deckSettingsBeforeBrowserLink = nil
            isLooping = saved.isLooping
            basePlaybackRate = DeckPlaybackRate.clamped(saved.baseRate, in: rateRange)
            volume = saved.volume
            isMuted = saved.isMuted
        }
        currentRate = basePlaybackRate
    }

    /// Releases anything the Deck holds on the tab and clears the tab's timeline from the Deck.
    private func endBrowserLink() {
        guard let link = browserLink else { return }
        // A CUE held through the Deck would otherwise keep previewing on a tab it no longer controls.
        if isCueHeld { link.tab?.cueRelease() }
        if isNudging {
            if wasPlayingBeforeNudge {
                link.tab?.endSpeedNudge()
            } else {
                link.stopNudgeScrub()
            }
        }
        // Auto Sync's rate would otherwise stay on a tab no Deck syncs any more.
        if autoSyncPlaybackRate != nil {
            link.tab?.setAutoSyncRate(nil)
            autoSyncPlaybackRate = nil
        }
        webSound.dropReferenceAudio()
        link.invalidate()
        browserLink = nil
        frameOutput.setBrowserVideoClock(nil)
        let wasNudged = isNudging || activeNudgeRate != nil
        isNudging = false
        wasPlayingBeforeNudge = false
        activeNudgeRate = nil
        // The nudge's rate never reached the waveform's scale; until the next
        // tab or the Deck's own rate takes over, the base rate is the Deck's.
        if wasNudged { currentRate = basePlaybackRate }
        browserVideoLinked = false
        if browserVideoSeekable { browserVideoSeekable = false }
        webSound.clearWaveform()
        previewSeekStartPosition = nil
        playbackState = .idle
        durationSeconds = 0
        playbackClock.jump(to: 0)
        cuePoint = 0.0
        isCueHeld = false
        cuePlayLocked = false
        markers = []
        hotCues = HotCueSlots.empty
        playbackRange = nil
        frameOutput.clearTimeline()
    }

    private func applyLinkedBrowserState(
        _ state: WebBrowserDeckLink.State,
        rateRange: DeckPlaybackRate.Range? = nil
    ) {
        guard browserLink != nil else { return }
        isApplyingBrowserState = true
        defer { isApplyingBrowserState = false }

        if browserVideoLinked != state.hasVideo { browserVideoLinked = state.hasVideo }
        if browserVideoSeekable != state.isSeekable { browserVideoSeekable = state.isSeekable }
        let nextState: PlaybackState = state.hasVideo ? (state.isPlaying ? .playing : .paused) : .idle
        if playbackState != nextState { playbackState = nextState }
        if durationSeconds != state.duration {
            durationSeconds = state.duration
            frameOutput.setDuration(state.duration)
        }

        if isLooping != state.isLooping { isLooping = state.isLooping }
        let baseRate = DeckPlaybackRate.clamped(
            Float(state.playbackRate),
            in: rateRange ?? self.rateRange
        )
        if basePlaybackRate != baseRate { basePlaybackRate = baseRate }
        // The Deck's own nudge or paused scrub owns the shown rate until it is released.
        if !isNudging {
            let nudge = state.nudgeRate.map { Float($0) }
            // A released nudge gives the waveform's scale the rate back, even an unchanged one.
            let nudgeEnded = activeNudgeRate != nil && nudge == nil
            if activeNudgeRate != nudge { activeNudgeRate = nudge }
            let rate = nudge ?? state.autoSyncRate.map { Float($0) } ?? Float(state.playbackRate)
            if nudgeEnded || abs(currentRate - rate) > 0.0001 { currentRate = rate }
        }
        let tabVolume = Float(state.volume)
        if abs(volume - tabVolume) > 0.004 { volume = tabVolume }
        if isMuted != state.isMuted { isMuted = state.isMuted }

        if cuePoint != state.cuePoint {
            cuePoint = state.cuePoint
            frameOutput.setCuePoint(state.cuePoint)
        }
        if isCueHeld != state.isCueHeld { isCueHeld = state.isCueHeld }
        if cuePlayLocked { cuePlayLocked = false }

        let tabHotCues = HotCueSlots.normalized(state.hotCues)
        if hotCues != tabHotCues {
            hotCues = tabHotCues
            updateHotCueRenderState()
        }
        if markers != state.markers {
            markers = state.markers
            frameOutput.setMarkers(state.markers)
        }
        if playbackRange != state.playbackRange {
            playbackRange = state.playbackRange
            frameOutput.setPlaybackRange(state.playbackRange)
        }
        webSound.apply(state)
        advanceBrowserClock()
    }

    // MARK: - Auto Sync

    /// The Deck holds media Auto Sync can run on: a loaded video or audio file, or a routed web
    /// video whose audio was decoded. Its reference audio must still be prepared (SyncViewModel).
    var canAutoSync: Bool {
        if browserInputActive {
            return webSound.syncAudioURL != nil && hasSeekableTimeline
        }
        return isVideoLoaded && !isStillImage && !syphonInputActive
    }

    /// The playback time Auto Sync measures drift against. A routed tab's is the page's exact
    /// time as is; the Deck clock holds through small backward steps.
    var autoSyncPlaybackTime: Double {
        if let link = browserLink {
            return link.precisePlaybackTime() ?? currentTimeSeconds
        }
        return currentTimeSeconds
    }

    /// Auto Sync's hard seek.
    func autoSyncSeek(to time: CMTime) -> Bool {
        if let link = browserLink {
            let seconds = CMTimeGetSeconds(time)
            // Only a sync run that began on this tab (see beginSyncRateControl) may move it.
            guard autoSyncPlaybackRate != nil, hasSeekableTimeline, seconds.isFinite else { return false }
            let target = max(0, min(durationSeconds, seconds))
            updateVisiblePosition(toNormalized: target / durationSeconds)
            link.seek(toSeconds: target)
            return true
        }
        return playerService.seek(to: time)
    }

    /// Slow/Fast and jog bends on a routed tab: a rate change while playing, like a file, and a
    /// seek-driven scrub while paused (forward at the fast rate, backward for slow).
    private func setBrowserNudgeRate(_ rate: Float?) {
        guard let link = browserLink, let tab = link.tab else { return }
        if let rate, rate.isFinite, rate > 0 {
            guard browserVideoLinked else { return }
            if !isNudging {
                isNudging = true
                wasPlayingBeforeNudge = playbackState == .playing
            }
            activeNudgeRate = rate
            currentRate = rate
            if wasPlayingBeforeNudge {
                tab.beginSpeedNudge(Double(rate))
            } else if hasSeekableTimeline {
                let scrubRate = rate < 1.0 ? -(1.0 - rate) * 5.0 : rate
                link.startNudgeScrub(rate: Double(scrubRate), from: currentTimeSeconds)
            }
        } else {
            if isNudging {
                if wasPlayingBeforeNudge {
                    tab.endSpeedNudge()
                } else {
                    link.stopNudgeScrub()
                }
            }
            isNudging = false
            wasPlayingBeforeNudge = false
            activeNudgeRate = nil
            currentRate = Float(tab.effectivePlaybackRate)
        }
    }

    /// Runs the Deck clock on the routed tab's playback time (the page's exact time carried
    /// forward, as the waveform shows it).
    private func advanceBrowserClock() {
        guard let link = browserLink, let time = link.currentTime() else { return }
        // Seeks made in the page (or while paused) show at once, not on the clock's next redraw.
        if abs(time - playbackClock.seconds) > 0.25 {
            playbackClock.jump(to: time)
        } else {
            playbackClock.advance(to: time)
        }
        let duration = durationSeconds
        if duration > 0 {
            let normalized = max(0, min(1, time / duration))
            frameOutput.setNormalizedPosition(normalized)
        }
    }

    /// Toggle marker at normalized position. If one exists nearby, remove it; otherwise add.
    func toggleMarker(at position: Double, removeRadius: Double? = nil) {
        if browserLink != nil {
            guard hasSeekableTimeline else { return }
        } else {
            // While a file opens, its saved markers are not here yet: one of these would replace them.
            guard isVideoLoaded, !isLiveExternalInputActive, !isStillImage else { return }
        }
        let threshold = removeRadius ?? (durationSeconds > 0 ? 2.0 / durationSeconds : 0.01)  // ~2 seconds
        if let idx = markers.firstIndex(where: { abs($0 - position) < threshold }) {
            markers.remove(at: idx)
        } else {
            markers.append(position)
            markers.sort()
        }
        frameOutput.setMarkers(markers)
        linkedBrowserTab?.markers = markers
        saveMarkersToCache()
    }

    /// The loaded file's peaks as the cache had them, for the deck's waveform; nil without any.
    private(set) var savedWaveform: WaveformData?

    /// Another deck edited the hot cues of the file this one is opening: `hotCues` has them.
    private var hotCuesChangedWhileOpening = false

    /// Original media URL shared by marker, cue, and hot-cue caches.
    var markerSourceURL: URL? {
        didSet {
            hotCueSourceIdentifier = markerSourceURL.map(WaveformCache.hotCueSourceIdentifier)
        }
    }

    private func saveMarkersToCache() {
        guard let url = markerSourceURL else { return }
        WaveformCache.saveMarkers(markers, for: url)
    }

    func restoreMarkers(_ cached: [Double]) {
        markers = cached
        frameOutput.setMarkers(cached)
    }

    /// Empty slots set a position; assigned slots seek and start playback.
    func triggerHotCue(at index: Int, removing: Bool = false) {
        guard hasSeekableTimeline, hotCues.indices.contains(index) else { return }
        if removing {
            removeHotCue(at: index)
        } else if let position = hotCues[index] {
            if seek(toNormalized: playbackStartPosition(position)) { play() }
        } else {
            let position = normalizedPosition
            guard position.isFinite else { return }
            if let url = markerSourceURL,
               let result = WaveformCache.mutateHotCue(at: index, mutation: .assignIfEmpty(position), for: url) {
                restoreHotCues(result.hotCues)
                if let existing = result.existingPosition,
                   seek(toNormalized: playbackStartPosition(existing)) { play() }
                return
            }
            hotCues[index] = min(1, max(0, position))
            updateHotCueRenderState()
            linkedBrowserTab?.hotCues = hotCues
        }
    }

    func removeHotCue(at index: Int) {
        guard hasSeekableTimeline, hotCues.indices.contains(index) else { return }
        if let url = markerSourceURL,
           let result = WaveformCache.mutateHotCue(at: index, mutation: .remove, for: url) {
            restoreHotCues(result.hotCues)
            return
        }
        guard hotCues[index] != nil else { return }
        hotCues[index] = nil
        updateHotCueRenderState()
        linkedBrowserTab?.hotCues = hotCues
    }

    func restoreHotCues(_ cached: [Double?]) {
        hotCues = HotCueSlots.normalized(cached)
        updateHotCueRenderState()
    }

    /// A timeline that can seek: a loaded video or audio file, or a routed tab's on-demand video.
    var hasSeekableTimeline: Bool {
        if browserLink != nil {
            return browserVideoSeekable && durationSeconds.isFinite && durationSeconds > 0
        }
        return isVideoLoaded && !isStillImage && !isLiveExternalInputActive
            && durationSeconds.isFinite && durationSeconds > 0
    }

    private func updateHotCueRenderState() {
        frameOutput.setHotCues(hotCues)
    }

    private func reloadHotCuesFromCache(matching identifier: String) {
        guard hotCueSourceIdentifier == identifier, let url = markerSourceURL else { return }
        restoreHotCues(WaveformCache.loadHotCues(for: url))
        hotCuesChangedWhileOpening = !isVideoLoaded
    }

    /// Apply a cached cue point (nil = no saved cue → default to 0.0).
    func restoreCuePoint(_ cached: Double?) {
        let value = cached ?? 0.0
        cuePoint = value
        frameOutput.setCuePoint(value)
    }

    private func saveCuePointToCache() {
        guard let url = markerSourceURL else { return }
        WaveformCache.saveCuePoint(cuePoint, for: url)
    }

    // MARK: - Playback Range

    /// Shortest section the in and out points can enclose.
    static let minimumPlaybackRangeSeconds = 0.1

    var canEditPlaybackRange: Bool { hasSeekableTimeline }

    /// What `playbackRange` belongs to: one load of a file, or one video of a linked tab.
    struct PlaybackRangeOwner: Equatable {
        fileprivate var loadID: Int?
        fileprivate var tab: ObjectIdentifier?
        fileprivate var tabCueState = 0
    }

    /// A drag of an edge ends when this changes: the range it moved is gone.
    var playbackRangeOwner: PlaybackRangeOwner {
        guard let tab = linkedBrowserTab else { return PlaybackRangeOwner(loadID: currentLoadID()) }
        return PlaybackRangeOwner(tab: ObjectIdentifier(tab), tabCueState: tab.cueStateSerial)
    }

    /// Moves one edge of the playback range. Drags pass `persist: false` for
    /// each update and call `commitPlaybackRange()` when the gesture ends.
    func setPlaybackRangeEdge(_ edge: PlaybackRange.Edge, to position: Double, persist: Bool = true) {
        guard hasSeekableTimeline, position.isFinite else { return }
        let current = playbackRange ?? .full
        let minimumLength = min(1, Self.minimumPlaybackRangeSeconds / durationSeconds)
        let position = max(0, min(1, position))
        // The minimum length keeps the edges apart, so nil means the edges
        // reached the ends of the media.
        let updated: PlaybackRange?
        switch edge {
        case .start:
            updated = PlaybackRange(start: min(position, current.end - minimumLength), end: current.end)
        case .end:
            updated = PlaybackRange(start: current.start, end: max(position, current.start + minimumLength))
        }
        applyPlaybackRange(updated, persist: persist)
    }

    func resetPlaybackRangeEdge(_ edge: PlaybackRange.Edge) {
        setPlaybackRangeEdge(edge, to: edge == .start ? 0 : 1)
    }

    func clearPlaybackRange() {
        guard hasSeekableTimeline else { return }
        applyPlaybackRange(nil, persist: true)
    }

    func commitPlaybackRange() {
        // A drag may end while the next file opens: that one keeps its own.
        guard hasSeekableTimeline else { return }
        savePlaybackRangeToCache()
    }

    /// Apply a cached range (nil = no saved range → whole file).
    func restorePlaybackRange(_ cached: PlaybackRange?) {
        applyPlaybackRange(cached, persist: false)
    }

    private func applyPlaybackRange(_ range: PlaybackRange?, persist: Bool) {
        if range != playbackRange {
            playbackRange = range
            frameOutput.setPlaybackRange(range)
            if let tab = linkedBrowserTab {
                tab.setPlaybackRange(range)
            } else {
                playerService.setPlaybackRange(range)
            }
        }
        if persist { savePlaybackRangeToCache() }
        movePlayheadIntoPlaybackRange()
    }

    private func savePlaybackRangeToCache() {
        guard let url = markerSourceURL else { return }
        WaveformCache.savePlaybackRange(playbackRange, for: url)
    }

    /// Limits a normalized position to the playback range (0–1 without one).
    func clampedToPlaybackRange(_ position: Double) -> Double {
        let position = max(0, min(1, position))
        return playbackRange?.clamped(position) ?? position
    }

    /// Where playing from `position` begins. Playback from outside the range,
    /// or from its out point, starts at the in point, so cues jump there.
    private func playbackStartPosition(_ position: Double) -> Double {
        let position = max(0, min(1, position))
        guard let range = playbackRange,
              position < range.start || position >= range.end else { return position }
        return range.start
    }

    /// A paused playhead outside the range moves to its nearest edge. While
    /// playing, forward playback reaches the range or loops at its out point.
    private func movePlayheadIntoPlaybackRange() {
        guard let range = playbackRange, hasSeekableTimeline,
              playbackState != .playing, !isCueHeld else { return }
        let position = normalizedPosition
        let clamped = range.clamped(position)
        guard abs(clamped - position) * durationSeconds > 0.001 else { return }
        seek(toNormalized: clamped)
    }

    var normalizedPosition: Double {
        playbackClock.normalizedPosition(duration: durationSeconds)
    }

    var durationFormatted: String {
        TimeFormatter.format(seconds: durationSeconds)
    }

    /// "[in – out]" times of the playback range, or nil when the whole file plays.
    /// The playback range in seconds; nil while the whole file plays.
    var playbackRangeSeconds: ClosedRange<Double>? {
        guard let range = playbackRange, durationSeconds > 0 else { return nil }
        return (range.start * durationSeconds)...(range.end * durationSeconds)
    }

    var playbackRangeFormatted: String? {
        guard let range = playbackRange, durationSeconds > 0 else { return nil }
        let start = TimeFormatter.format(seconds: range.start * durationSeconds)
        let end = TimeFormatter.format(seconds: range.end * durationSeconds)
        return "[\(start) – \(end)]"
    }

    // MARK: - Effects

    #if VJDECK_TESTING
    /// Chains received, so tests can tell one replacement from several.
    private(set) var fxChainSetCount = 0
    #endif

    /// `next` takes over at a beat (#243). `fxChain` stays the one set until then.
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
        let chain = isFXDisabled ? FXChain() : fxChain
        let active = !chain.steps.isEmpty
        if hasActiveFX != active { hasActiveFX = active }
        let next = isFXDisabled ? nil : next
        drawnFX = FXChainTurn(chain, next: next)
        frameOutput.setFXChain(chain, next: next)
    }

    /// Lets other decks' effects (Displace) read this deck as Deck `number`,
    /// or no longer when nil.
    func setFXSourceNumber(_ number: Int?) {
        frameOutput.setFXSourceNumber(number)
    }
}

// MARK: - VideoPlayerServiceDelegate

extension PlayerViewModel: VideoPlayerServiceDelegate {
    nonisolated func playerDidLoadVideo(_ item: VideoItem, firstFrame: CVPixelBuffer?, saved: SavedMedia?, loadID: Int) {
        // Set before MainActor task so display link can use it immediately
        guard frameOutput.showLoadedMedia(item, firstFrame: firstFrame, loadID: loadID) else { return }
        #if DEBUG
        if firstFrame != nil {
            let source: VideoFrameSource = item.isPDF ? .pdfPage(index: 0, count: item.pdfPageCount)
                : item.isStillImage ? .stillImage : .firstFrameDecode
            updateDebugFrameSource(source, loadID: loadID)
        }
        #endif
        Task { @MainActor [weak self] in
            // Reject stale delegate that was dispatched from a superseded load.
            guard let self, self.acceptsCallback(loadID: loadID) else { return }
            self.playbackClock.jump(to: 0)
            self.videoTitle = self.pendingPlaylistLoad?.displayTitle ?? item.title
            self.loadedPlaylistItemID = self.pendingPlaylistLoad?.itemID
            self.pendingPlaylistLoad = nil
            self.loadedWebSourceURL = self.webSourceURLsByLoadID.removeValue(forKey: loadID)
            self.durationSeconds = item.durationSeconds
            self.mediaHasSound = item.hasSound
            self.isVideoLoaded = true
            self.isOpeningFile = false
            self.isStillImage = item.isStillImage
            self.isPDF = item.isPDF
            self.pdfPageIndex = 0
            self.pdfPageCount = item.pdfPageCount
            self.isPDFPageLoading = false
            self.playbackState = .paused
            self.loadedVideoURL = item.url
            if !item.isStillImage { self.applySettingsToLoadedVideo() }
            if let saved { self.restore(saved) }
            // Last, from the in point just put back. A still image's play would turn it.
            if self.playsOnLoad, self.loadIDToPlay == loadID, !item.isStillImage { self.playInternal() }
        }
    }

    /// Nothing is left to wait for. Not again at the load's end, once the deck was told.
    private func finishAudioProcessing() {
        guard audioProcessing == .processing else { return }
        // Already playing, it needs no word that it can.
        audioProcessing = playbackState == .playing ? .idle : .ready
    }

    /// Puts back what was kept of the file, before anything plays it: it starts at its in point.
    private func restore(_ saved: SavedMedia) {
        savedWaveform = saved.waveform
        restoreMarkers(saved.markers)
        restoreCuePoint(saved.cuePoint)
        // Edited on another deck while the file opened, they are here already.
        if !hotCuesChangedWhileOpening { restoreHotCues(saved.hotCues) }
        restorePlaybackRange(saved.playbackRange)
    }

    nonisolated func playerDidUpdateTime(_ time: CMTime, loadID: Int) {
        guard acceptsCallback(loadID: loadID) else { return }
        // Fallback for video-only (no audio engine)
        guard playerService.audioCurrentTime == nil else { return }
        // The display link keeps ticking while the main thread is busy. One queued
        // update applies the newest time, so a backlog of older times cannot land
        // after a hot cue or seek handled in the meantime.
        videoClockLock.lock()
        latestVideoClockTime = CMTimeGetSeconds(time)
        latestVideoClockLoadID = loadID
        let alreadyQueued = videoClockUpdateQueued
        videoClockUpdateQueued = true
        videoClockLock.unlock()
        guard !alreadyQueued else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.videoClockLock.lock()
            let seconds = self.latestVideoClockTime
            let latestLoadID = self.latestVideoClockLoadID
            self.videoClockUpdateQueued = false
            self.videoClockLock.unlock()
            guard self.acceptsCallback(loadID: latestLoadID) else { return }
            self.playbackClock.advance(to: seconds)
        }
    }

    nonisolated func playerDidChangeState(_ state: PlaybackState, loadID: Int) {
        guard acceptsCallback(loadID: loadID) else { return }
        Task { @MainActor in
            guard self.acceptsCallback(loadID: loadID),
                  self.isVideoLoaded,
                  !self.isStillImage else { return }
            self.playbackState = state
        }
    }

    #if DEBUG
    nonisolated func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, source: VideoFrameSource, loadID: Int) {
        guard frameOutput.storeOutputPixelBuffer(pixelBuffer, at: time, loadID: loadID) else { return }
        updateDebugFrameSource(source, loadID: loadID)
    }
    #else
    nonisolated func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) {
        _ = frameOutput.storeOutputPixelBuffer(pixelBuffer, at: time, loadID: loadID)
    }
    #endif

    /// What may have changed since the load began.
    private func applySettingsToLoadedVideo() {
        let settings = AppSettings.shared.snapshot
        playerService.setNormalize(settings.normalizeAudio)
        playerService.setMasterTempo(settings.masterTempo)
        applySustainedPlaybackRate()
        playerService.setFrameCacheBudget(settings.frameCacheMB)
        playerService.setTimelinePreviewCacheBudget(settings.timelinePreviewCacheMB)
    }

    nonisolated func playerDidPrepareSound(_ audioURL: URL?, hasSound: Bool, loadID: Int) {
        guard acceptsCallback(loadID: loadID) else { return }
        Task { @MainActor [weak self] in
            // Reject stale audio from a superseded/cancelled load.
            guard let self, self.acceptsCallback(loadID: loadID) else { return }
            self.mediaHasSound = hasSound
            if let audioURL {
                self.earlyAudioURL = audioURL
            } else {
                self.fallbackAudioSourceURL = self.loadedVideoURL
            }
        }
    }

    func playerWillStartSound(loadID: Int) {
        guard acceptsCallback(loadID: loadID) else { return }
        applyOutputDevice()
        // The rest of a long file is still being decoded.
        finishAudioProcessing()
    }

    // MARK: - Per-Deck Audio Output

    /// Gives a new audio engine this deck's output, if it changed
    /// during the load, resolved against the monitor's device list so the
    /// main thread makes no UID lookup.
    private func applyOutputDevice() {
        outputController.engineCreated()
    }

    private func saveDeckAudioOutput() {
        // Per-deck output device is session-only, not persisted across app launches.
    }

}
