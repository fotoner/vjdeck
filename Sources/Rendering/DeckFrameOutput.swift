import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import Synchronization

/// What one deck shows, and the drawing of it for its own view and its Syphon output. Master, and
/// decks whose effects read this one, copy its frames from here too.
///
/// The player's callbacks and the display links use it from their threads while `PlayerViewModel`
/// says on the main thread what changed. Each value that changes says which lock guards it, or which
/// thread it stays on. The locks nest in one order only: `renderStateLock` inside `expectedCallbackLock`.
///
/// It knows nothing of the view model, which owns it: it lasts as long as the deck, and its
/// identity is the deck's in `MediaRenderSourceID`.
final class DeckFrameOutput: @unchecked Sendable {
    struct RenderSnapshot {
        let normalizedPosition: Double
        let duration: Double
        let markers: [Double]
        let hotCues: [Double?]
        let cuePoint: Double
        let playbackRange: PlaybackRange?
        /// The deck's sustained playback rate (its fader or Auto Sync, not a
        /// nudge), which the waveform's scale follows.
        let tempo: Double
    }

    private struct RenderState {
        var normalizedPosition: Double = 0
        var duration: Double = 0
        var markers: [Double] = []
        var hotCues: [Double?] = []
        var cuePoint: Double = 0
        var playbackRange: PlaybackRange?
        var tempo: Double = 1
        var loadID: Int?
        var isStillImage = false
        var contentMode: MediaContentMode = .fit
        var stillImageRevision = 0
        var stillImageRotationBaseRadians: Float = 0
        var stillImageRotationStartTime: CFTimeInterval = 0
        var stillImageRotationPeriod: Double = 5
        var stillImageIsRotating = false
        var stillImageZoomScale: Float = 1
        var stillImageIsMirrored = false
        /// The picture and what describes it (from `loadID` on) are the previous file's: another
        /// is being opened, and its first picture replaces both.
        var isHoldingPicture = false

        /// The timeline's part, as for a deck without media. The tempo is the deck's, and stays.
        mutating func clearTimeline() {
            normalizedPosition = 0
            duration = 0
            markers = []
            hotCues = []
            cuePoint = 0.0
            playbackRange = nil
        }

        /// The picture's part, as for a deck without one.
        mutating func clearPicture() {
            let empty = RenderState()
            loadID = empty.loadID
            isStillImage = empty.isStillImage
            contentMode = empty.contentMode
            stillImageRevision = empty.stillImageRevision
            stillImageRotationBaseRadians = empty.stillImageRotationBaseRadians
            stillImageRotationStartTime = empty.stillImageRotationStartTime
            stillImageRotationPeriod = empty.stillImageRotationPeriod
            stillImageIsRotating = empty.stillImageIsRotating
            stillImageZoomScale = empty.stillImageZoomScale
            stillImageIsMirrored = empty.stillImageIsMirrored
            isHoldingPicture = false
        }
    }

    private let playerService: VideoPlayerService
    private let renderer: MetalRenderer?
    private let syphonService: SyphonOutputService?
    private let deckFX: DeckFXOutput?

    /// The load generation the user currently expects. Used to reject stale
    /// delegate callbacks from a cancelled/superseded load across actors and
    /// render threads. Under `expectedCallbackLock`, which an accepted load
    /// holds until its picture is stored.
    private var expectedCallbackLoadID: Int?
    private let expectedCallbackLock = NSLock()

    // Under `renderStateLock`: the picture, and the state describing it and the timeline.

    /// Updated from main/decode callbacks and read from the display-link queue.
    private var renderState = RenderState()
    /// The picture shown, but for queued frames (`copyMediaFrameSnapshot`).
    private var latestPixelBuffer: CVPixelBuffer?
    /// What a view took of playing video for the latest time asked (views draw different times
    /// ahead): a queued frame, which may be ahead of `latestPixelBuffer`, or nil when it took that one.
    private var furthestShown: (queued: CVPixelBuffer?, at: CFTimeInterval) = (nil, 0)
    private let renderStateLock = NSLock()

    // Under `syphonInputLock`: the Syphon input, and the effects a frame is drawn with.

    private var syphonInputClient: SyphonMetalClient?
    private var hasSyphonInput = false
    private var syphonFrameID: UInt64 = 0
    // Published alongside the input under the existing lock. Bypassed decks
    // never acquire the producer lock or even create an FX command buffer.
    private var activeFX: DeckFXOutput?
    /// The lead Master's leading view last drew this deck with, and when
    /// (`noteMasterLead`).
    private var masterLead: (lead: Double, at: CFTimeInterval)?
    private let syphonInputLock = NSLock()

    // Under `browserInputLock`: the web tab routed here.

    private var hasBrowserInput = false
    private var activeBrowserTabID: UUID?
    /// The vsync the views of a routed web tab last asked its frame for: decks
    /// reading this one take the same frame.
    private var browserVsync: CFTimeInterval?
    /// The linked video's clock for the waveform's render thread.
    private var browserClock: WebBrowserDeckClock?
    private let browserInputLock = NSLock()

    /// The size of the last frame sent to the Syphon output, and the background it was cleared to
    /// once the deck had no picture. Display link only.
    private var published: (width: Int, height: Int, clearedTo: OutputBackground?)?

    private let hasTransparentBackground = Atomic<Bool>(false)
    /// What the deck's view and its Syphon output have where the picture has nothing, from any thread.
    var background: OutputBackground { hasTransparentBackground.load(ordering: .relaxed) ? .transparent : .black }

    init(playerService: VideoPlayerService, renderer: MetalRenderer?, syphonService: SyphonOutputService?,
         fxAudio: FXAudioListener) {
        self.playerService = playerService
        self.renderer = renderer
        self.syphonService = syphonService
        deckFX = renderer.map { DeckFXOutput(renderer: $0, audio: fxAudio) }
        deckFX?.frameSource = { [weak self] time in self?.copySourceFrame(at: time) }
    }

    // MARK: - The expected load

    func setExpectedCallbackLoadID(_ loadID: Int?) {
        expectedCallbackLock.lock()
        expectedCallbackLoadID = loadID
        expectedCallbackLock.unlock()
    }

    func acceptsCallback(loadID: Int) -> Bool {
        expectedCallbackLock.lock()
        let accepts = expectedCallbackLoadID == loadID
        expectedCallbackLock.unlock()
        return accepts
    }

    func expectedLoadID() -> Int? {
        expectedCallbackLock.lock()
        let loadID = expectedCallbackLoadID
        expectedCallbackLock.unlock()
        return loadID
    }

    private func withAcceptedCallback(loadID: Int, _ work: () -> Void) -> Bool {
        expectedCallbackLock.lock()
        defer { expectedCallbackLock.unlock() }
        guard expectedCallbackLoadID == loadID else { return false }
        work()
        return true
    }

    // MARK: - The player's pictures

    /// A file opened. Its first picture, nil if there is none yet, and the state describing it
    /// replace the previous file's. False for a load no longer expected.
    func showLoadedMedia(_ item: VideoItem, firstFrame: CVPixelBuffer?, loadID: Int) -> Bool {
        withAcceptedCallback(loadID: loadID, {
            updateRenderState { state in
                state.duration = item.durationSeconds
                state.normalizedPosition = 0
                // The previous file's picture goes together with what
                // describes it, also when this file has none to show yet.
                state.clearPicture()
                state.loadID = loadID
                state.isStillImage = item.isStillImage
                state.contentMode = item.kind.contentMode
                latestPixelBuffer = firstFrame
            }
        })
    }

    func storeOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) -> Bool {
        return withAcceptedCallback(loadID: loadID, {
            // Keep the frame and the state describing it under one lock so a
            // renderer cannot combine values from different media loads.
            renderStateLock.lock()
            defer { renderStateLock.unlock() }
            // Its first picture comes with that state (`showLoadedMedia`).
            guard renderState.loadID == loadID else { return }
            latestPixelBuffer = pixelBuffer
            if renderState.isStillImage {
                renderState.stillImageRevision &+= 1
            }
            if renderState.duration > 0 {
                renderState.normalizedPosition = CMTimeGetSeconds(time) / renderState.duration
            }
        })
    }

    // MARK: - The timeline and the picture's state

    private func updateRenderState(_ update: (inout RenderState) -> Void) {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        update(&renderState)
    }

    func setNormalizedPosition(_ position: Double) {
        updateRenderState { $0.normalizedPosition = position }
    }

    func setDuration(_ duration: Double) {
        updateRenderState { $0.duration = duration }
    }

    func setMarkers(_ markers: [Double]) {
        updateRenderState { $0.markers = markers }
    }

    func setHotCues(_ hotCues: [Double?]) {
        updateRenderState { $0.hotCues = hotCues }
    }

    func setCuePoint(_ seconds: Double) {
        updateRenderState { $0.cuePoint = seconds }
    }

    func setPlaybackRange(_ range: PlaybackRange?) {
        updateRenderState { $0.playbackRange = range }
    }

    func setTempo(_ tempo: Double) {
        updateRenderState { $0.tempo = tempo }
    }

    /// The media the timeline was of is gone; the picture stays.
    func clearTimeline() {
        updateRenderState { $0.clearTimeline() }
    }

    /// The file is gone. `holdsPicture`: another one is being opened, so the picture on screen stays
    /// as it is until that file's first one (`showLoadedMedia`), or until it fails to open
    /// (`clearHeldPicture`). `wasPlaying`: the deck played until now.
    func clearMedia(holdsPicture: Bool, wasPlaying: Bool) {
        updateRenderState { state in
            state.clearTimeline()
            if holdsPicture, latestPixelBuffer != nil {
                // Views draw playing video ahead: going back to the frame
                // presented last would show as a step backwards.
                if wasPlaying, let shown = furthestShown.queued { latestPixelBuffer = shown }
                state.isHoldingPicture = true
            } else {
                latestPixelBuffer = nil
                state.clearPicture()
            }
            furthestShown = (nil, 0)
        }
        if !holdsPicture { renderer?.releaseStillImageResources() }
    }

    /// Whether the load's file has a picture: its own, not one held from the file before.
    func hasPicture(ofLoad loadID: Int) -> Bool {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        return latestPixelBuffer != nil && renderState.loadID == loadID
    }

    /// The file that was to replace the picture did not open.
    func clearHeldPicture() {
        updateRenderState { state in
            guard state.isHoldingPicture else { return }
            latestPixelBuffer = nil
            state.clearPicture()
        }
        renderer?.releaseStillImageResources()
    }

    /// The deck closes: its picture goes, whatever still asks for one.
    func clearPicture() {
        renderStateLock.lock()
        latestPixelBuffer = nil
        furthestShown = (nil, 0)
        renderStateLock.unlock()
        renderer?.releaseStillImageResources()
    }

    func setStillImageRotationPeriod(_ seconds: Double, at now: CFTimeInterval) {
        updateRenderState { state in
            state.stillImageRotationBaseRadians = resolvedStillImageRotation(for: state, at: now)
            state.stillImageRotationStartTime = now
            state.stillImageRotationPeriod = seconds
        }
    }

    func startStillImageRotation(at now: CFTimeInterval) {
        updateRenderState { state in
            state.stillImageRotationStartTime = now
            state.stillImageIsRotating = true
        }
    }

    func pauseStillImageRotation(at now: CFTimeInterval) {
        updateRenderState { state in
            state.stillImageRotationBaseRadians = resolvedStillImageRotation(for: state, at: now)
            state.stillImageRotationStartTime = now
            state.stillImageIsRotating = false
        }
    }

    func setStillImageMirrored(_ mirrored: Bool) {
        updateRenderState { $0.stillImageIsMirrored = mirrored }
    }

    func setStillImageZoomScale(_ scale: Float) {
        updateRenderState { $0.stillImageZoomScale = scale }
    }

    /// Upright, still and at its own size again. A mirrored image stays so.
    func resetStillImage() {
        updateRenderState { state in
            state.stillImageRotationBaseRadians = 0
            state.stillImageRotationStartTime = CACurrentMediaTime()
            state.stillImageIsRotating = false
            state.stillImageZoomScale = 1
        }
    }

    // MARK: - Syphon and Web Browser input

    func connectSyphonInput(_ client: SyphonMetalClient) {
        syphonInputLock.lock()
        syphonInputClient = client
        syphonFrameID &+= 1
        hasSyphonInput = true
        syphonInputLock.unlock()
    }

    func disconnectSyphonInput() {
        syphonInputLock.lock()
        let client = syphonInputClient
        syphonInputClient = nil
        hasSyphonInput = false
        syphonInputLock.unlock()
        client?.stop()
    }

    func connectBrowserInput(tabID: UUID) {
        browserInputLock.lock()
        hasBrowserInput = true
        activeBrowserTabID = tabID
        browserInputLock.unlock()
    }

    func disconnectBrowserInput() {
        browserInputLock.lock()
        hasBrowserInput = false
        activeBrowserTabID = nil
        browserInputLock.unlock()
    }

    /// The clock of the video a routed tab plays, nil without one.
    func setBrowserVideoClock(_ clock: WebBrowserDeckClock?) {
        browserInputLock.lock()
        browserClock = clock
        browserInputLock.unlock()
    }

    // MARK: - Effects

    /// `next` takes over at a beat (#243).
    func setFXChain(_ chain: FXChain, next: FXChainNext?) {
        deckFX?.setChain(chain, next: next)
        syphonInputLock.lock()
        activeFX = FXChainTurn(chain, next: next).isEmpty ? nil : deckFX
        syphonInputLock.unlock()
    }

    /// Lets other decks' effects (Displace) read this deck as Deck `number`,
    /// or no longer when nil.
    func setFXSourceNumber(_ number: Int?) {
        guard let deckFX else { return }
        DeckFXOutput.register(deckFX, as: number)
    }

    /// Effects need no more of a picture than Master shows.
    func setCoverSize(width: Int, height: Int) {
        deckFX?.setCoverSize(width: width, height: height)
    }

    /// Takes effect with the next frame.
    func setBackground(_ background: OutputBackground) {
        hasTransparentBackground.store(background == .transparent, ordering: .relaxed)
        deckFX?.setKeepsSourceAlpha(background == .transparent)
    }

    // MARK: - Reading, from any thread

    func renderSnapshot() -> RenderSnapshot {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        let state = renderState
        return RenderSnapshot(
            normalizedPosition: state.normalizedPosition,
            duration: state.duration,
            markers: state.markers,
            hotCues: state.hotCues,
            cuePoint: state.cuePoint,
            playbackRange: state.playbackRange,
            tempo: state.tempo
        )
    }

    /// The sustained rate alone, for readers on other threads that need nothing else
    /// (`renderSnapshot().tempo`).
    func renderTempo() -> Double {
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        return renderState.tempo
    }

    /// The time of the video a routed tab plays, for the deck waveform's render thread; nil
    /// without one.
    func browserVideoClock() -> WebBrowserDeckClock? {
        browserInputLock.lock()
        defer { browserInputLock.unlock() }
        return browserClock
    }

    /// Atomically captures the current frame and every still-image value needed
    /// to render it. Master Output uses the same snapshot as the deck preview.
    /// `shownAt`: when a display shows this frame (its vsync, or later for a
    /// view drawing for when its frames reach the screen, `PresentationLatency`).
    /// Playing video then shows the frame queued for that time, if one is due,
    /// instead of the one last presented for the deck's display. `vsync`: the
    /// display link's, which paces a web tab's frames (they come as the page
    /// draws them, so none is ahead); nil takes the frame for the vsync its
    /// views asked last, which decks reading this one draw. `ownView`: for the
    /// deck's own view, whose vsync is the display link's. See
    /// `VideoPlayerService.queuedFrame`.
    func copyMediaFrameSnapshot(
        at time: CFTimeInterval = CACurrentMediaTime(),
        vsync: CFTimeInterval? = nil,
        shownAt: CFTimeInterval? = nil,
        ownView: Bool = false
    ) -> MediaFrameSnapshot {
        browserInputLock.lock()
        let isBrowser = hasBrowserInput
        let tabID = activeBrowserTabID
        if isBrowser, let vsync { browserVsync = vsync }
        let pacedVsync = vsync ?? (isBrowser ? browserVsync : nil)
        browserInputLock.unlock()
        if isBrowser {
            return MediaFrameSnapshot(
                pixelBuffer: tabID.flatMap { WebBrowserSharedFrameStore.shared.copyPixelBuffer(for: $0, vsync: pacedVsync) },
                renderState: .identity,
                sourceID: nil
            )
        }

        let queued = shownAt.flatMap { playerService.queuedFrame(for: $0, marksShown: ownView) }
        renderStateLock.lock()
        defer { renderStateLock.unlock() }
        var pixelBuffer = latestPixelBuffer
        // Only a frame of the load on screen, and none of a player being
        // replaced: its last picture stays until the next file's first.
        var shownQueued: CVPixelBuffer?
        if let queued, pixelBuffer != nil, !renderState.isStillImage, !renderState.isHoldingPicture,
           queued.loadID == renderState.loadID {
            pixelBuffer = queued.pixelBuffer
            shownQueued = pixelBuffer
        }
        if let shownAt, shownAt >= furthestShown.at { furthestShown = (shownQueued, shownAt) }
        return MediaFrameSnapshot(
            pixelBuffer: pixelBuffer,
            renderState: MediaRenderState(
                transform: MediaRenderTransform(
                    rotationRadians: resolvedStillImageRotation(for: renderState, at: time),
                    zoomScale: renderState.stillImageZoomScale,
                    isMirroredHorizontally: renderState.stillImageIsMirrored
                ),
                isStillImage: renderState.isStillImage,
                contentMode: renderState.contentMode
            ),
            sourceID: renderState.loadID.map {
                MediaRenderSourceID(
                    owner: ObjectIdentifier(self),
                    loadID: $0,
                    revision: renderState.stillImageRevision
                )
            }
        )
    }

    private func resolvedStillImageRotation(
        for state: RenderState,
        at time: CFTimeInterval
    ) -> Float {
        guard state.stillImageIsRotating, state.stillImageRotationPeriod > 0 else {
            return state.stillImageRotationBaseRadians
        }
        let elapsed = max(0, time - state.stillImageRotationStartTime)
        let fractionalTurns = (elapsed / state.stillImageRotationPeriod)
            .truncatingRemainder(dividingBy: 1)
        let delta = Float(fractionalTurns * (2 * Double.pi))
        return (state.stillImageRotationBaseRadians - delta)
            .truncatingRemainder(dividingBy: 2 * .pi)
    }

    /// The deck's frame for other decks' effects, which draw it with this
    /// deck's chain, or plain when it has none. `time` is the effects' time:
    /// when the reading view's frame is shown. A web tab gives the frame its
    /// own views show, so the chain draws it once.
    func copySourceFrame(at time: CFTimeInterval) -> MediaFrameSnapshot? {
        guard let deckFX else { return nil }
        return copyDeckFrame(vsync: nil, shownAt: time, presentationTime: time, ownView: false, output: deckFX)
    }

    /// Master's leading view draws this deck at `time` with `lead`
    /// (`PresentationLatency`). While Master draws its effects, the deck's own
    /// view draws them with the same lead: see `ownViewLead`.
    func noteMasterLead(_ lead: Double, at time: CFTimeInterval) {
        syphonInputLock.lock()
        masterLead = (lead, time)
        syphonInputLock.unlock()
    }

    /// Master stops counting as drawing the deck this long after it last did.
    private static let masterLeadExpiry: CFTimeInterval = 0.1

    /// The lead the deck's own view draws with at `now`, given its own
    /// `measured` one. Effects shared with Master draw once per frame, and
    /// those that keep earlier frames step in playback order, only for views
    /// drawing the same time: while Master draws the deck's effects, its own
    /// view takes Master's lead and shows what Master shows, as much later as
    /// its screen is. A chain that moves with the beat draws for each view's own
    /// time instead (`FXChain.drawsForEachView`): a refresh late shows beside
    /// the BPM Clock.
    func ownViewLead(_ measured: Double, at now: CFTimeInterval) -> Double {
        syphonInputLock.lock()
        defer { syphonInputLock.unlock() }
        // Master leaves a deck past a fader's end undrawn.
        guard let output = activeFX, !output.drawsForEachView, output.drawnByMaster(since: now - Self.masterLeadExpiry),
              let master = masterLead, now - master.at < Self.masterLeadExpiry else { return measured }
        return master.lead
    }

    /// Syphon may recycle a live texture or return a different wrapper for
    /// the same surface. Sample hasNewFrame and consume the frame atomically
    /// for all display links, and for decks that read this one, so the cache
    /// key follows the server's updates.
    /// Playing video shows the frame due when the view asking shows it, at
    /// `targetTimestamp`, its vsync, plus `lead`: the view draws for when its
    /// frame reaches the screen (`PresentationLatency`). The views: the deck's
    /// own, the Master views, or a deck reading this one. See
    /// `copyMediaFrameSnapshot(at:vsync:shownAt:)`.
    func copyDeckFrame(at targetTimestamp: CFTimeInterval, lead: Double = 0,
                                   presentationTime: CFTimeInterval) -> MediaFrameSnapshot {
        copyDeckFrame(vsync: targetTimestamp, shownAt: targetTimestamp + lead, presentationTime: presentationTime,
                      ownView: false, output: nil)
    }

    /// `ownView`: for the deck's own view. `output` replaces the active chain's.
    private func copyDeckFrame(vsync: CFTimeInterval?, shownAt: CFTimeInterval,
                                           presentationTime: CFTimeInterval,
                                           ownView: Bool, output reader: DeckFXOutput?) -> MediaFrameSnapshot {
        syphonInputLock.lock()
        let output = reader ?? activeFX
        if hasSyphonInput, let client = syphonInputClient {
            if client.hasNewFrame { syphonFrameID &+= 1 }
            let frame = MediaFrameSnapshot(
                pixelBuffer: nil, renderState: .identity, sourceID: nil,
                syphonTexture: client.newFrameImage(), syphonFrameID: syphonFrameID, fxOutput: output
            )
            syphonInputLock.unlock()
            return frame
        }
        syphonInputLock.unlock()

        // Every view, the deck's own included, takes the frame due when it
        // shows, so later vsyncs bring frames no older. The deck's display
        // link fires for the same vsync as its view and may not have
        // presented that frame yet when the view draws, nor reached one
        // drawn further ahead. Between taking the frame from the queue and
        // presenting it, a view still gets the previous one. For an FX deck
        // `DeckFXOutput` shares one result per frame between views, the
        // effects' time being when it shows; for effects that keep earlier
        // frames it draws only for the latest time asked, in playback order.
        var frame = copyMediaFrameSnapshot(at: output == nil ? presentationTime : shownAt,
                                           vsync: vsync, shownAt: shownAt, ownView: ownView)
        frame.fxOutput = output
        return frame
    }

    /// True when the preview layer has dynamic content worth presenting every
    /// frame. Used by the display link to avoid repeated empty clear presents.
    var hasPreviewContent: Bool {
        syphonInputLock.lock()
        let hasSyphon = hasSyphonInput
        let drawsAlone = activeFX?.drawsAlone == true
        syphonInputLock.unlock()
        if hasSyphon || drawsAlone { return true }

        browserInputLock.lock()
        let hasBrowser = hasBrowserInput
        browserInputLock.unlock()
        if hasBrowser { return true }

        renderStateLock.lock()
        let hasPixelBuffer = latestPixelBuffer != nil
        renderStateLock.unlock()
        return hasPixelBuffer
    }

    // MARK: - Drawing the deck's view and its Syphon output

    /// Decks this one reads may be drawn for their other readers even when
    /// this one draws nothing, which leaves the buffer enqueued to commit.
    private static func encodeFX(_ frame: MediaFrameSnapshot, at time: CFTimeInterval,
                                             into buffer: MTLCommandBuffer) -> DeckFXOutput.Result? {
        let result = DeckFXOutput.encode(frame, at: time, into: buffer).0
        if result == nil && buffer.status == .enqueued { buffer.commit() }
        return result
    }

    /// `latency`: the view's, to draw for when the frame reaches the screen
    /// (`PresentationLatency`). The deck's Syphon output, published from
    /// here, follows it too: the receiving app's screen adds its own delay.
    /// It goes on without the window while the layer has no drawable
    /// (`drawables`, the view's). Returns whether the window got a frame.
    @discardableResult
    func renderToLayer(_ layer: CAMetalLayer, targetTimestamp: CFTimeInterval,
                                   drawables: DrawableSource = DrawableSource(),
                                   latency: PresentationLatency? = nil, stats: FrameStats? = nil) -> Bool {
        // Publish only while something receives this deck's Syphon output.
        // Without a receiver, the copy and (for YUV) the full-size BGRA
        // frame it needs are wasted work.
        let syphonService = self.syphonService
        let syphon = syphonService?.hasClients == true ? syphonService : nil
        deckFX?.setKeepsSourceSize(syphon != nil)

        let now = CACurrentMediaTime()
        let shownAt = targetTimestamp + ownViewLead(latency?.lead(at: targetTimestamp) ?? 0, at: now)
        let frame = copyDeckFrame(vsync: targetTimestamp, shownAt: shownAt, presentationTime: now,
                                  ownView: true, output: nil)
        stats?.source(frame.pixelBuffer)
        guard let renderer else { return false }
        if !frame.renderState.isStillImage && frame.syphonTexture == nil {
            renderer.releaseStillImageResources()
        }
        let background = self.background
        if frame.syphonTexture == nil || background == .transparent || syphon == nil { renderer.releaseOpaqueCopy() }
        let size = layer.drawableSize
        guard size.width > 0, size.height > 0 else { return false }
        let drawable = drawables.next(from: layer, publishing: syphon != nil)
        if let drawable {
            stats?.present(drawable)
            latency?.track(drawable, target: targetTimestamp)
        } else {
            guard syphon != nil, drawables.takesWindowlessFrame else { return false }
        }
        let inWindow = drawable != nil
        func publish(_ texture: MTLTexture, on commandBuffer: MTLCommandBuffer) {
            guard let syphon else { return }
            syphon.publishFrame(texture: texture, on: background, commandBuffer: commandBuffer)
            published = (texture.width, texture.height, nil)
        }
        func commit(_ commandBuffer: MTLCommandBuffer) {
            if inWindow {
                stats?.commit(commandBuffer)
            } else {
                drawables.trackWindowlessFrame(commandBuffer)
            }
            commandBuffer.commit()
        }

        if frame.fxOutput != nil, let buffer = renderer.commandQueue.makeCommandBuffer(),
           let result = Self.encodeFX(frame, at: shownAt, into: buffer) {
            // Process the upright source before presentation. Fill stills can
            // then crop to each viewport without baking in the preview aspect.
            defer { commit(buffer) }
            if frame.renderState.isStillImage, let id = frame.sourceID(for: result),
               let (_, canvas) = renderer.renderStillImageAndGetTexture(
                   texture: result.texture, toDrawable: drawable, viewSize: size,
                   transform: frame.renderState.transform, sourceID: id,
                   contentMode: frame.renderState.contentMode, background: background, into: buffer
               ) {
                publish(canvas, on: buffer)
            } else {
                _ = renderer.renderAndGetCommandBuffer(
                    texture: result.texture, toDrawable: drawable, viewSize: size, background: background, into: buffer
                )
                publish(result.texture, on: buffer)
            }
            return inWindow
        }

        if let texture = frame.syphonTexture {
            if let cb = renderer.renderAndGetCommandBuffer(texture: texture, toDrawable: drawable, viewSize: size,
                                                           flipped: true, background: background) {
                if background == .transparent {
                    // Already the way up Syphon wants: it only copies it.
                    syphon?.publishFrame(texture: texture, commandBuffer: cb)
                    if syphon != nil { published = (texture.width, texture.height, nil) }
                } else if syphon != nil, let copy = renderer.makeOpaqueCopy(ofSyphonFrame: texture, into: cb) {
                    publish(copy, on: cb)
                }
                commit(cb)
            }
            return inWindow
        }

        guard let pixelBuffer = frame.pixelBuffer else {
            // Whoever receives the output keeps its last frame: clear it once, also for one that
            // connects later, and again on another background. The same size keeps Syphon's surface.
            if let last = published, last.clearedTo != background, let syphonService,
               let buffer = renderer.commandQueue.makeCommandBuffer(),
               let clear = renderer.makeClearTexture(width: last.width, height: last.height, into: buffer) {
                syphonService.publishFrame(texture: clear, on: background, commandBuffer: buffer)
                buffer.commit()
                published?.clearedTo = background
            }
            if let drawable { renderer.clearDrawable(drawable, background: background) }
            return inWindow
        }

        // YUV path (VideoToolbox HW decoded). Syphon needs the frame as
        // full-size BGRA; the preview alone can draw the YUV planes directly.
        if YUVPlanes.canHold(pixelBuffer) {
            guard syphon != nil else {
                if let drawable, let planes = renderer.yuvPlanes(from: pixelBuffer),
                   let commandBuffer = renderer.renderYUV(planes: planes, toDrawable: drawable, viewSize: size,
                                                          background: background) {
                    commit(commandBuffer)
                }
                return inWindow
            }
            if let (commandBuffer, bgraTexture) = renderer.renderYUVAndGetTexture(
                from: pixelBuffer, toDrawable: drawable, viewSize: size, background: background
            ) {
                publish(bgraTexture, on: commandBuffer)
                commit(commandBuffer)
            }
            return inWindow
        }

        // BGRA path (AVPlayer, swscale). The fourth byte of a picture without alpha may be anything.
        guard let texture = frame.carriesAlpha ? renderer.texture(from: pixelBuffer)
            : renderer.opaqueTexture(from: pixelBuffer) else { return inWindow }

        let mediaRenderState = frame.renderState
        if mediaRenderState.isStillImage,
           let sourceID = frame.sourceID,
           let (commandBuffer, transformedTexture) = renderer.renderStillImageAndGetTexture(
               texture: texture,
               toDrawable: drawable,
               viewSize: size,
               transform: mediaRenderState.transform,
               sourceID: sourceID,
               contentMode: mediaRenderState.contentMode,
               background: background
           ) {
            publish(transformedTexture, on: commandBuffer)
            commit(commandBuffer)
            return inWindow
        }

        if let commandBuffer = renderer.renderAndGetCommandBuffer(texture: texture, toDrawable: drawable, viewSize: size,
                                                                  background: background) {
            publish(texture, on: commandBuffer)
            commit(commandBuffer)
        } else if let drawable {
            renderer.render(texture: texture, toDrawable: drawable, viewSize: size, background: background)
        }
        return inWindow
    }
}
