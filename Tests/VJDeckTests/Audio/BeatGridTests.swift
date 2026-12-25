import CryptoKit
import XCTest

/// A drum loop: a kick on every beat, a snare on two and four, hats on the eighths (44.1 kHz).
func drumLoop(bpm: Double, seconds: Double, offset: Double = 0.2) -> [Float] {
    let rate = WaveformDetail.sampleRate
    var out = [Float](repeating: 0, count: Int(seconds * rate))
    var seed: UInt32 = 1
    func noise() -> Float {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Float(seed >> 8) / Float(1 << 23) - 1
    }
    func add(at start: Int, length: Double, _ sample: (Double) -> Float) {
        for k in 0..<Int(length * rate) where start + k < out.count {
            out[start + k] += sample(Double(k) / rate)
        }
    }
    let beat = 60 / bpm
    var time = offset
    var index = 0
    while time < seconds {
        let start = Int(time * rate)
        add(at: start, length: 0.18) { t in Float(0.9 * exp(-t * 18) * sin(2 * .pi * (50 + 90 * exp(-t * 30)) * t)) }
        if index % 2 == 1 {
            add(at: start, length: 0.12) { t in Float(0.35 * exp(-t * 25)) * noise() }
        }
        for half in 0..<2 {
            add(at: start + Int(Double(half) * beat / 2 * rate), length: 0.03) { t in Float(0.12 * exp(-t * 120)) * noise() }
        }
        time += beat
        index += 1
    }
    return out
}

private func sine(seconds: Double, amplitude: Float = 0.5) -> [Float] {
    (0..<Int(seconds * WaveformDetail.sampleRate)).map {
        amplitude * Float(sin(2 * Double.pi * 440 * Double($0) / WaveformDetail.sampleRate))
    }
}

/// Returns `analysis` and counts the calls; fails the test when called with `forbidden`.
final class FakeBeatAnalyzer: BeatAnalyzing, @unchecked Sendable {
    let name = "Fake"
    private let lock = NSLock()
    private var analysis: BeatAnalysis?
    private var count = 0

    init(_ analysis: BeatAnalysis?) {
        self.analysis = analysis
    }

    var calls: Int { lock.withLock { count } }

    func analyze(_ audio: AnalysisAudio) async throws -> BeatAnalysis {
        let analysis = lock.withLock { () -> BeatAnalysis? in
            count += 1
            return self.analysis
        }
        guard let analysis else { throw CancellationError() }
        return analysis
    }

    static func steady(bpm: Double, seconds: Double) -> FakeBeatAnalyzer {
        let beats = Array(stride(from: 0.2, to: seconds, by: 60 / bpm))
        return FakeBeatAnalyzer(BeatAnalysis(bpm: bpm, beats: beats,
                                             bars: stride(from: 0, to: beats.count, by: 4).map { beats[$0] }))
    }
}

/// Holds each analysis until `open()`, so a test can act while it runs; cancelling ends it.
final class GatedBeatAnalyzer: BeatAnalyzing, @unchecked Sendable {
    let name = "Gated"
    private let lock = NSLock()
    private let analysis: BeatAnalysis
    private var isOpen = false
    private var count = 0

    init(bpm: Double, seconds: Double) {
        let beats = Array(stride(from: 0.2, to: seconds, by: 60 / bpm))
        analysis = BeatAnalysis(bpm: bpm, beats: beats, bars: stride(from: 0, to: beats.count, by: 4).map { beats[$0] })
    }

    var calls: Int { lock.withLock { count } }

    func open() { lock.withLock { isOpen = true } }

    func analyze(_ audio: AnalysisAudio) async throws -> BeatAnalysis {
        lock.withLock { count += 1 }
        while !lock.withLock({ isOpen }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return analysis
    }
}

final class BeatGridTests: XCTestCase {
    func testBarsMarkTheirBeatsAndTheIntervalsAreTheUsualGaps() throws {
        var beats = Array(stride(from: 0.0, to: 8, by: 0.5))
        beats[5] += 0.02
        let bars = [0.0, 2.003, 4.0, 6.0]
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: beats.shuffled(), bars: bars))

        XCTAssertEqual(grid.times.count, 16, "bars on beats add no lines")
        XCTAssertEqual(grid.times, grid.times.sorted())
        XCTAssertEqual(grid.startsBar.enumerated().filter(\.element).map(\.offset), [0, 4, 8, 12])
        XCTAssertEqual(grid.beatInterval, 0.5, accuracy: 1e-9)
        XCTAssertEqual(grid.barInterval, 2, accuracy: 0.01)
    }

    func testABarOffEveryBeatIsALineOfItsOwn() throws {
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: [0, 1.25]))
        XCTAssertEqual(grid.times, [0, 0.5, 1, 1.25, 1.5])
        XCTAssertEqual(grid.startsBar, [true, false, false, true, false])
    }

    func testNoTempoOrTooFewBeatsIsNoGrid() {
        XCTAssertNil(BeatGrid(bpm: 120, beats: [1], bars: []))
        XCTAssertNil(BeatGrid(bpm: 120, beats: [1, .nan, .infinity, 1.0001], bars: []), "repeats and non-finite times drop")
        XCTAssertNil(BeatGrid(bpm: 0, beats: [0, 0.5, 1], bars: []))
        XCTAssertNil(BeatGrid(bpm: .nan, beats: [0, 0.5, 1], bars: []))
        XCTAssertNil(BeatGrid(BeatGridRecord.noRhythm(analyzer: "Fake", system: "")))
        XCTAssertNotNil(BeatGrid(bpm: 120, beats: [0, 0.5], bars: []))
    }

    func testCloseLinesAreLeftOutAndFadeInAsTheyMoveApart() throws {
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: Array(stride(from: 0.0, to: 8, by: 0.5)),
                                          bars: [0, 2, 4, 6]))
        func visibility(beatSpacing points: Double) -> (beats: Double, bars: Double) {
            grid.visibility(secondsPerPoint: 0.5 / points, minimumSpacing: 6)
        }
        XCTAssertEqual(visibility(beatSpacing: 20).beats, 1)
        XCTAssertEqual(visibility(beatSpacing: 9).beats, 1, accuracy: 1e-9)
        XCTAssertEqual(visibility(beatSpacing: 7.5).beats, 0.5, accuracy: 1e-9)
        XCTAssertEqual(visibility(beatSpacing: 6).beats, 0, accuracy: 1e-9)
        XCTAssertEqual(visibility(beatSpacing: 4).beats, 0)
        XCTAssertEqual(visibility(beatSpacing: 4).bars, 1, "bars are four beats apart")
        XCTAssertEqual(visibility(beatSpacing: 1).bars, 0)

        let noBars = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1], bars: []))
        XCTAssertEqual(noBars.visibility(secondsPerPoint: 0.01, minimumSpacing: 6).bars, 0)
    }

    func testFirstIndexFindsTheFirstLineOnScreen() throws {
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: []))
        XCTAssertEqual(grid.firstIndex(atOrAfter: -1), 0)
        XCTAssertEqual(grid.firstIndex(atOrAfter: 0.5), 1)
        XCTAssertEqual(grid.firstIndex(atOrAfter: 0.6), 2)
        XCTAssertEqual(grid.firstIndex(atOrAfter: 9), 4)
    }

    func testALoneBarDrawsAsAPlainBeat() throws {
        // With one bar there is no bar spacing to fade by, so it would never show.
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: [0.5]))
        XCTAssertEqual(grid.times, [0, 0.5, 1, 1.5])
        XCTAssertFalse(grid.startsBar.contains(true))
        XCTAssertEqual(grid.barInterval, 0)
        XCTAssertGreaterThan(grid.visibility(secondsPerPoint: 0.001, minimumSpacing: 6).beats, 0)
    }
}

final class BeatTemposTests: XCTestCase {
    /// Beats at each part's BPM in turn, from 0; times in steps of `step` seconds, as the analysis
    /// gives them.
    static func beats(_ parts: [(bpm: Double, count: Int)], step: Double = 0) -> [Double] {
        var time = 0.0
        var beats = [0.0]
        for part in parts {
            for _ in 0..<part.count {
                time += 60 / part.bpm
                beats.append(step > 0 ? (time / step).rounded() * step : time)
            }
        }
        return beats
    }

    func testASteadyTrackIsOneSectionAtTheAnalysissBPM() {
        for step in [0, 0.01, 0.02] {
            let tempos = BeatTempos(beats: Self.beats([(115, 600)], step: step), bpm: 115)
            XCTAssertEqual(tempos, BeatTempos(bpm: 115), "in steps of \(step) s")
        }
    }

    func testEachPartHasItsOwnBPMFromTheBeatItStartsOn() {
        let parts: [(bpm: Double, count: Int)] = [(120, 64), (105, 64), (170, 128), (85, 32), (128, 64)]
        for step in [0, 0.02] {
            let beats = Self.beats(parts, step: step)
            let tempos = BeatTempos(beats: beats, bpm: 120)
            XCTAssertEqual(tempos.bpms.count, parts.count, "\(tempos)")
            var first = 0
            for (index, part) in parts.enumerated() where index < tempos.bpms.count {
                XCTAssertEqual(tempos.bpms[index], part.bpm, accuracy: 0.2)
                // Right on the beat, or on the one beside it where its rounded time fits both.
                XCTAssertEqual(tempos.starts[index], beats[first], accuracy: step == 0 ? 1e-9 : 60 / part.bpm * 1.1)
                XCTAssertEqual(tempos.bpm(at: beats[first + part.count / 2]), part.bpm, accuracy: 0.2)
                first += part.count
            }
            XCTAssertEqual(tempos.bpm(at: -5), 120, accuracy: 0.2, "before the first beat")
            XCTAssertEqual(tempos.bpm(at: 1e4), 128, accuracy: 0.2, "after the last")
        }
    }

    func testATempoThatSlidesIsFollowedInSteps() {
        let sliding = (0..<120).map { (bpm: 120 - Double($0) / 3, count: 1) }
        let beats = Self.beats(sliding, step: 0.01)
        let tempos = BeatTempos(beats: beats, bpm: 100)
        for index in sliding.indices {
            let place = (beats[index] + beats[index + 1]) / 2
            XCTAssertEqual(tempos.bpm(at: place), sliding[index].bpm, accuracy: 4, "at beat \(index)")
        }
    }

    func testTheTempoBeforeABreakGoesOnThroughIt() {
        let before = Self.beats([(120, 16)])
        let after = Self.beats([(120, 16)]).map { $0 + 20 }
        XCTAssertEqual(BeatTempos(beats: before + after, bpm: 120), BeatTempos(bpm: 120))
        let faster = Self.beats([(140, 16)]).map { $0 + 20 }
        let tempos = BeatTempos(beats: before + faster, bpm: 120)
        XCTAssertEqual(tempos.bpm(at: 19.9), 120)
        XCTAssertEqual(tempos.bpm(at: 20), 140, accuracy: 1e-6)
    }

    func testALongMixIsReadToTheEnd() {
        // Two hours, far more beats than are looked back at.
        let beats = Self.beats([(128, 8000), (126, 7000)], step: 0.01)
        let tempos = BeatTempos(beats: beats, bpm: 128)
        XCTAssertEqual(tempos.bpms.count, 2)
        XCTAssertEqual(tempos.bpms.last ?? 0, 126, accuracy: 0.01)
    }
}

/// Halving and doubling a tempo the analysis heard at twice or half the track's.
final class BeatGridTempoStepTests: XCTestCase {
    private static func record(bpm: Double, beats: [Double], bars: [Double]) -> BeatGridRecord {
        BeatGridRecord(analyzer: "Fake", system: "Test", bpm: bpm, beats: beats, bars: bars)
    }

    func testDoublingPutsABeatBetweenEveryTwoAndHalvingUndoesIt() throws {
        let beats = Array(stride(from: 0.0, through: 6.0, by: 1.0))
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 60, beats: beats, bars: [0, 4])))
        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(doubled.bpm, 120)
        XCTAssertEqual(doubled.times, Array(stride(from: 0.0, through: 6.0, by: 0.5)))
        XCTAssertEqual(doubled.beatInterval, 0.5)
        XCTAssertEqual(doubled.record?.tempoDoublings, 1)

        let back = try XCTUnwrap(doubled.steppingTempo(doubling: false))
        XCTAssertEqual(back.bpm, 60)
        XCTAssertEqual(back.times, grid.times)
        XCTAssertNil(back.record?.tempoDoublings, "back where the analysis was")
        XCTAssertEqual(back.record, grid.record)
    }

    func testHalvingKeepsTheBeatsTheBarsFallOn() throws {
        let beats = Array(stride(from: 0.0, through: 7.5, by: 0.5))
        // The bars fall on the odd beats.
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: beats, bars: [0.5, 2.5, 4.5, 6.5])))
        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        XCTAssertEqual(halved.bpm, 60)
        XCTAssertEqual(halved.times, Array(stride(from: 0.5, through: 7.5, by: 1.0)))
        XCTAssertEqual(Self.bars(of: halved), [0.5, 4.5], "every other bar, still on a beat")
    }

    private static func bars(of grid: BeatGrid) -> [Double] {
        zip(grid.times, grid.startsBar).filter(\.1).map(\.0)
    }

    func testABarKeepsItsNumberOfBeats() throws {
        // 4/4 with a beat before the first bar and three after the last.
        let beats = (0..<32).map { Double($0) }
        let bars = stride(from: 1.0, to: 32, by: 4).map { $0 }
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 80, beats: beats, bars: bars)))

        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(Self.bars(of: doubled), Array(stride(from: 1.0, through: 31, by: 2)))
        XCTAssertEqual(doubled.barInterval, 2)
        XCTAssertEqual(doubled.times.count, doubled.beats.count, "new bars add no lines")

        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        XCTAssertEqual(Self.bars(of: halved), [1, 9, 17, 25])
        XCTAssertEqual(halved.barInterval, 8)

        for step in [doubled, halved] {
            let numbers = try XCTUnwrap(BeatMap(step)).numbers
            XCTAssertTrue(zip(numbers.dropFirst(), numbers).allSatisfy { $0 - $1 == 1 }, "no beat is skipped")
        }
        XCTAssertEqual(Self.bars(of: try XCTUnwrap(doubled.steppingTempo(doubling: false))), bars)
        XCTAssertEqual(Self.bars(of: try XCTUnwrap(halved.steppingTempo(doubling: true))), bars)
    }

    func testBarsAreCountedBackBeforeTheFirstFoundBar() throws {
        let beats = (0..<16).map { Double($0) }
        for (lead, first) in [(2, 0.0), (3, 1.0)] {
            let bars = stride(from: Double(lead), to: 16, by: 4).map { $0 }
            let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 80, beats: beats, bars: bars)))
            let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
            XCTAssertEqual(Self.bars(of: doubled), Array(stride(from: first, through: 15, by: 2)))
        }
    }

    func testBarsOfTwoStepsKeepTheirNumberOfBeats() throws {
        let beats = (0..<64).map { Double($0) }
        let bars = stride(from: 0.0, to: 64, by: 4).map { $0 }
        let slow = try XCTUnwrap(BeatGrid(Self.record(bpm: 60, beats: beats, bars: bars)))
        let fourfold = try XCTUnwrap(slow.steppingTempo(doubling: true)?.steppingTempo(doubling: true))
        XCTAssertEqual(Self.bars(of: fourfold), Array(stride(from: 0.0, through: 63, by: 1)))
        let fast = try XCTUnwrap(BeatGrid(Self.record(bpm: 240, beats: beats, bars: bars)))
        let quarter = try XCTUnwrap(fast.steppingTempo(doubling: false)?.steppingTempo(doubling: false))
        XCTAssertEqual(Self.bars(of: quarter), [0, 16, 32, 48])
    }

    func testBarsOfThreeBeatsStayOnBeats() throws {
        let beats = (0..<24).map { Double($0) }
        let bars = stride(from: 1.0, to: 24, by: 3).map { $0 }
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: beats, bars: bars)))
        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(Self.bars(of: doubled), Array(stride(from: 1.0, through: 23, by: 1.5)))
        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        // The even beats are left: the bars on odd ones go.
        XCTAssertEqual(Self.bars(of: halved), [4, 10, 16, 22])
        XCTAssertEqual(halved.times, halved.beats)
    }

    func testBarsCountAnewAfterABreakAndFromEachFoundBar() throws {
        // A break from 7 to 20, and a bar of five beats from 24.
        let beats = (Array(0..<8) + Array(20..<41)).map { Double($0) }
        let bars: [Double] = [0, 4, 20, 24, 29, 33, 37]
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: beats, bars: bars)))
        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(Self.bars(of: doubled), [0, 2, 4, 6, 20, 22, 24, 26, 28, 29, 31, 33, 35, 37, 39])
        let evenBars = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: beats, bars: [0, 4, 21, 25, 29, 33, 37])))
        let halved = try XCTUnwrap(evenBars.steppingTempo(doubling: false))
        XCTAssertEqual(Self.bars(of: halved), [0, 21, 29, 37])
    }

    func testBarsBesideTheirBeatsAndALoneBar() throws {
        let beats = (0..<16).map { Double($0) }
        // Within reach of their beats, and 9.3 of none.
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: beats, bars: [0.03, 3.97, 8.02, 9.3, 12])))
        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(Self.bars(of: doubled), [0, 2, 4, 6, 8, 9.3, 10, 12, 14])

        let lone = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: beats, bars: [4])))
        XCTAssertEqual(Self.bars(of: try XCTUnwrap(lone.steppingTempo(doubling: true))), [])
        XCTAssertEqual(Self.bars(of: try XCTUnwrap(lone.steppingTempo(doubling: false))), [])
    }

    func testABreakIsNotFilledOrCountedAcross() throws {
        // A beat is missing between 2 and 4: a break.
        let beats: [Double] = [0, 1, 2, 4, 5, 6]
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 100, beats: beats, bars: [5])))
        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(doubled.times, [0, 0.5, 1, 1.5, 2, 4, 4.5, 5, 5.5, 6])
        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        XCTAssertEqual(halved.times, [0, 2, 5], "after the break its bar picks the half")
    }

    func testASlowerPartIsNoBreakAndStepsLikeTheRest() throws {
        // 160 BPM, then 80: gaps twice as long as most, but no beat is missing.
        let beats = BeatTemposTests.beats([(160, 64), (80, 16)])
        let grid = try XCTUnwrap(BeatGrid(Self.record(bpm: 140, beats: beats, bars: [])))
        XCTAssertEqual(grid.tempos.bpm(at: 1), 160, accuracy: 1e-6)
        XCTAssertEqual(grid.tempos.bpm(at: 30), 80, accuracy: 1e-6)

        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        XCTAssertEqual(doubled.beats.count, 80 * 2 + 1)
        XCTAssertEqual(doubled.tempos.bpm(at: 1), 320, accuracy: 1e-6)
        XCTAssertEqual(doubled.tempos.bpm(at: 30), 160, accuracy: 1e-6)
        XCTAssertEqual(doubled.steppingTempo(doubling: false)?.tempos, grid.tempos)

        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        XCTAssertEqual(halved.beats, stride(from: 0, to: beats.count, by: 2).map { beats[$0] })
        XCTAssertEqual(halved.tempos.bpm(at: 1), 80, accuracy: 1e-6)
        XCTAssertEqual(halved.tempos.bpm(at: 30), 40, accuracy: 1e-6)
        // As the saved record reads the next time the track loads.
        let loaded = try XCTUnwrap(halved.record.flatMap { BeatGrid($0) })
        XCTAssertEqual(loaded.tempos, halved.tempos)
        XCTAssertEqual(loaded.beats, halved.beats)
    }

    func testTheTempoStaysBetween40And300() throws {
        let beats = Array(stride(from: 0.0, through: 8.0, by: 0.4))
        let fast = try XCTUnwrap(BeatGrid(Self.record(bpm: 160, beats: beats, bars: [])))
        XCTAssertFalse(fast.canStepTempo(doubling: true))
        XCTAssertNil(fast.steppingTempo(doubling: true))
        XCTAssertTrue(fast.canStepTempo(doubling: false))
        let slow = try XCTUnwrap(fast.steppingTempo(doubling: false)?.steppingTempo(doubling: false))
        XCTAssertEqual(slow.bpm, 40)
        XCTAssertFalse(slow.canStepTempo(doubling: false))

        let two = try XCTUnwrap(BeatGrid(Self.record(bpm: 120, beats: [0, 0.5], bars: [])))
        XCTAssertTrue(two.canStepTempo(doubling: false))
        XCTAssertNil(two.steppingTempo(doubling: false), "one beat is no grid")

        let bare = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1], bars: []))
        XCTAssertFalse(bare.canStepTempo(doubling: true), "nothing to save it in")
    }

    func testRecordsSavedBeforeTheStepsReadTheSame() throws {
        let json = #"{"version":1,"analyzer":"A","system":"S","bpm":90,"beats":[0,1,2],"bars":[]}"#
        let record = try JSONDecoder().decode(BeatGridRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.tempoDoublings)
        var stepped = record
        stepped.tempoDoublings = -1
        let decoded = try JSONDecoder().decode(BeatGridRecord.self, from: JSONEncoder().encode(stepped))
        XCTAssertEqual(decoded, stepped)
        XCTAssertTrue(decoded.isSameAnalysis(as: record))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("tempoDoublings"))
    }
}

final class RhythmActivityTests: XCTestCase {
    func testOnlyAudioThatKeepsRisingHasRhythm() {
        let seconds = 8.0
        let count = Int(seconds * WaveformDetail.sampleRate)
        var seed: UInt32 = 7
        let noise = (0..<count).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return 0.2 * (Float(seed >> 8) / Float(1 << 23) - 1)
        }
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: [Float](repeating: 0, count: count))), "silence")
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: sine(seconds: seconds))), "a held tone")
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: noise)), "steady noise")
        XCTAssertTrue(RhythmActivity.hasRhythm(AnalysisAudio(mono: drumLoop(bpm: 120, seconds: seconds))))
        XCTAssertTrue(RhythmActivity.hasRhythm(AnalysisAudio(mono: drumLoop(bpm: 120, seconds: seconds).map { $0 * 0.1 })),
                      "quieter, still a beat")
    }

    func testAShortSoundHasNoRhythm() {
        let drums = drumLoop(bpm: 120, seconds: 2)
        let padded = drums + [Float](repeating: 0, count: Int(10 * WaveformDetail.sampleRate))
        let measurement = RhythmActivity.measure(AnalysisAudio(mono: padded))
        XCTAssertLessThan(measurement?.soundingSeconds ?? 0, RhythmActivity.minimumSoundingSeconds)
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: padded)))
        XCTAssertFalse(RhythmActivity.hasRhythm(AnalysisAudio(mono: [])))
    }

    func testTheGuardRunsBeforeTheAnalyzer() async throws {
        let analyzer = FakeBeatAnalyzer.steady(bpm: 40, seconds: 8)
        let silent = AnalysisAudio(mono: [Float](repeating: 0, count: 8 * 44_100))
        let record = try await BeatGridAnalysis.record(for: silent, analyzer: analyzer)
        XCTAssertNil(record.bpm)
        XCTAssertEqual(analyzer.calls, 0, "silence is never analyzed")

        let drums = AnalysisAudio(mono: drumLoop(bpm: 120, seconds: 8))
        let found = try await BeatGridAnalysis.record(for: drums, analyzer: FakeBeatAnalyzer.steady(bpm: 120, seconds: 8))
        XCTAssertEqual(found.bpm, 120)
        XCTAssertEqual(found.analyzer, "Fake")
        XCTAssertNotNil(BeatGrid(found))

        let nothing = try await BeatGridAnalysis.record(
            for: drums, analyzer: FakeBeatAnalyzer(BeatAnalysis(bpm: nil, beats: [1, 2], bars: [])))
        XCTAssertNil(nothing.bpm, "no tempo is no grid")
        XCTAssertEqual(nothing.beats, [])
    }

    func testACancelledGuardIsNoResultToKeep() async {
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        let drums = AnalysisAudio(mono: drumLoop(bpm: 120, seconds: 8))
        let task = Task { () async throws -> BeatGridRecord in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BeatGridAnalysis.record(for: drums, analyzer: analyzer)
        }
        do {
            let record = try await task.value
            XCTFail("a scan cut short is not 'no rhythm': \(record)")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(analyzer.calls, 0)
    }

    /// The system's analysis, fed the shared PCM a second at a time.
    func testTheSystemAnalyzerFindsADrumLoopsTempo() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("Music Understanding needs macOS 27") }
        let analysis: BeatAnalysis
        do {
            analysis = try await MusicUnderstandingBeatAnalyzer()
                .analyze(AnalysisAudio(mono: drumLoop(bpm: 120, seconds: 20, offset: 0.25)))
        } catch {
            throw XCTSkip("the system analysis is unavailable here: \(error)")
        }
        let grid = try XCTUnwrap(BeatGrid(bpm: analysis.bpm ?? 0, beats: analysis.beats, bars: analysis.bars))
        XCTAssertEqual(grid.bpm, 120, accuracy: 0.5)
        XCTAssertEqual(grid.beatInterval, 0.5, accuracy: 0.01)
        XCTAssertGreaterThan(grid.times.count, 30)
        let first = try XCTUnwrap(grid.times.first)
        XCTAssertEqual(first.truncatingRemainder(dividingBy: 0.5), 0.25, accuracy: 0.03, "on the kicks")
    }

    /// And a loop that slows down halfway: each half reads its own BPM.
    func testTheSystemAnalyzersBeatsGiveEachPartItsTempo() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("Music Understanding needs macOS 27") }
        let analysis: BeatAnalysis
        do {
            let loop = drumLoop(bpm: 128, seconds: 30, offset: 0) + drumLoop(bpm: 100, seconds: 30, offset: 0)
            analysis = try await MusicUnderstandingBeatAnalyzer().analyze(AnalysisAudio(mono: loop))
        } catch {
            throw XCTSkip("the system analysis is unavailable here: \(error)")
        }
        let tempos = try XCTUnwrap(BeatGrid(bpm: analysis.bpm ?? 0, beats: analysis.beats, bars: analysis.bars)).tempos
        print("[BeatTempos] track \(analysis.bpm ?? 0) BPM, parts \(zip(tempos.starts, tempos.bpms).map { ($0, $1) })")
        XCTAssertEqual(tempos.bpm(at: 15), 128, accuracy: 0.5)
        XCTAssertEqual(tempos.bpm(at: 45), 100, accuracy: 0.5)
    }
}

@MainActor
final class BeatGridCacheTests: XCTestCase {
    private var sourceURL: URL!
    private var audioURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("beat-grid-cache-\(UUID().uuidString).wav")
        audioURL = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
    }

    override func tearDown() async throws {
        AudioUtils.clearPCMCache(for: audioURL)
        WaveformCache.clearHotCueSessionForTesting(for: sourceURL)
        Self.removeCacheFiles(of: sourceURL)
        try await super.tearDown()
    }

    private static func removeCacheFiles(of source: URL) {
        // A missing source uses the filename/size key.
        let key = SHA256.hash(data: Data("\(source.lastPathComponent)|0".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
        for suffix in [".json", ".metadata.json", ".detail", ".beats"] {
            try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(key + suffix))
        }
    }

    private func waitUntil(_ condition: () -> Bool, _ message: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail(message) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func isAnalyzed() -> Bool {
        if case .missing = WaveformCache.loadBeatGrid(for: sourceURL) { return false }
        return true
    }

    func testATrackIsAnalyzedOnceAndItsGridComesWithItsWaveform() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        let model = WaveformViewModel()
        model.beatAnalyzer = analyzer
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.beatGrid != nil }, "the grid never arrived")
        XCTAssertEqual(model.waveformData?.beatGrid?.bpm, 120)
        XCTAssertNotNil(model.waveformData?.detail, "the grid follows the levels")
        XCTAssertEqual(analyzer.calls, 1)
        guard case .grid(let cached) = WaveformCache.loadBeatGrid(for: sourceURL) else {
            return XCTFail("the grid was not saved")
        }
        XCTAssertEqual(cached.times, model.waveformData?.beatGrid?.times)

        // The same track from another file a moment later keeps its grid.
        let grid = model.waveformData?.beatGrid
        let otherAudio = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: otherAudio)
        defer { AudioUtils.clearPCMCache(for: otherAudio) }
        model.loadWaveform(from: otherAudio, cacheKey: sourceURL)
        XCTAssertTrue(model.waveformData?.beatGrid === grid, "shown with the cached peaks at once")

        // Loaded again, it comes from the cache.
        let again = FakeBeatAnalyzer(nil)
        let reloaded = WaveformViewModel()
        reloaded.beatAnalyzer = again
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ reloaded.waveformData?.beatGrid != nil }, "the cached grid never arrived")
        XCTAssertEqual(again.calls, 0)

        reloaded.clear()
        XCTAssertNil(reloaded.waveformData)
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        XCTAssertNil(reloaded.waveformData?.beatGrid, "a cleared deck reads the grid again")
        try await waitUntil({ reloaded.waveformData?.beatGrid != nil }, "the cached grid never came back")
    }

    func testAHalvedOrDoubledTempoIsKeptWithTheTrack() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let model = WaveformViewModel()
        model.beatAnalyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.beatGrid != nil }, "the grid never arrived")
        let found = try XCTUnwrap(model.waveformData?.beatGrid)

        model.stepBeatGridTempo(doubling: false)
        XCTAssertEqual(model.waveformData?.beatGrid?.bpm, 60, "shown at once")
        try await waitUntil({
            if case .grid(let saved) = WaveformCache.loadBeatGrid(for: self.sourceURL) { return saved.bpm == 60 }
            return false
        }, "the halved tempo was not saved")

        // Loaded again, the track keeps it.
        let reloaded = WaveformViewModel()
        reloaded.beatAnalyzer = FakeBeatAnalyzer(nil)
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ reloaded.waveformData?.beatGrid != nil }, "the cached grid never arrived")
        XCTAssertEqual(reloaded.waveformData?.beatGrid?.bpm, 60)

        reloaded.stepBeatGridTempo(doubling: true)
        XCTAssertEqual(reloaded.waveformData?.beatGrid?.times, found.times)
        try await waitUntil({
            if case .grid(let saved) = WaveformCache.loadBeatGrid(for: self.sourceURL) { return saved.bpm == 120 }
            return false
        }, "the doubled tempo was not saved")
    }

    func testAnotherDecksLaterAnalysisKeepsAStepSavedMeanwhile() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let slow = GatedBeatAnalyzer(bpm: 120, seconds: 8)
        let first = WaveformViewModel()
        first.beatAnalyzer = slow
        first.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ slow.calls == 1 }, "the first deck's analysis never began")

        let fast = GatedBeatAnalyzer(bpm: 120, seconds: 8)
        fast.open()
        let second = WaveformViewModel()
        second.beatAnalyzer = fast
        second.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ second.waveformData?.beatGrid != nil }, "the second deck's grid never arrived")
        second.stepBeatGridTempo(doubling: false)
        try await waitUntil({
            if case .grid(let saved) = WaveformCache.loadBeatGrid(for: self.sourceURL) { return saved.bpm == 60 }
            return false
        }, "the halved tempo was not saved")

        slow.open()
        try await waitUntil({ first.waveformData?.beatGrid != nil }, "the first deck's grid never arrived")
        XCTAssertEqual(first.waveformData?.beatGrid?.bpm, 60, "it shows the saved grid")
        guard case .grid(let saved) = WaveformCache.loadBeatGrid(for: sourceURL) else { return XCTFail("no grid") }
        XCTAssertEqual(saved.bpm, 60)
    }

    func testAudioWithoutBeatsIsRememberedAndNotAnalyzedAgain() async throws {
        AudioUtils.putCachedPCM(sine(seconds: 8), for: audioURL)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 60, seconds: 8)
        let model = WaveformViewModel()
        model.beatAnalyzer = analyzer
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil(isAnalyzed, "nothing was saved")
        guard case .noRhythm = WaveformCache.loadBeatGrid(for: sourceURL) else { return XCTFail("a grid for a tone") }
        XCTAssertEqual(analyzer.calls, 0)
        XCTAssertNil(model.waveformData?.beatGrid)
    }

    func testAFailedAnalysisIsTriedAgainNextTime() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let failing = FakeBeatAnalyzer(nil)
        let model = WaveformViewModel()
        model.beatAnalyzer = failing
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ failing.calls == 1 && !model.isLoading }, "the analysis never ran")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(isAnalyzed(), "a failure is not saved")

        let working = FakeBeatAnalyzer.steady(bpm: 120, seconds: 8)
        model.beatAnalyzer = working
        model.clear()
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.beatGrid != nil }, "the second try never arrived")
    }

    func testEjectingOrReplacingTheTrackDuringItsAnalysisShowsAndSavesNothing() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let gated = GatedBeatAnalyzer(bpm: 120, seconds: 8)
        let model = WaveformViewModel()
        model.beatAnalyzer = gated
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ gated.calls == 1 }, "the analysis never started")

        // Ejected while it runs: the analysis stops and is tried again on the next load.
        model.clear()
        gated.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.waveformData?.beatGrid)
        XCTAssertFalse(isAnalyzed(), "a cancelled analysis is not saved")

        // Replaced by another track while it runs: the new one never gets the first one's grid.
        let held = GatedBeatAnalyzer(bpm: 120, seconds: 8)
        model.beatAnalyzer = held
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ held.calls == 1 }, "the second analysis never started")
        let otherSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("beat-grid-cache-\(UUID().uuidString).wav")
        let otherAudio = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(sine(seconds: 8), for: otherAudio)
        defer {
            AudioUtils.clearPCMCache(for: otherAudio)
            WaveformCache.clearHotCueSessionForTesting(for: otherSource)
            Self.removeCacheFiles(of: otherSource)
        }
        model.loadWaveform(from: otherAudio, cacheKey: otherSource)
        held.open()
        try await waitUntil({ !model.isLoading }, "the second track never loaded")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.waveformData?.beatGrid)
        XCTAssertFalse(isAnalyzed(), "the replaced track's analysis was cancelled")
    }

    func testWithoutAnAnalyzerThereIsNoGrid() async throws {
        AudioUtils.putCachedPCM(drumLoop(bpm: 120, seconds: 8), for: audioURL)
        let model = WaveformViewModel()
        XCTAssertNil(model.beatAnalyzer, "tests and systems before macOS 27 have none")
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        try await waitUntil({ model.waveformData?.detail != nil && !model.isLoading }, "the levels never arrived")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.waveformData?.beatGrid)
        XCTAssertFalse(isAnalyzed())
    }
}
