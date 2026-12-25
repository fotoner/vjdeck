import XCTest

/// Which decks an agent may load. `Master` here is on, at full opacity, with deck 1 on A and deck 2
/// on B, unless a test says otherwise.
final class DeckLoadGuardTests: XCTestCase {
    private func master(crossfade: Float = 0, _ change: (inout DeckLoadGuard.Master) -> Void = { _ in })
        -> DeckLoadGuard.Master {
        var master = DeckLoadGuard.Master(isOn: true, deckA: 1, deckB: 2, crossfade: crossfade)
        change(&master)
        return master
    }

    private func codes(_ number: Int, _ master: DeckLoadGuard.Master, readers: [DeckLoadGuard.Reader] = [],
                       _ change: (inout DeckLoadGuard.Deck) -> Void = { _ in }) -> [String] {
        var deck = DeckLoadGuard.Deck(number: number)
        change(&deck)
        return DeckLoadGuard.blockers(for: deck, master: master, readers: readers, openDecks: [1, 2, 3]).map(\.code)
    }

    private func stack(abMix: Bool, layers: [Int: Bool]) -> MasterLayerStack {
        MasterLayerStack(isEnabled: true, nodes: [
            .abMixer(MasterABLayer(enabled: abMix)),
        ] + layers.sorted { $0.key < $1.key }.map { deck, enabled in
            .regular(MasterRegularLayer(name: "Deck \(deck)", source: .deck(deck), enabled: enabled))
        })
    }

    func testOnlyTheSideAtTheFadersFarEndIsFree() {
        XCTAssertEqual(codes(1, master(crossfade: 0)), ["on_air_master"], "empty or not, A is on air")
        XCTAssertEqual(codes(2, master(crossfade: 0)), [])
        XCTAssertEqual(codes(2, master(crossfade: 0.001)), ["on_air_master"])
        XCTAssertEqual(codes(1, master(crossfade: 1)), [])
        XCTAssertEqual(codes(3, master(crossfade: 0.5)), [], "a deck on neither side")
        XCTAssertEqual(codes(1, master(crossfade: 1) { $0.deckB = 1 }), ["on_air_master"], "a deck on both sides")
    }

    func testMasterOffOrAtZeroOpacityShowsNoDeck() {
        XCTAssertEqual(codes(1, master { $0.isOn = false }), [])
        XCTAssertEqual(codes(1, master { $0.opacity = 0 }), [])
        XCTAssertEqual(codes(1, master { $0.opacity = 0.01 }), ["on_air_master"])
    }

    func testATransparentEffectShowsTheOtherSidePastTheFadersEnd() {
        XCTAssertEqual(codes(2, master { $0.transparentDecks = [1] }), ["on_air_master"])
        XCTAssertEqual(codes(2, master { $0.transparentDecks = [2] }), [], "its own effect shows nothing under it")
        XCTAssertEqual(codes(3, master { $0.transparentDecks = [1] }), [])
        XCTAssertEqual(codes(2, master {
            $0.transparentDecks = [1]
            $0.layerStack = self.stack(abMix: false, layers: [:])
        }), [])
    }

    func testADeckAboutToBeShownIsNotFree() {
        XCTAssertEqual(codes(2, master { $0.fadeTargets = [1] }), ["on_air_master"], "a fade to B")
        XCTAssertEqual(codes(2, master { $0.fadeTargets = [0] }), [])
        XCTAssertEqual(codes(3, master { $0.fadeTargets = [1] }), [])
        XCTAssertEqual(codes(1, master { $0.opacity = 0; $0.nextOpacity = 1 }), ["on_air_master"], "On waits")
        XCTAssertEqual(codes(2, master { $0.opacity = 0; $0.nextOpacity = 1 }), [])
        XCTAssertEqual(codes(1, master { $0.nextOpacity = 0 }), ["on_air_master"], "Off waits: it still shows")
        XCTAssertEqual(codes(2, master {
            $0.layerStack = self.stack(abMix: true, layers: [2: false])
            $0.nextLayerStack = self.stack(abMix: true, layers: [2: true])
        }), ["on_air_master"], "its layer waits to show")
        XCTAssertEqual(codes(2, master { $0.isOn = false; $0.fadeTargets = [1] }), [])
        XCTAssertEqual(DeckLoadGuard.masterShares(master { $0.fadeTargets = [1] }, openDecks: [1, 2]), [1: 1, 2: 0],
                       "the shares are what shows now")
    }

    func testLayersModeFollowsTheLayersThatShow() {
        XCTAssertEqual(codes(2, master { $0.layerStack = self.stack(abMix: false, layers: [2: true]) }),
                       ["on_air_master"], "past the fader, but its own layer is on")
        XCTAssertEqual(codes(2, master(crossfade: 0.5) { $0.layerStack = self.stack(abMix: false, layers: [2: false]) }),
                       [], "on B, but neither the A-B mix nor its layer shows")
        XCTAssertEqual(codes(2, master(crossfade: 0.5) { $0.layerStack = self.stack(abMix: true, layers: [:]) }),
                       ["on_air_master"])
        var off = stack(abMix: true, layers: [3: true])
        off.isEnabled = false
        XCTAssertEqual(codes(3, master { $0.layerStack = off }), [], "layers kept while Layers is off show nothing")
    }

    func testADeckAnotherPictureShowsIsNotFree() {
        let reads2 = UInt64(1 << 2)
        XCTAssertEqual(codes(2, master(), readers: [.init(deck: 1, name: "Deck 1", sourceDecks: reads2)]),
                       ["on_air_effect"])
        XCTAssertEqual(codes(2, master(), readers: [.init(deck: nil, name: "Master", sourceDecks: reads2)]),
                       ["on_air_effect"])
        XCTAssertEqual(codes(2, master(), readers: [.init(deck: 2, name: "Deck 2", sourceDecks: reads2)]), [],
                       "reading itself shows it to nobody")
        XCTAssertEqual(codes(3, master(), readers: [.init(deck: 1, name: "Deck 1", sourceDecks: reads2)]), [])
        XCTAssertEqual(codes(2, master()) { $0.hasSyphonClients = true }, ["on_air_syphon"])
    }

    func testADeckSomeoneIsUsingIsNotFree() {
        XCTAssertEqual(codes(2, master()) { $0.isPlaying = true }, ["playing"])
        XCTAssertEqual(codes(2, master()) { $0.isChangingMedia = true }, ["changing_media"])
        XCTAssertEqual(codes(2, master()) { $0.isLocked = true }, ["locked"])
        XCTAssertEqual(codes(2, master()) { $0.hasLiveInput = true }, ["live_input"])
        XCTAssertEqual(codes(2, master()) { $0.hasCueFile = true }, ["cue_file"])
        XCTAssertEqual(codes(1, master()) { $0.isPlaying = true }, ["on_air_master", "playing"])
    }
}
