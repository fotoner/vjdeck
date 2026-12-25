import AppKit
import Combine
import Foundation
import QuartzCore

/// The Cue List: runs the selected list's cues as the app's timecode reaches them, with its window
/// open or closed. It has no clock of its own: it follows `TimecodeModel`'s, on which each list
/// says whether it runs on Generated or on Time of Day.
///
/// A timer wakes it for the next thing to do. Whenever it looks, everything whose time went by
/// since it last looked runs, so a busy main thread makes a cue late but never leaves one out.
@MainActor
final class CueListModel {
    nonisolated static let armedKey = "cueListArmed"
    nonisolated static let lockedKey = "cueListLocked"

    /// How long before their time the renderers get what cues change (`CueStaging.arm`).
    static let armLead: CFTimeInterval = 0.25
    /// The longest it waits to look again while time runs.
    private static let longestWait: CFTimeInterval = 0.5
    /// How often it looks whether the cues' files are there while time runs.
    private static let fileCheckInterval: CFTimeInterval = 5
    /// Time of Day is off its course by this much when it is set, not only corrected.
    private static let jump: Double = 1

    let library: CueListLibrary
    let timecode: TimecodeModel
    let midi: MIDIViewModel?
    private let stage: CueStaging
    private let defaults: UserDefaults
    private let now: () -> CFTimeInterval

    /// Whether cues run at their time. `go` and `run` do either way.
    private(set) var isArmed: Bool
    /// Whether the list is kept from edits. The model does not check: the window does.
    private(set) var isLocked: Bool
    private(set) var cues: [TimedCue] = []
    private(set) var progress = CueProgress()
    /// Why cues would not work, for those that still wait.
    private(set) var problems: [UUID: String] = [:]
    private(set) var readiness: [UUID: CueReadiness] = [:]
    /// Sent after anything above changed, or the list.
    let changes = PassthroughSubject<Void, Never>()
    /// The cues that just ran, for the window to light up.
    let didRun = PassthroughSubject<Set<UUID>, Never>()

    /// When `progress` was last brought up to date; nil while the timecode is not the list's.
    private var followedAt: CFTimeInterval?
    private var armed: Set<UUID> = []
    /// Cues whose file was opened ahead, or is on its way, since they last waited.
    private var loadedAhead: Set<UUID> = []
    private var filesCheckedAt: CFTimeInterval = -.infinity
    private var timer: DispatchSourceTimer?
    private var needsRefresh = false
    /// Something other than `problems` and `readiness` changed too.
    private var hasChanges = false
    private var subscriptions: Set<AnyCancellable> = []

    var list: CueList { library.selected }

    init(library: CueListLibrary, timecode: TimecodeModel, stage: CueStaging, midi: MIDIViewModel?,
         defaults: UserDefaults = .standard, now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }) {
        self.library = library
        self.timecode = timecode
        self.stage = stage
        self.midi = midi
        self.defaults = defaults
        self.now = now
        isArmed = defaults.object(forKey: Self.armedKey) as? Bool ?? true
        isLocked = defaults.bool(forKey: Self.lockedKey)

        timecode.events.sink { [weak self] in self?.timecodeDid($0) }.store(in: &subscriptions)
        timecode.$rate.dropFirst().sink { [weak self] _ in self?.setNeedsRefresh() }.store(in: &subscriptions)
        stage.changes.sink { [weak self] in self?.setNeedsRefresh(hasChanges: false) }.store(in: &subscriptions)
        stage.chainChanges.sink { [weak self] in self?.setNeedsRefresh() }.store(in: &subscriptions)
        stage.failures.sink { [weak self] id in
            guard let self, self.progress.marks[id] == .ran else { return }
            self.progress.mark(id, .failed)
            self.changes.send()
        }.store(in: &subscriptions)

        if let midi {
            midi.onAction = { [weak self, weak midi] action in
                switch action {
                case .cueArmed: self?.toggleArmed()
                case .cueGo: self?.go()
                case .restart: self?.restart(at: midi?.currentInputTime)
                default: break
                }
            }
            midi.onFeedbackSyncRequested = { [weak self, weak midi] in
                guard let self else { return }
                midi?.updateFeedback(action: .cueArmed, isOn: self.isArmed)
            }
            midi.updateFeedback(action: .cueArmed, isOn: isArmed)
            midi.onValueRequested = { [weak self] action, _ in
                action == .cueArmed ? self.map { $0.isArmed ? 1 : 0 } : nil
            }
            AppControls.shared.add(midi)
        }
        listDidChange()
        land()
        update()
    }

    // MARK: - Reading

    /// Whether the timecode is the one the list runs on.
    var isOnItsSource: Bool { timecode.source == list.source }
    /// Whether the list's time goes on now.
    var isMoving: Bool { isOnItsSource && (list.source == .timeOfDay || timecode.isRunning) }
    /// The decks whose file is there for a cue still to come: opened ahead for a Play cue that runs
    /// soon, or put there by a cue that ran, for a later one that plays what the deck has.
    var decksWithCueFiles: Set<Int> {
        guard isOnItsSource else { return [] }
        var decks: Set<Int> = []
        var filled: Set<Int> = []
        for timed in cues {
            let cue = timed.cue
            guard case .deck(let number) = cue.target else { continue }
            if readiness[cue.id] != nil { decks.insert(number) }
            if cue.kind.usesFile, cue.file != nil {
                if progress.marks[cue.id] == .ran { filled.insert(number) }
            } else if cue.kind == .play || cue.kind == .hotCue, progress.isWaiting(timed), filled.contains(number) {
                decks.insert(number)
            }
        }
        return decks
    }
    /// The next cues to run, all of one time.
    var next: [TimedCue] { isOnItsSource ? progress.next(in: cues) : [] }

    /// Where `progress` is at `time`, and whether time jumped to there. Time of Day comes without
    /// its date: it is taken to go on from where it was last seen.
    private func position(at time: CFTimeInterval) -> (position: Double, jumped: Bool) {
        let reading = timecode.clock.reading(at: time)
        guard list.source == .timeOfDay else { return (reading.seconds, false) }
        let offset = list.offset(of: reading.seconds)
        guard let followedAt else { return (offset, true) }
        let expected = progress.position + time - followedAt
        let day = Timecode.secondsPerDay
        let difference = (offset - expected) - day * ((offset - expected) / day).rounded()
        return (expected + difference, abs(difference) > Self.jump)
    }

    // MARK: - Following the timecode

    /// When the timecode was last set, started or paused.
    private var changedAt: CFTimeInterval?

    private func timecodeDid(_ event: TimecodeModel.Event) {
        switch event {
        case .willChange(let time):
            changedAt = time
            // What was due before it changes runs first.
            if isMoving { follow(to: time) }
        case .startedOrPaused:
            disarm()
            guard isOnItsSource else { break }
            // From a start: a cue right where it stood. To a pause: what the last frames showed.
            flow(at: now())
        case .jumped:
            // As of the jump: by now time has gone on past a cue right where it landed.
            land(at: changedAt)
        }
        update()
    }

    /// Takes the time as it was at `landing` (now when nil), wherever it was before, and goes on from there.
    private func land(at landing: CFTimeInterval? = nil) {
        disarm()
        loadedAhead = []
        followedAt = nil
        if isOnItsSource {
            let time = now()
            let landing = min(landing ?? time, time)
            progress.land(at: position(at: landing).position, cues: cues)
            followedAt = landing
            if isMoving { flow(at: time) }
        }
        setNeedsRefresh()
    }

    private func follow(to time: CFTimeInterval) {
        guard isMoving else { return }
        if position(at: time).jumped { land() } else { flow(at: time) }
    }

    private func flow(at time: CFTimeInterval) {
        let position = position(at: time).position
        let marks = progress.marks
        let due = progress.flow(to: position, cues: cues, isArmed: isArmed)
        followedAt = max(followedAt ?? time, time)
        var index = 0
        while index < due.count {
            // Those of one time together.
            let group = due[index...].prefix { $0.position <= due[index].position + CueProgress.tolerance }
            run(group.map(\.cue), at: time - max(0, position - due[index].position))
            index += group.count
        }
        if progress.marks != marks {
            loadedAhead.formIntersection(cues.filter(progress.isWaiting).map(\.cue.id))
            setNeedsRefresh()
        }
    }

    private func run(_ cues: [Cue], at time: CFTimeInterval) {
        guard !cues.isEmpty else { return }
        if armed != Set(cues.map(\.id)) { disarm() }
        armed = []
        for id in stage.run(cues, at: time) { progress.mark(id, .failed) }
        didRun.send(Set(cues.map(\.id)))
    }

    private func disarm() {
        guard !armed.isEmpty else { return }
        armed = []
        stage.disarm()
    }

    /// Looks what is due, gets ready what is next, and sets the timer for the one after.
    private func update() {
        let time = now()
        follow(to: time)
        timer?.cancel()
        timer = nil
        guard isMoving, !cues.isEmpty else { return }
        let position = progress.position
        var wait = Self.longestWait
        func wake(in seconds: Double) { wait = min(wait, max(seconds, 0)) }
        wake(in: progress.endOfDay - position)
        // Also a cue that will only be passed: it dims.
        if let first = cues.first(where: { progress.marks[$0.cue.id] == nil }) {
            wake(in: progress.position(of: first.offset) - position)
        }
        let next = next
        if isArmed, let first = next.first {
            let left = progress.position(of: first.offset) - position
            if left > Self.armLead {
                wake(in: left - Self.armLead)
            } else if armed.isEmpty {
                armed = Set(next.map(\.cue.id))
                stage.arm(next.map(\.cue), at: time + left)
            }
        }
        if isArmed {
            for timed in cues where progress.isWaiting(timed) && timed.cue.kind == .play && timed.cue.file != nil
                && !loadedAhead.contains(timed.cue.id) {
                let left = progress.position(of: timed.offset) - position - list.loadAhead
                guard left <= 0 else {
                    wake(in: left)
                    break
                }
                // The deck first does what comes before.
                let earlier = cues.filter { $0.offset < timed.offset && progress.isWaiting($0) }.map(\.cue)
                let isTaken = earlier.contains {
                    $0.target == timed.cue.target && ($0.kind.usesFile || $0.kind == .hotCue)
                }
                if !isTaken, stage.loadAhead(timed.cue, after: earlier) { loadedAhead.insert(timed.cue.id) }
                setNeedsRefresh()
            }
        }
        if time - filesCheckedAt >= Self.fileCheckInterval {
            filesCheckedAt = time
            stage.checkFiles()
        }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + max(0, wait - (now() - time)), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.update() } }
        timer.resume()
        self.timer = timer
    }

    #if VJDECK_TESTING
    /// What the timer does, for tests that set the time.
    func updateForTesting() { update() }
    func refreshForTesting() { refresh() }
    #endif

    // MARK: - Problems

    /// Once for all that changes in one turn of the main thread.
    private func setNeedsRefresh(hasChanges: Bool = true) {
        if hasChanges { self.hasChanges = true }
        guard !needsRefresh else { return }
        needsRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsRefresh else { return }
            self.refresh()
        }
    }

    private func refresh() {
        needsRefresh = false
        var problems: [UUID: String] = [:]
        var readiness: [UUID: CueReadiness] = [:]
        var earlier: [Cue] = []
        // One pass over the cues, a time at a time: a moving fader comes here at every step.
        var presets: [CueTarget: [Cue]] = [:]
        let coming = cues.filter { $0.cue.isOn && (!isOnItsSource || progress.isWaiting($0)) }
        var start = 0
        while start < coming.count {
            let group = coming[start...].prefix { $0.offset <= coming[start].offset + CueProgress.tolerance }
            start = group.endIndex
            // A preset loads before the effects of its time turn, wherever it is in the list.
            for timed in group where timed.cue.kind == .preset { presets[timed.cue.target, default: []].append(timed.cue) }
            let overridden = Cue.overridden(in: group.map(\.cue))
            for timed in group {
                let isNear = isMoving && isArmed && timed.offset - progress.offset <= list.loadAhead
                let before = timed.cue.switchesEffects ? presets[timed.cue.target] ?? [] : earlier
                problems[timed.cue.id] = stage.problem(for: timed.cue, after: before, isNear: isNear)
                    ?? (overridden.contains(timed.cue.id) ? "Overridden by a later cue" : nil)
                if isNear, problems[timed.cue.id] == nil { readiness[timed.cue.id] = stage.readiness(of: timed.cue) }
                earlier.append(timed.cue)
            }
        }
        // The decks and Master send much that changes nothing here, such as a moving fader.
        guard hasChanges || problems != self.problems || readiness != self.readiness else { return }
        hasChanges = false
        self.problems = problems
        self.readiness = readiness
        changes.send()
    }

    /// The effects the cue can turn on or off: those its chain has by then, after the presets that
    /// load on it before, or with it. For a cue that waits, as `refresh` has them.
    func effects(for id: UUID) -> [CueEffect] {
        guard let timed = cues.first(where: { $0.cue.id == id }), case .effects(let scope) = timed.cue.target else { return [] }
        let onlyWaiting = isOnItsSource && progress.isWaiting(timed)
        let presets = cues.filter {
            $0.cue.kind == .preset && $0.cue.target == timed.cue.target && $0.cue.isOn
                && $0.offset <= timed.offset + CueProgress.tolerance && (!onlyWaiting || progress.isWaiting($0))
        }
        return stage.effects(in: scope, after: presets.map(\.cue))
    }

    // MARK: - Running by hand

    func toggleArmed() {
        update()
        isArmed.toggle()
        defaults.set(isArmed, forKey: Self.armedKey)
        midi?.updateFeedback(action: .cueArmed, isOn: isArmed)
        disarm()
        update()
        setNeedsRefresh()
    }

    /// Runs the next cues now. They do not run again at their time.
    func go() {
        update()
        runNow(next.map(\.cue))
    }

    /// Runs one cue now, whatever its time and checkbox.
    func run(_ id: UUID) {
        update()
        runNow(cues.filter { $0.cue.id == id }.map(\.cue))
    }

    /// Back to the start: every cue waits again. The Timecode goes there too, running on if it was
    /// running, or it would run them all on its way. Time of Day can't: only the cues still to come
    /// today wait again. `time`: when the press's input arrived (now when nil).
    func restart(at time: CFTimeInterval? = nil) {
        guard isOnItsSource else { return }
        if timecode.canControl {
            timecode.restart(at: time)
        } else {
            // What is due runs first. Where it is by then keeps its day, and with it what became of
            // the cues that went by.
            update()
            disarm()
            loadedAhead = []
            progress.land(at: progress.position, cues: cues)
            update()
            setNeedsRefresh()
        }
    }

    private func runNow(_ cues: [Cue]) {
        guard !cues.isEmpty else { return }
        for cue in cues { progress.mark(cue.id, .ran) }
        loadedAhead.subtract(cues.map(\.id))
        run(cues, at: now())
        update()
        setNeedsRefresh()
    }

    // MARK: - Editing

    func toggleLocked() {
        isLocked.toggle()
        defaults.set(isLocked, forKey: Self.lockedKey)
        changes.send()
    }

    /// The timecode's frame now, for a cue to be put at.
    var currentTime: Double { timecode.clock.timecode(at: now()).seconds }

    /// Adds a cue at the timecode's time. While that goes on the cue is past already.
    @discardableResult
    func addCue() -> UUID {
        let cue = Cue(time: currentTime)
        edit({ $0.cues.append(cue) }, then: { place(cue.id) })
        return cue.id
    }

    @discardableResult
    func duplicateCue(_ id: UUID) -> UUID? {
        guard let index = list.cues.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = list.cues[index]
        copy.id = UUID()
        // It goes by at once where the first did.
        edit({ $0.cues.insert(copy, at: index + 1) }, then: { progress.mark(copy.id, progress.marks[id]) })
        return copy.id
    }

    func deleteCue(_ id: UUID) {
        edit({ $0.cues.removeAll { $0.id == id } }, then: { progress.mark(id, nil) })
    }

    func editCue(_ id: UUID, _ change: (inout Cue) -> Void) {
        guard let index = list.cues.firstIndex(where: { $0.id == id }) else { return }
        let time = list.cues[index].time
        edit({ change(&$0.cues[index]) }, then: { if list.cues[index].time != time { place(id) } })
    }

    func setSource(_ source: TimecodeSource) { edit({ $0.source = source }, then: startOver) }
    func setDayStart(_ seconds: Double) { edit({ $0.dayStart = seconds }, then: startOver) }
    func setLoadAhead(_ seconds: Double) { edit { $0.loadAhead = seconds } }

    private func edit(_ change: (inout CueList) -> Void, then settle: () -> Void = {}) {
        // What is due by the list as it was runs first.
        update()
        var changed = list
        change(&changed)
        guard changed != list else { return }
        library.update(changed)
        listDidChange()
        settle()
        update()
    }

    private func listDidChange() {
        disarm()
        loadedAhead = []
        cues = list.ordered
        stage.follow(Set(cues.compactMap { $0.cue.kind.usesFile ? $0.cue.file : nil }))
        setNeedsRefresh()
    }

    /// A cue put at a time that went by does not run. Paused, it does from the frame shown.
    private func place(_ id: UUID) {
        guard let timed = cues.first(where: { $0.cue.id == id }) else { return }
        progress.place(timed, frame: isMoving ? nil : list.offset(of: currentTime))
    }

    private func startOver() {
        progress = CueProgress()
        land()
    }

    // MARK: - Lists

    func selectList(_ id: UUID) { changeList { library.select(id) } }
    func addList(named name: String) throws { try changeList { try library.add(named: name, source: timecode.source) } }
    /// Adds cues from a file as a list of their own, set as this one is.
    func importList(named name: String, cues: [Cue]) {
        var imported = CueList(name: name, source: list.source, cues: cues)
        imported.dayStart = list.dayStart
        imported.loadAhead = list.loadAhead
        changeList { library.add(imported) }
    }
    func deleteList() { changeList { library.delete(library.selectedID) } }

    func renameList(to name: String) throws {
        try library.rename(library.selectedID, to: name)
        changes.send()
    }

    // MARK: - Layouts

    var layoutState: LayoutState.CueLists {
        .init(lists: library.lists, selected: library.selectedID, isArmed: isArmed, isLocked: isLocked)
    }

    /// Replaces every list with a layout's. Cues whose time went by already do not run.
    func restore(_ saved: LayoutState.CueLists) {
        disarm()
        library.replaceAll(with: saved.lists, selecting: saved.selected)
        isLocked = saved.isLocked
        defaults.set(isLocked, forKey: Self.lockedKey)
        isArmed = saved.isArmed
        defaults.set(isArmed, forKey: Self.armedKey)
        midi?.updateFeedback(action: .cueArmed, isOn: isArmed)
        listDidChange()
        startOver()
        update()
    }

    private func changeList(_ change: () throws -> Void) rethrows {
        update()
        let id = library.selectedID
        try change()
        guard library.selectedID != id else { return }
        listDidChange()
        startOver()
        update()
    }
}
