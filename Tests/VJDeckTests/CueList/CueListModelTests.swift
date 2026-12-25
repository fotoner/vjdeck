import Combine
import QuartzCore
import XCTest

/// What the cues act on, for tests: it notes what it was told.
@MainActor
final class FakeCueStage: CueStaging {
    let changed = PassthroughSubject<Void, Never>()
    let failed = PassthroughSubject<UUID, Never>()
    var changes: AnyPublisher<Void, Never> { changed.eraseToAnyPublisher() }
    var failures: AnyPublisher<UUID, Never> { failed.eraseToAnyPublisher() }

    let restructured = PassthroughSubject<Void, Never>()
    var chainChanges: AnyPublisher<Void, Never> { restructured.eraseToAnyPublisher() }
    var chain: [CueEffect] = []
    /// The names of the cues before an effect cue, as last asked.
    private(set) var presetsBefore: [String: [String]] = [:]

    private(set) var runs: [(names: [String], time: CFTimeInterval)] = []
    private(set) var armed: (names: [String], time: CFTimeInterval)?
    private(set) var loads: [String] = []
    /// What was still to run before the last of them.
    private(set) var before: [String] = []
    private(set) var files: Set<CueFile> = []
    var failing: Set<String> = []
    var canLoadAhead = true
    var names: [[String]] { runs.map(\.names) }

    func follow(_ files: Set<CueFile>) { self.files = files }
    func checkFiles() {}
    func problem(for cue: Cue, after earlier: [Cue], isNear: Bool) -> String? {
        if cue.switchesEffects { presetsBefore[cue.name] = earlier.map(\.name) }
        return failing.contains(cue.name) ? "problem" : nil
    }
    func effects(in scope: FXScope, after earlier: [Cue]) -> [CueEffect] { chain }
    func loadAhead(_ cue: Cue, after earlier: [Cue]) -> Bool {
        loads.append(cue.name)
        before = earlier.map(\.name)
        return canLoadAhead
    }
    func readiness(of cue: Cue) -> CueReadiness? { loads.contains(cue.name) ? .ready : nil }
    func arm(_ cues: [Cue], at time: CFTimeInterval) { armed = (cues.map(\.name), time) }
    func disarm() { armed = nil }
    func run(_ cues: [Cue], at time: CFTimeInterval) -> Set<UUID> {
        armed = nil
        runs.append((cues.map(\.name), time))
        return Set(cues.filter { failing.contains($0.name) }.map(\.id))
    }
    func forget() { runs = [] }
}

/// The Cue List follows the timecode: what runs when, whatever the timecode does.
@MainActor
final class CueListModelTests: XCTestCase {
    private static let suite = "CueListModelTests"
    private var defaults: UserDefaults!
    private var url: URL!
    private var time: CFTimeInterval = 1000
    /// Seconds after midnight at `time` 0.
    private nonisolated(unsafe) var dayOffset: Double = 0
    private var timecode: TimecodeModel!
    private var stage: FakeCueStage!
    private var model: CueListModel!

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/cue-lists.json")
        time = 1000
        dayOffset = 0
        stage = FakeCueStage()
        make()
    }

    override func tearDown() async throws {
        model = nil
        timecode = nil
        stage = nil
        FXStorage.flush()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: Self.suite)
        try await super.tearDown()
    }

    private func make() {
        let clock = TimecodeClock { [unowned self] time in
            (self.dayOffset + time).truncatingRemainder(dividingBy: 86_400)
        }
        timecode = TimecodeModel(clock: clock, midi: nil, defaults: defaults, now: { [unowned self] in self.time })
        model = CueListModel(library: CueListLibrary(url: url), timecode: timecode, stage: stage, midi: nil,
                             defaults: defaults, now: { [unowned self] in self.time })
    }

    private func add(_ name: String, at seconds: Double, isOn: Bool = true, _ change: (inout Cue) -> Void = { _ in }) {
        let id = model.addCue()
        model.editCue(id) { cue in
            cue.name = name
            cue.time = seconds
            cue.isOn = isOn
            change(&cue)
        }
    }

    private func id(_ name: String) -> UUID { model.cues.first { $0.cue.name == name }!.cue.id }
    private func mark(_ name: String) -> CueProgress.Mark? { model.progress.marks[id(name)] }

    /// The main thread looks 60 times a second, or not at all until the end.
    private func pass(_ seconds: Double, isBusy: Bool = false) {
        let end = time + seconds
        while !isBusy, time + 1.0 / 60 < end {
            time += 1.0 / 60
            model.updateForTesting()
        }
        time = end
        model.updateForTesting()
    }

    /// Chooses Time of Day, at `clock` seconds after midnight now.
    private func followTimeOfDay(at clock: Double) {
        dayOffset = clock - time
        model.setSource(.timeOfDay)
        timecode.select(TimecodeSource.timeOfDay)
    }

    private func setClock(to clock: Double) { dayOffset = (clock - time).truncatingRemainder(dividingBy: 86_400) + 86_400 }

    // MARK: Flow

    func testCuesRunOnceAsTimeReachesThem() throws {
        add("two", at: 2)
        add("one", at: 1)
        add("also one", at: 1)
        pass(5)
        XCTAssertEqual(stage.names, [], "paused")
        timecode.togglePlayPause()
        pass(0.9)
        XCTAssertEqual(stage.names, [])
        XCTAssertEqual(model.next.map(\.cue.name), ["one", "also one"])
        pass(5)
        XCTAssertEqual(stage.names, [["one", "also one"], ["two"]])
        XCTAssertEqual(stage.runs[0].time, 1006, accuracy: 1e-6, "its own time, not when it was noticed")
        XCTAssertEqual(stage.runs[1].time, 1007, accuracy: 1e-6)
        XCTAssertEqual(mark("two"), .ran)
        XCTAssertTrue(model.next.isEmpty)
    }

    func testABusyMainThreadLeavesNothingOut() {
        for second in 1...4 { add("\(second)", at: Double(second)) }
        timecode.togglePlayPause()
        pass(3.5, isBusy: true)
        XCTAssertEqual(stage.names, [["1"], ["2"], ["3"]])
        XCTAssertEqual(stage.runs.map(\.time), [1001, 1002, 1003])
        XCTAssertNil(mark("4"))
    }

    /// A press that arrives late still comes after what was due before it.
    func testWhatWasDueBeforeAPauseOrRestartRuns() {
        add("one", at: 1)
        add("three", at: 3)
        timecode.togglePlayPause()
        time += 2
        timecode.togglePlayPause(at: time - 0.5)
        XCTAssertEqual(stage.names, [["one"]])
        pass(5)
        XCTAssertEqual(stage.names, [["one"]], "paused at 1.5")
        timecode.togglePlayPause()
        time += 2
        timecode.restart()
        XCTAssertEqual(stage.names, [["one"], ["three"]])
        pass(1.5)
        XCTAssertEqual(stage.names, [["one"], ["three"], ["one"]])
    }

    func testAPauseStopsBeforeWhatIsNext() {
        add("one", at: 1)
        timecode.togglePlayPause()
        pass(0.9)
        XCTAssertEqual(stage.armed?.names, ["one"])
        XCTAssertEqual(stage.armed!.time, 1001, accuracy: 1e-6)
        timecode.togglePlayPause()
        XCTAssertNil(stage.armed)
        pass(3)
        XCTAssertEqual(stage.names, [])
        timecode.togglePlayPause()
        pass(0.2)
        XCTAssertEqual(stage.names, [["one"]])
    }

    // MARK: Jumps

    func testAJumpForwardSkipsWhatItPasses() {
        for second in 1...4 { add("\(second)", at: Double(second)) }
        timecode.togglePlayPause()
        pass(1.5)
        timecode.locate(to: Timecode(seconds: 3.5, rate: .fps60))
        XCTAssertEqual(mark("1"), .ran)
        XCTAssertEqual(mark("2"), .skipped)
        XCTAssertEqual(mark("3"), .skipped)
        pass(1)
        XCTAssertEqual(stage.names, [["1"], ["4"]])
    }

    func testGoingBackMakesLaterCuesWaitAgain() {
        for second in 1...3 { add("\(second)", at: Double(second)) }
        timecode.togglePlayPause()
        pass(3.5)
        stage.forget()
        timecode.locate(to: Timecode(seconds: 1.5, rate: .fps60))
        XCTAssertEqual(mark("1"), .ran)
        XCTAssertNil(mark("2"))
        pass(2)
        XCTAssertEqual(stage.names, [["2"], ["3"]])
    }

    func testRestartMakesAllCuesWaitAgain() {
        for second in 1...3 { add("\(second)", at: Double(second)) }
        // Run by hand, with the time standing at the start.
        for _ in 1...3 { model.go() }
        XCTAssertTrue(model.next.isEmpty)
        model.restart()
        XCTAssertTrue(model.progress.marks.isEmpty)
        XCTAssertEqual(model.next.map(\.cue.name), ["1"])
        XCTAssertEqual(stage.names.count, 3, "it runs nothing itself")
        // From further on the time goes back too, or they would all run at once.
        timecode.togglePlayPause()
        pass(2.5)
        timecode.togglePlayPause()
        stage.forget()
        model.restart()
        XCTAssertEqual(model.currentTime, 0)
        XCTAssertFalse(timecode.isRunning)
        timecode.togglePlayPause()
        pass(1.5)
        XCTAssertEqual(stage.names, [["1"]])
        // Running, it runs on.
        model.restart()
        XCTAssertTrue(timecode.isRunning)
        pass(1.5)
        XCTAssertEqual(stage.names, [["1"], ["1"]])
    }

    func testRestartOnTimeOfDayMakesWhatIsToComeWaitAgain() {
        followTimeOfDay(at: 72_000)
        add("past", at: 71_000)
        add("soon", at: 72_010)
        add("later", at: 72_020)
        model.go()
        model.go()
        XCTAssertTrue(model.next.isEmpty)
        stage.forget()
        model.restart()
        XCTAssertEqual(mark("past"), .skipped)
        XCTAssertEqual(model.next.map(\.cue.name), ["soon"])
        pass(30)
        XCTAssertEqual(stage.names, [["soon"], ["later"]])
    }

    /// Also once the list has been on for longer than a day.
    func testRestartOnTimeOfDayKeepsWhatBecameOfPastCues() {
        followTimeOfDay(at: 72_000)
        add("good", at: 72_005)
        add("bad", at: 72_006)
        add("later", at: 72_020)
        stage.failing = ["bad"]
        for _ in 1...2 {
            pass(10)
            model.go()
            model.restart()
            XCTAssertEqual(mark("good"), .ran)
            XCTAssertEqual(mark("bad"), .failed)
            XCTAssertEqual(model.next.map(\.cue.name), ["later"])
            pass(86_390, isBusy: true)
        }
    }

    /// The Timecode on something else is not the list's to move.
    func testRestartLeavesATimecodeThatIsNotTheListsAlone() {
        model.setSource(.timeOfDay)
        timecode.togglePlayPause()
        pass(5)
        model.restart()
        XCTAssertEqual(model.currentTime, 5, accuracy: 0.02)
    }

    func testLandingOnACueRunsItOnceTimeRuns() {
        add("zero", at: 0)
        add("five", at: 5)
        add("off", at: 5, isOn: false)
        // Running, at once.
        timecode.togglePlayPause()
        XCTAssertEqual(stage.names, [["zero"]])
        pass(2)
        timecode.restart()
        XCTAssertEqual(stage.names, [["zero"], ["zero"]])
        // Paused, with play.
        timecode.togglePlayPause()
        timecode.locate(to: Timecode(seconds: 5, rate: .fps60))
        pass(3)
        XCTAssertEqual(stage.names.count, 2)
        XCTAssertEqual(model.next.map(\.cue.name), ["five"])
        timecode.togglePlayPause()
        XCTAssertEqual(stage.names.last, ["five"])
        XCTAssertEqual(mark("off"), .skipped)
        pass(1)
        XCTAssertEqual(stage.names.count, 3)
    }

    /// The input came a little before, and time goes on between its steps.
    func testLandingOnACueWhileTimeRunsOn() {
        model = nil
        timecode = TimecodeModel(clock: TimecodeClock { $0 }, midi: nil, defaults: defaults, now: { [unowned self] in
            self.time += 0.0001
            return self.time
        })
        model = CueListModel(library: CueListLibrary(url: url), timecode: timecode, stage: stage, midi: nil,
                             defaults: defaults, now: { [unowned self] in
            self.time += 0.0001
            return self.time
        })
        add("zero", at: 0)
        add("five", at: 5)
        timecode.togglePlayPause()
        pass(1)
        XCTAssertEqual(stage.names, [["zero"]])
        timecode.restart(at: time - 0.005)
        XCTAssertEqual(stage.names, [["zero"], ["zero"]])
        timecode.restart()
        timecode.locate(to: Timecode(seconds: 5, rate: .fps60))
        XCTAssertEqual(stage.names, [["zero"], ["zero"], ["zero"], ["five"]])
        pass(1)
        XCTAssertEqual(stage.names.count, 4)
    }

    // MARK: Time of Day

    func testADayGoesOnPastMidnight() {
        add("countdown", at: 86_390)
        add("happy new year", at: 0)
        add("morning", at: 7 * 3600)
        followTimeOfDay(at: 86_380)
        XCTAssertEqual(model.cues.map(\.cue.name), ["morning", "countdown", "happy new year"], "the day starts at 6")
        XCTAssertEqual(mark("morning"), .skipped)
        pass(15)
        XCTAssertEqual(stage.names, [["countdown"]])
        pass(10)
        XCTAssertEqual(stage.names, [["countdown"], ["happy new year"]])
        XCTAssertEqual(stage.runs[1].time - stage.runs[0].time, 10, accuracy: 1e-4)
    }

    func testANewDayStartsOver() {
        add("night", at: 6 * 3600 - 5)
        add("dawn", at: 6 * 3600 + 5)
        followTimeOfDay(at: 6 * 3600 - 10)
        pass(20, isBusy: true)
        XCTAssertEqual(stage.names, [["night"], ["dawn"]])
        XCTAssertNil(mark("night"), "waits for the next night")
        XCTAssertEqual(mark("dawn"), .ran)
    }

    func testAnotherDayStartMovesTheOrder() {
        add("one", at: 3600)
        add("noon", at: 12 * 3600)
        followTimeOfDay(at: 0)
        XCTAssertEqual(model.cues.map(\.cue.name), ["noon", "one"])
        model.setDayStart(0)
        XCTAssertEqual(model.cues.map(\.cue.name), ["one", "noon"])
        XCTAssertEqual(model.next.map(\.cue.name), ["one"])
    }

    /// The network corrects the clock all the time. Setting it, or summer time, is a jump.
    func testTheClockBeingSetIsAJumpAndBeingCorrectedIsNot() {
        for second in 1...3 { add("\(second)", at: 43_200 + Double(second)) }
        followTimeOfDay(at: 43_200)
        pass(1.5)
        dayOffset -= 0.7
        pass(0.1)
        XCTAssertEqual(mark("1"), .ran)
        pass(0.5)
        XCTAssertEqual(stage.names, [["1"]], "not again")
        dayOffset += 0.7
        pass(0.1)
        XCTAssertEqual(stage.names, [["1"], ["2"]])
        setClock(to: 43_200 + 3600)
        pass(0.1)
        XCTAssertEqual(mark("3"), .skipped)
        setClock(to: 43_200)
        pass(1.1)
        XCTAssertEqual(stage.names, [["1"], ["2"], ["1"]])
    }

    // MARK: Which timecode

    func testAListRunsOnlyOnItsOwnTimecode() {
        add("one", at: 1)
        add("nine", at: 9)
        timecode.togglePlayPause()
        timecode.select(TimecodeSource.timeOfDay)
        XCTAssertFalse(model.isOnItsSource)
        XCTAssertFalse(model.isMoving)
        XCTAssertTrue(model.next.isEmpty)
        pass(5)
        model.go()
        XCTAssertEqual(stage.names, [])
        // Generated ran on meanwhile.
        timecode.select(TimecodeSource.generated)
        XCTAssertEqual(mark("one"), .skipped)
        XCTAssertEqual(model.next.map(\.cue.name), ["nine"])
        pass(5)
        XCTAssertEqual(stage.names, [["nine"]])
    }

    func testAnotherFrameRateKeepsTheTimes() {
        add("late", at: 1 + 59.0 / 60)
        timecode.select(TimecodeRate.fps24)
        timecode.togglePlayPause()
        pass(1.97)
        XCTAssertEqual(stage.names, [])
        pass(0.02)
        XCTAssertEqual(stage.names, [["late"]])
    }

    // MARK: By hand

    func testCuesGoRanDoNotRunAgainAtTheirTime() {
        add("one", at: 1)
        add("also one", at: 1)
        add("two", at: 2)
        timecode.togglePlayPause()
        pass(0.9)
        model.go()
        XCTAssertNil(stage.armed)
        XCTAssertEqual(stage.names, [["one", "also one"]])
        XCTAssertEqual(stage.runs[0].time, time)
        XCTAssertEqual(model.next.map(\.cue.name), ["two"])
        pass(0.5)
        XCTAssertEqual(stage.names.count, 1)
        pass(1)
        XCTAssertEqual(stage.names, [["one", "also one"], ["two"]])
        // Nor after a pause, but going back makes them wait again.
        timecode.restart()
        XCTAssertEqual(model.next.map(\.cue.name), ["one", "also one"])
    }

    func testRunRunsOneCueWhateverItsTime() {
        add("one", at: 1)
        add("off", at: 1, isOn: false)
        model.run(id("off"))
        model.run(id("one"))
        XCTAssertEqual(stage.names, [["off"], ["one"]])
        XCTAssertEqual(mark("one"), .ran)
        timecode.togglePlayPause()
        pass(2)
        XCTAssertEqual(stage.names.count, 2)
    }

    func testUnarmedCuesGoByButGoRunsThem() {
        for second in 1...3 { add("\(second)", at: Double(second)) }
        model.toggleArmed()
        timecode.togglePlayPause()
        pass(1.5)
        XCTAssertEqual(stage.names, [])
        XCTAssertNil(stage.armed)
        XCTAssertEqual(mark("1"), .skipped)
        model.go()
        XCTAssertEqual(stage.names, [["2"]])
        model.toggleArmed()
        pass(2)
        XCTAssertEqual(stage.names, [["2"], ["3"]])
        XCTAssertTrue(defaults.bool(forKey: CueListModel.armedKey))
    }

    func testACueThatCouldNotRunSaysSo() {
        add("bad", at: 1)
        add("late", at: 1)
        stage.failing = ["bad"]
        model.refreshForTesting()
        XCTAssertEqual(model.problems, [id("bad"): "problem"])
        timecode.togglePlayPause()
        pass(1.5)
        XCTAssertEqual(mark("bad"), .failed)
        XCTAssertEqual(mark("late"), .ran)
        stage.failed.send(id("late"))
        XCTAssertEqual(mark("late"), .failed, "its file did not open")
        model.refreshForTesting()
        XCTAssertEqual(model.problems, [:], "past")
    }

    // MARK: Ahead

    func testFilesOpenAheadInTheirOrder() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let cueFile = try CueFile(url: file)
        add("first", at: 20) { $0.file = cueFile }
        add("second", at: 22) { $0.file = cueFile }
        add("other deck", at: 25) { $0.setTarget(.deck(2)); $0.file = cueFile }
        add("current", at: 21)
        XCTAssertEqual(stage.files, [cueFile])
        timecode.togglePlayPause()
        pass(9.9)
        XCTAssertEqual(stage.loads, [])
        pass(0.2)
        XCTAssertEqual(stage.loads, ["first"])
        model.refreshForTesting()
        XCTAssertEqual(model.readiness, [id("first"): .ready])
        XCTAssertEqual(model.decksWithCueFiles, [1])
        pass(5)
        XCTAssertEqual(stage.loads, ["first", "other deck"], "the first deck is still to play its first file")
        pass(5)
        XCTAssertEqual(stage.loads.count, 2, "nor before it played on")
        stage.canLoadAhead = false
        pass(1)
        XCTAssertGreaterThan(stage.loads.filter { $0 == "second" }.count, 1, "asked again until it may")
        // Going back opens it again.
        stage.canLoadAhead = true
        timecode.locate(to: Timecode(seconds: 15, rate: .fps60))
        XCTAssertEqual(stage.loads.last, "other deck")
        XCTAssertEqual(stage.loads.dropLast().last, "first")
    }

    func testADeckKeepsTheFileALaterCuePlays() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let cueFile = try CueFile(url: file)
        add("load", at: 5) { $0.setKind(.load); $0.file = cueFile }
        add("load again", at: 40) { $0.setKind(.load); $0.file = cueFile }
        add("play", at: 60)
        add("by hand", at: 60) { $0.setTarget(.deck(2)) }
        timecode.togglePlayPause()
        pass(4)
        XCTAssertEqual(model.decksWithCueFiles, [], "nothing is there yet")
        pass(2)
        XCTAssertEqual(model.decksWithCueFiles, [1], "long before it plays; deck 2 has no file from a cue")
        pass(55)
        XCTAssertEqual(model.decksWithCueFiles, [], "it played")
    }

    func testWhatStillRunsBeforeAFileIsToldWithIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let cueFile = try CueFile(url: file)
        add("gone by", at: 1) { $0.setTarget(.master) }
        add("fade", at: 5) { $0.setTarget(.master) }
        add("off", at: 6, isOn: false) { $0.setTarget(.master) }
        add("play", at: 11) { $0.file = cueFile }
        add("together", at: 11) { $0.setTarget(.master) }
        timecode.togglePlayPause()
        pass(1.5)
        XCTAssertEqual(stage.loads, ["play"])
        XCTAssertEqual(stage.before, ["fade"])
    }

    func testNothingOpensWhileUnarmedOrPaused() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let cueFile = try CueFile(url: file)
        add("one", at: 5) { $0.file = cueFile }
        pass(1)
        model.toggleArmed()
        timecode.togglePlayPause()
        pass(1)
        XCTAssertEqual(stage.loads, [])
        model.toggleArmed()
        XCTAssertEqual(stage.loads, ["one"])
    }

    // MARK: Editing

    func testACueAddedAsTimeRunsIsPast() {
        timecode.togglePlayPause()
        pass(3.004)
        let added = model.addCue()
        XCTAssertEqual(model.cues.map(\.cue.time), [3])
        XCTAssertEqual(model.progress.marks[added], .skipped)
        pass(1)
        XCTAssertEqual(stage.names, [])
        // Moved past the time it waits; moved back it does not run.
        model.editCue(added) { $0.time = 5 }
        XCTAssertNil(model.progress.marks[added])
        model.editCue(added) { $0.time = 2 }
        XCTAssertEqual(model.progress.marks[added], .skipped)
        XCTAssertEqual(stage.names, [])
    }

    func testACueAddedWhilePausedRunsWithPlay() {
        timecode.togglePlayPause()
        pass(3.004)
        timecode.togglePlayPause()
        model.addCue()
        XCTAssertEqual(stage.names, [])
        timecode.togglePlayPause()
        XCTAssertEqual(stage.names.count, 1)
    }

    func testACopyOfACueThatRanDoesNotRun() throws {
        add("one", at: 1)
        timecode.togglePlayPause()
        pass(1.5)
        let copy = try XCTUnwrap(model.duplicateCue(id("one")))
        pass(1)
        XCTAssertEqual(stage.names, [["one"]])
        XCTAssertEqual(model.progress.marks[copy], .ran)
        model.deleteCue(copy)
        XCTAssertEqual(model.cues.count, 1)
    }

    func testAnEditTakesBackWhatIsArmed() {
        add("one", at: 1)
        timecode.togglePlayPause()
        pass(0.9)
        XCTAssertEqual(stage.armed?.names, ["one"])
        model.editCue(id("one")) { $0.time = 1.05 }
        XCTAssertEqual(stage.armed!.time, 1001.05, accuracy: 1e-6)
        model.editCue(id("one")) { $0.isOn = false }
        XCTAssertNil(stage.armed)
        pass(1)
        XCTAssertEqual(stage.names, [])
    }

    // MARK: Lists

    func testAnotherListStartsFromWhereTheTimeIs() throws {
        add("one", at: 1)
        let first = model.list.id
        timecode.togglePlayPause()
        pass(1.5)
        try model.addList(named: "Second")
        XCTAssertTrue(model.cues.isEmpty)
        add("two", at: 2)
        add("early", at: 1)
        XCTAssertEqual(mark("early"), .skipped)
        pass(1)
        XCTAssertEqual(stage.names, [["one"], ["two"]])
        model.selectList(first)
        XCTAssertEqual(mark("one"), .skipped)
        XCTAssertThrowsError(try model.renameList(to: " second "))
        try model.renameList(to: "Opening")
        FXStorage.flush()
        make()
        XCTAssertEqual(model.list.name, "Opening")
        XCTAssertEqual(model.library.lists.map(\.name), ["Opening", "Second"])
        model.deleteList()
        XCTAssertEqual(model.list.name, "Second")
        model.deleteList()
        XCTAssertEqual(model.library.lists.count, 1)
        XCTAssertTrue(model.cues.isEmpty)
    }

    /// The timer itself, on the real clock.
    func testTheTimerRunsACueAtItsTime() async throws {
        let clock = TimecodeClock()
        timecode = TimecodeModel(clock: clock, midi: nil, defaults: defaults)
        model = CueListModel(library: CueListLibrary(url: url), timecode: timecode, stage: stage, midi: nil, defaults: defaults)
        add("soon", at: 0.4)
        // A loaded machine wakes it late now and then: the best of a few runs counts.
        var best = CFTimeInterval.infinity
        for _ in 0..<4 where best >= 0.1 {
            var late: CFTimeInterval?
            let ran = expectation(description: "ran")
            let subscription = model.didRun.sink { [stage] _ in
                late = CACurrentMediaTime() - stage!.runs.last!.time
                ran.fulfill()
            }
            timecode.togglePlayPause()
            await fulfillment(of: [ran], timeout: 3)
            subscription.cancel()
            let lateBy = try XCTUnwrap(late)
            XCTAssertGreaterThanOrEqual(lateBy, -1e-4)
            best = min(best, lateBy)
            timecode.togglePlayPause()
            timecode.restart()
        }
        XCTAssertLessThan(best, 0.1)
        print("[Cue List] the timer was late by \(best * 1000) ms")
    }
}
