import Foundation

/// Whether an agent may put media on a deck now. A person can load over anything, but an agent only
/// prepares a deck nobody in the audience can see, playing or not: an empty deck on air would show
/// the new media's first frame. Pure rules over a snapshot, so they can be tested without windows.
enum DeckLoadGuard {
    struct Blocker: Equatable {
        let code: String
        let message: String
    }

    struct Deck {
        var number: Int
        var hasSyphonClients = false
        var isPlaying = false
        /// Media is loading, downloading, or waiting for the long-video confirmation.
        var isChangingMedia = false
        var isLocked = false
        var hasLiveInput = false
        /// The Cue List put its file there for a cue still to come.
        var hasCueFile = false
    }

    struct Master {
        /// Its window was opened and not closed. A hidden or minimized window still feeds Syphon.
        var isOn = false
        var opacity: Float = 1
        /// Once an On/Off press that waits for a beat has come.
        var nextOpacity: Float?
        var deckA: Int?
        var deckB: Int?
        var crossfade: Float = 0.5
        /// Where a fade on its way takes the fader, and one that waits for a beat.
        var fadeTargets: [Float] = []
        var layerStack = MasterLayerStack()
        /// The layers once those that wait for a beat have changed.
        var nextLayerStack: MasterLayerStack?
        /// Decks whose effects can leave gaps in their picture, which show the other side of the A/B
        /// fader even at its end.
        var transparentDecks: Set<Int> = []

        /// Every way Master will be once its fades and what waits have come.
        fileprivate var coming: [Master] {
            [layerStack, nextLayerStack].compactMap { $0 }.flatMap { stack in
                ([crossfade] + fadeTargets).map { fader in
                    var next = self
                    next.opacity = max(opacity, nextOpacity ?? 0)
                    next.layerStack = stack
                    next.crossfade = fader
                    return next
                }
            }
        }
    }

    /// An effect chain that shows other decks inside its own picture.
    struct Reader {
        /// Nil for Master's chain.
        var deck: Int?
        var name: String
        /// `FXChain.sourceDecks`: deck n is `1 << n`.
        var sourceDecks: UInt64
    }

    static func blockers(for deck: Deck, master: Master, readers: [Reader], openDecks: Set<Int>) -> [Blocker] {
        var found: [Blocker] = []
        if deck.hasSyphonClients {
            found.append(Blocker(code: "on_air_syphon", message: "Another app is receiving this deck's Syphon output."))
        }
        // A deck reading itself reads its own input, so it shows nobody else's picture.
        let reading = readers.filter { reader in
            reader.deck != deck.number && deck.number < 64 && reader.sourceDecks & (1 << UInt64(deck.number)) != 0
        }
        if !reading.isEmpty {
            found.append(Blocker(code: "on_air_effect",
                                 message: "Effects on \(reading.map(\.name).joined(separator: ", ")) show this deck."))
        }
        if let onMaster = masterBlocker(for: deck.number, master: master, openDecks: openDecks) {
            found.append(onMaster)
        }
        if deck.isPlaying { found.append(Blocker(code: "playing", message: "The deck is playing.")) }
        if deck.isChangingMedia {
            found.append(Blocker(code: "changing_media",
                                 message: "The deck is loading or downloading media, or waits for a confirmation."))
        }
        if deck.isLocked { found.append(Blocker(code: "locked", message: "The deck's media is locked.")) }
        if deck.hasLiveInput {
            found.append(Blocker(code: "live_input", message: "The deck shows a Syphon or Web Browser input."))
        }
        if deck.hasCueFile {
            found.append(Blocker(code: "cue_file", message: "The deck's file is there for a cue still to come."))
        }
        return found
    }

    /// How much of each deck Master Output shows, 0 to 1; empty while Master is off.
    static func masterShares(_ master: Master, openDecks: Set<Int>) -> [Int: Double] {
        guard master.isOn, master.opacity > 0 else { return [:] }
        return BeatClockSourceRules.visibility(
            layersEnabled: master.layerStack.isEnabled, stack: master.layerStack,
            deckA: master.deckA, deckB: master.deckB, crossfade: Double(master.crossfade), openDecks: openDecks
        ).mapValues(\.weight)
    }

    private static func masterBlocker(for number: Int, master: Master, openDecks: Set<Int>) -> Blocker? {
        if masterShares(master, openDecks: openDecks)[number, default: 0] > 0 {
            return Blocker(code: "on_air_master", message: "Master Output shows this deck.")
        }
        if showsThroughOtherSide(number, master: master) {
            return Blocker(code: "on_air_master",
                           message: "Master Output shows this deck through the other side's transparent effect.")
        }
        if master.coming.contains(where: {
            masterShares($0, openDecks: openDecks)[number, default: 0] > 0 || showsThroughOtherSide(number, master: $0)
        }) {
            return Blocker(code: "on_air_master", message: "Master Output is about to show this deck.")
        }
        return nil
    }

    private static func showsThroughOtherSide(_ number: Int, master: Master) -> Bool {
        guard master.isOn, master.opacity > 0,
              !master.layerStack.isEnabled || master.layerStack.isABMixerEffectivelyVisible else { return false }
        return [(master.deckA, master.deckB), (master.deckB, master.deckA)]
            .filter { $0.0 == number }.compactMap(\.1).contains(where: master.transparentDecks.contains)
    }
}
