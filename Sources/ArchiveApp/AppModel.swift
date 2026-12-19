import AppKit
import ArchiveCore
import Foundation
import Observation
import Photos
import ServiceManagement

/// What came of picking a folder.
enum PickResult: Equatable {
    case done
    case cancelled
    /// Not without Pro: show the pitch (`ProState.pitch`).
    case needsPro
    /// Not allowed; the text says why.
    case refused(String)
}

/// Everything the app's views read, and the one owner of the engine. All engine work (a
/// run, a presence check, applying new settings) goes through one queue of jobs, so a run
/// never starts while another is going and the engine is never replaced mid-run.
@MainActor
@Observable
final class AppModel {
    /// How often the app looks at whether a check is due (see `DisplayRules.checkDue`).
    static let presenceInterval: Duration = .seconds(60)
    static let reminderCheckInterval: TimeInterval = 15 * 60
    /// How long the settings must stay unchanged before the engine is rebuilt for them, so
    /// a few switches flipped in a row rebuild it once.
    static let settleTime: Duration = .milliseconds(800)

    /// Whether Pro is unlocked, its price, and buying it. A purchase or a refund
    /// mid-session changes it, and the engine is rebuilt (see `proFlipped`).
    let pro: ProState
    var isPro: Bool { pro.isPro }

    private(set) var settings: AppSettings
    /// The engine's statuses, as last read.
    private(set) var statuses: [DestinationID: ArchiveStatus] = [:]
    private(set) var reports: [DestinationID: DestinationReport] = [:]
    private(set) var presence: [DestinationID: Presence] = [:]
    /// Problems at each destination from sources still copied: the menu bar icon counts
    /// only these, and the Problems window lists only these.
    private(set) var activeProblemCounts: [DestinationID: Int] = [:]
    private var needsLookCounts: [DestinationID: Int] = [:]
    private(set) var phase: RunPhase = .idle
    var isRunning: Bool { phase != .idle }
    /// "Check everything" was asked for during a run; it starts when the run ends.
    private(set) var fullQueued = false
    /// Set when the app can't work at all (the ledger couldn't be opened).
    private(set) var startupError: String?
    private(set) var photosAccess: PHAuthorizationStatus
    /// The destination whose problems the Problems window shows, and the list.
    private(set) var problemsDestination: DestinationID?
    private(set) var problems: [ItemProblem] = []
    /// While the list is read from the ledger (which can wait behind a long scan).
    private(set) var problemsLoading = false
    /// The settings tab to show when the settings window opens or comes forward (Needs a
    /// look leads there); the window takes it and clears it.
    var settingsTabWanted: SettingsTab?

    let log: ActivityLog
    private let notifier = Notifier()
    private let ledger: Ledger?
    /// Held while this copy of the app runs.
    @ObservationIgnored private var instanceLock: InstanceLock?
    @ObservationIgnored private var engine: Engine?
    @ObservationIgnored private var resolver: BookmarkResolver!
    @ObservationIgnored private var sourceAccess: SourceAccess
    @ObservationIgnored private var awake: AwakeClock
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var jobs = 0
    @ObservationIgnored private var runPending = false
    /// New settings wait for a rebuild (settling, or queued).
    @ObservationIgnored private var rebuildPending = false
    /// The rebuild is in the queue of jobs and hasn't started.
    @ObservationIgnored private var rebuildQueued = false
    @ObservationIgnored private let rebuildSettle = Coalescer(delay: AppModel.settleTime)
    /// The latest disk floor handed to the engine, in order.
    @ObservationIgnored private var floorUpdate: Task<Void, Never>?
    @ObservationIgnored private let floorSettle = Coalescer(delay: AppModel.settleTime)
    /// The disk floor was lowered during a run: if a destination is still paused for low
    /// disk when it ends, a run follows (the engine tries again within a run only while
    /// its copying is going, not while it waits for the scans).
    @ObservationIgnored private var floorRetryQueued = false
    /// A run that is going should stop after its current file (new settings are waiting).
    @ObservationIgnored private var stopWanted = false
    /// When each destination was last looked for.
    @ObservationIgnored private var lastChecks: [DestinationID: Date] = [:]
    /// A run stopped or held back by new settings, started again after them (true: full).
    @ObservationIgnored private var rerunAfterRebuild: Bool?
    @ObservationIgnored private var notices = AttentionNotices()
    @ObservationIgnored private var savedSettings: Data?
    /// False when `settings.json` is there but couldn't be used: saving would replace it.
    @ObservationIgnored private var canSaveSettings = true
    @ObservationIgnored private var lastReminderCheck: Date?
    @ObservationIgnored private var loginStatusTick = 0

    init(entitlements: any Entitlements = FreeEntitlements()) {
        // Before any of the app's files is touched.
        DemoMode.checkFilesAreTemporary()
        pro = ProState(entitlements)
        let log = ActivityLog(url: AppFiles.log)
        self.log = log
        #if DEBUG
        let demo = DemoMode.isOn ? DemoState(now: DemoMode.now ?? Date()) : nil
        let loaded = demo.map { SettingsFile.Loaded(settings: $0.settings, canSave: true) } ?? AppFiles.loadSettings(log: log)
        #else
        let loaded = AppFiles.loadSettings(log: log)
        #endif
        settings = loaded.settings
        canSaveSettings = loaded.canSave
        // Settings that are there but couldn't be used: nothing is copied (see `startRun`).
        startupError = loaded.problem
        awake = AppFiles.loadAwakeClock()
        photosAccess = DemoMode.isOn ? .authorized : PHPhotoLibrary.authorizationStatus(for: .readWrite)
        sourceAccess = SourceAccess(log: log)
        if DemoMode.isOn {
            // No ledger, so no engine is ever built: nothing is read, copied or checked.
            ledger = nil
        } else {
            do {
                try AppFiles.createSupportDirectory()
                // Before the ledger is opened: two copies must never copy at once.
                guard let lock = try InstanceLock(url: AppFiles.instanceLock) else { Self.quitAsAlreadyRunning() }
                instanceLock = lock
                ledger = try Ledger(url: AppFiles.ledger)
            } catch {
                ledger = nil
                let message = error as? LedgerError == .newerVersion
                    ? LedgerError.newerVersion.localizedDescription
                    : "DewPoint couldn't open its list of copies, so it won't copy anything: \(error)"
                // In place of any settings problem: nothing is copied either way.
                startupError = message
                log.write(message)
            }
        }
        resolver = BookmarkResolver(
            log: { line in log.write(line) },
            bookmarkRefreshed: { [weak self] id, data in
                Task { @MainActor in self?.renewDestinationBookmark(id, data) }
            },
            latePresent: { [weak self] id in
                Task { @MainActor in self?.destinationAnsweredLate(id) }
            })
        log.write("DewPoint \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") started"
                  + (settings.setupDone ? "" : ", not set up yet"))

        observeSleepAndQuit()
        pro.onFlip = { [weak self] isPro in self?.proFlipped(isPro) }
        #if DEBUG
        if let demo {
            show(demo)
            return
        }
        #endif
        if settings.setupDone { reconfigure(settle: false) }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.presenceInterval)
                guard let self else { return }
                self.checkIfIdle()
            }
        }
    }

    /// Another copy of DewPoint holds the lock: say so and quit, touching nothing.
    private static func quitAsAlreadyRunning() -> Never {
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "DewPoint is already running."
        alert.addButton(withTitle: "OK")
        alert.runModal()
        exit(0)
    }

    // MARK: What the menu shows

    /// The destinations copied to (without Pro, only the first).
    var activeDestinations: [Destination] {
        settings.setupDone ? ProLimits.usableDestinations(settings.destinations, isPro: isPro) : []
    }

    func isActive(_ destination: Destination) -> Bool {
        activeDestinations.contains { $0.id == destination.id }
    }

    /// The status to show (see `DisplayRules.status`).
    func displayStatus(for destination: Destination) -> ArchiveStatus? {
        DisplayRules.status(engine: statuses[destination.id], presence: presence[destination.id], phase: phase,
                            destinationName: destination.name, lastSeen: settings.lastSeen[destination.id])
    }

    func statusText(for destination: Destination, now: Date = .now) -> String {
        guard let status = displayStatus(for: destination) else { return "Not checked yet" }
        return StatusWords.text(status, destination: destination.name,
                                lastSeen: settings.lastSeen[destination.id], now: now,
                                needsLook: needsLookCount(for: destination.id) > 0)
    }

    func lastCheckedText(for destination: Destination, now: Date = .now) -> String {
        StatusWords.lastChecked(settings.lastChecked[destination.id], now: now)
    }

    /// Problems at a destination from sources still copied, as the Problems window lists them.
    func problemCount(for destination: DestinationID) -> Int {
        activeProblemCounts[destination] ?? 0
    }

    /// Those that need a look, as the header counts them; the rest are only tried again.
    func needsLookCount(for destination: DestinationID) -> Int {
        needsLookCounts[destination] ?? 0
    }

    /// Where the header's Needs a look leads (see `DisplayRules.attentionFix`); nil when it
    /// leads nowhere, and the destination's row says what to do.
    var attentionFix: AttentionFix? {
        guard overallState == .needsAttention, startupError == nil else { return nil }
        return DisplayRules.attentionFix(activeDestinations.map {
            (id: $0.id, name: $0.name, status: displayStatus(for: $0), problems: needsLookCount(for: $0.id))
        }, scopes: settings.activeScopes(isPro: isPro))
    }

    var overallState: OverallState {
        // Nothing can be copied: the menu says why.
        if startupError != nil { return .needsAttention }
        guard settings.setupDone else { return .notSetUp }
        let active = activeDestinations
        let hasProblems = active.contains { d in
            needsLookCount(for: d.id) > 0 || reports[d.id]?.checksumsError != nil
        }
        return StatusWords.overall(active.map(displayStatus(for:)), hasProblems: hasProblems)
    }

    #if DEBUG
    /// Demo mode: the made-up statuses, as if a run were copying to the first destination.
    private func show(_ demo: DemoState) {
        statuses = demo.statuses
        reports = demo.reports
        presence = demo.presence
        activeProblemCounts = demo.reports.mapValues(\.problemCount)
        needsLookCounts = activeProblemCounts
        phase = .copying
        log.write("Demo mode: files in \(DemoMode.folder?.path ?? "")")
        if let folder = DemoShots.folder {
            Task {
                await DemoShots.render(self, to: folder)
                exit(0)
            }
        }
    }
    #endif

    // MARK: Runs

    func backUpNow() {
        startRun(full: false, reason: "Back up now")
    }

    func checkEverything() {
        startRun(full: true, reason: "Check everything")
    }

    #if DEBUG
    /// For testing: the minute's presence check now, and a run whatever the schedule.
    func runNowForTesting() {
        log.write("Run now (debug)")
        lastReminderCheck = nil
        enqueue { [weak self] in await self?.checkPresence(forceRun: true) }
    }
    #endif

    private func startRun(full: Bool, reason: String) {
        guard settings.setupDone, startupError == nil else { return }
        if runPending {
            if full, !fullQueued {
                fullQueued = true
                log.write("\(reason): asked for during a run, starts when it ends")
            }
            return
        }
        runPending = true
        enqueue { [weak self] in await self?.run(full: full, reason: reason) }
    }

    private func run(full: Bool, reason: String) async {
        defer {
            runPending = false
            if fullQueued {
                fullQueued = false
                floorRetryQueued = false
                startRun(full: true, reason: "Check everything")
            } else if floorRetryQueued {
                floorRetryQueued = false
                if anyPausedForDisk { startRun(full: false, reason: "new disk floor") }
            }
        }
        guard let engine, !stopWanted else {
            // Held back by new settings: started again once they are applied.
            if stopWanted { rerunAfterRebuild = full || (rerunAfterRebuild ?? false) }
            return
        }
        let started = Date()
        settings.lastRun = started
        save()
        phase = .scanning
        log.write("Run started (\(reason)\(full ? ", checking everything" : ""))")
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "DewPoint is copying to your archive")
        // The engine says "checking" before the first poll, so an old "caught up" is never
        // shown once the run has begun; from then on its words are the freshest.
        await engine.showChecking()
        phase = .copying
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll(engine)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Each source is scanned on its own, and copying starts on what is known at once.
        if !stopWanted { await engine.scanAndRun(full: full) }
        poller.cancel()
        ProcessInfo.processInfo.endActivity(activity)
        phase = .idle
        await refresh(from: engine)
        await afterRun(engine, started: started, completed: !stopWanted)
        if stopWanted {
            rerunAfterRebuild = full || (rerunAfterRebuild ?? false)
            log.write("Run stopped for new settings; it starts again after them")
        } else {
            log.write("Run ended")
        }
    }

    /// During a run: the statuses, once a second, and the stop if new settings wait.
    private func poll(_ engine: Engine) async {
        // Asked again each time: a stop that reached the engine before its run began is reset.
        if stopWanted { await engine.stop() }
        await refresh(from: engine)
        // So the icon shows a new problem during the run, not only after it.
        await refreshActiveProblems()
    }

    private func refresh(from engine: Engine) async {
        statuses = await engine.statuses
        reports = await engine.reports
        syncPresence()
        await notifyAttention()
    }

    /// Counts the problems from sources still copied, and those of them that need a look
    /// (which weigh on the menu bar icon).
    private func refreshActiveProblems() async {
        guard let ledger else { return }
        let scopes = Set(settings.activeScopes(isPro: isPro))
        func total(_ byScope: [String: Int]) -> Int {
            byScope.filter { scopes.contains($0.key) }.values.reduce(0, +)
        }
        var counts: [DestinationID: Int] = [:]
        var needLook: [DestinationID: Int] = [:]
        for destination in activeDestinations {
            let id = destination.id
            let (all, look) = await Task.detached {
                ((try? ledger.problemCountsByScope(for: id)) ?? [:], (try? ledger.needsLookCountsByScope(for: id)) ?? [:])
            }.value
            counts[id] = total(all)
            needLook[id] = total(look)
        }
        activeProblemCounts = counts
        needsLookCounts = needLook
    }

    /// A run finds out whether each destination is there sooner than the minute's check
    /// (which waits while a run goes), so its statuses update the presence shown.
    private func syncPresence() {
        for destination in activeDestinations {
            guard let found = DisplayRules.presence(from: statuses[destination.id]),
                  presence[destination.id] != found else { continue }
            if presence[destination.id] != nil { log.write("\(destination.name): \(Self.describe(found))") }
            presence[destination.id] = found
            lastChecks[destination.id] = Date()
        }
    }

    private func afterRun(_ engine: Engine, started: Date, completed: Bool) async {
        for (id, seen) in await engine.lastSeen where seen > (settings.lastSeen[id] ?? .distantPast) {
            settings.lastSeen[id] = seen
        }
        let finished = Date()
        let engineSeen = await engine.lastSeen
        for destination in activeDestinations
        where completed && DisplayRules.reached(lastSeen: engineSeen[destination.id], runStarted: started) {
            settings.lastChecked[destination.id] = finished
        }
        settings.fullChecksDone(await engine.fullChecksDone, byCurrentEngine: self.engine === engine && !rebuildPending)
        save()
        await refreshActiveProblems()
        guard let ledger else { return }
        var anyCaughtUp = false
        for destination in activeDestinations {
            // Only failed items left still means the run got to the end: the ledger is backed up.
            if case .copiedAllBut = statuses[destination.id] { anyCaughtUp = true }
            guard case .caughtUp = statuses[destination.id] else { continue }
            anyCaughtUp = true
            let id = destination.id
            let scopes = Set(settings.activeScopes(isPro: isPro))
            let facts = await Task.detached { () -> (lastCopy: Date?, pending: Int)? in
                guard let stats = try? ledger.stats(for: id) else { return nil }
                // A copy that couldn't be read back is not safe yet, whatever the status says.
                let unreadable = (try? ledger.unreadableCount(for: id, scopes: scopes)) ?? 0
                return (lastCopy: (try? ledger.lastCopy(for: id)) ?? nil, pending: stats.pending + unreadable)
            }.value
            guard let facts else { continue }
            let copied = (facts.lastCopy ?? .distantPast) >= started ? 1 : 0
            if Reminders.caughtUpDue(copiedThisRun: copied, pendingAfter: facts.pending) {
                await notify(Reminders.caughtUp(destinationName: destination.name).text)
            }
        }
        // At most once a day (see LedgerBackups.isDue).
        if anyCaughtUp { await backUpLedger(ledger) }
    }

    private func backUpLedger(_ ledger: Ledger) async {
        let outcome = await Task.detached { () -> String in
            do {
                guard let url = try LedgerBackups.backUpIfDue(ledger, into: AppFiles.ledgerBackups, at: Date()) else {
                    return ""
                }
                return "Ledger backed up to \(url.lastPathComponent)"
            } catch {
                return "Couldn't back up the ledger: \(error)"
            }
        }.value
        if !outcome.isEmpty { log.write(outcome) }
    }

    // MARK: Presence, schedule and reminders

    private func checkIfIdle() {
        guard jobs == 0, settings.setupDone, engine != nil else { return }
        enqueue { [weak self] in await self?.checkPresence(forceRun: false) }
    }

    /// When nothing else is going, every minute: is each destination there? A destination
    /// away is looked for every minute, one that is there every ten (so its disks can
    /// sleep; see `DisplayRules.checkDue`). One that has just appeared is copied to at once;
    /// otherwise a run starts when the schedule says, if any destination is there.
    private func checkPresence(forceRun: Bool) async {
        guard settings.setupDone, engine != nil else { return }
        var appeared = false
        for destination in activeDestinations {
            let id = destination.id
            guard forceRun || DisplayRules.checkDue(presence: presence[id], lastCheck: lastChecks[id], now: Date()) else {
                continue
            }
            // Stamped when the check starts (see `DisplayRules.checkDue`).
            let checkStarted = Date()
            let found: Presence
            switch await resolver.resolve(destination) {
            case .success:
                found = .present
                settings.lastSeen[id] = Date()
            case .failure(.away):
                found = .away
            case .failure(let problem):
                found = .problem(problem)
            }
            lastChecks[id] = checkStarted
            let before = presence[id]
            if before != found { log.write("\(destination.name): \(Self.describe(found))") }
            if found == .present, before != .present { appeared = true }
            presence[id] = found
        }
        save()
        await notifyAttention()
        await checkReminders()

        let anyPresent = activeDestinations.contains { presence[$0.id] == .present }
        if forceRun {
            startRun(full: false, reason: "Run now")
        } else if DisplayRules.shouldStartRun(schedule: settings.schedule, appeared: appeared, anyPresent: anyPresent,
                                              lastRun: settings.lastRun, now: Date()) {
            startRun(full: false, reason: appeared ? "destination appeared" : "schedule")
        }
    }

    /// A presence check that had timed out ended present (a slow remount): look again now,
    /// not at the next tick. The resolver hands back the answer it already has.
    private func destinationAnsweredLate(_ id: DestinationID) {
        guard settings.setupDone, engine != nil, activeDestinations.contains(where: { $0.id == id }) else { return }
        lastChecks[id] = nil
        enqueue { [weak self] in await self?.checkPresence(forceRun: false) }
    }

    private static func describe(_ presence: Presence) -> String {
        switch presence {
        case .present: return "there"
        case .away: return "away"
        case .problem(.stale): return "folder moved, renamed or gone"
        case .problem(.accessDenied): return "no permission to write"
        case .problem(.away): return "away"
        }
    }

    /// "Not seen for N days" for a destination that is away with something waiting for it.
    private func checkReminders() async {
        let now = Date()
        if let last = lastReminderCheck, now.timeIntervalSince(last) < Self.reminderCheckInterval { return }
        lastReminderCheck = now
        guard let ledger else { return }
        let present = Set(presence.filter { $0.value == .present }.keys)
        for destination in Reminders.candidates(settings.setupDone ? settings.destinations : [], isPro: isPro,
                                                present: present) {
            let id = destination.id
            guard let stats = await Task.detached(operation: { try? ledger.stats(for: id) }).value else { continue }
            let firstAdded = settings.destinationsAdded[id] ?? now
            if let reminder = Reminders.due(lastSeen: settings.lastSeen[id], firstAdded: firstAdded, clock: awake,
                                            days: settings.reminderDays, now: now, pending: stats,
                                            destinationName: destination.name,
                                            lastReminded: settings.lastReminded[id]) {
                settings.lastReminded[id] = now
                save()
                await notify(reminder.text)
            }
        }
    }

    /// A notification for each attention text not notified before (see `AttentionNotices`).
    private func notifyAttention() async {
        var shown: [DestinationID: ArchiveStatus?] = [:]
        for destination in activeDestinations { shown[destination.id] = displayStatus(for: destination) }
        let texts = notices.update(shown, destinations: Set(settings.destinations.map(\.id)))
        for text in texts {
            await notify(text, title: "DewPoint needs attention")
        }
    }

    private func notify(_ body: String, title: String = "DewPoint") async {
        let posted = await notifier.post(title: title, body: body)
        log.write("Notification\(posted ? "" : " (not allowed, not shown)"): \(title): \(body)")
    }

    // MARK: Jobs

    @discardableResult
    private func enqueue(_ job: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = chain
        jobs += 1
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await job()
            self?.jobs -= 1
        }
        chain = task
        return task
    }

    /// Stops any run after its current file and builds a new engine from the settings, once
    /// they have been still for `settleTime` (with `settle`). Until the rebuild, a run asked
    /// for is held back and started after it, as if the rebuild were already queued. Calls
    /// made while one is waiting are folded into it.
    func reconfigure(settle: Bool = true) {
        stopWanted = true
        rebuildPending = true
        guard !rebuildQueued else { return }
        if settle {
            rebuildSettle.schedule { [weak self] in self?.queueRebuild() }
        } else {
            queueRebuild()
        }
    }

    private func queueRebuild() {
        rebuildSettle.cancel()
        guard !rebuildQueued else { return }
        rebuildQueued = true
        enqueue { [weak self] in await self?.rebuild() }
    }

    private func rebuild() async {
        rebuildPending = false
        rebuildQueued = false
        stopWanted = false
        // Settings that couldn't be read aren't the real ones: nothing is built from them, so
        // the ledger isn't changed (say, sources marked off) by a setup that can't be saved.
        guard settings.setupDone, canSaveSettings, let ledger else { return }
        let inactive = settings.inactiveScopes(isPro: isPro)
        let failures = await Task.detached { () -> [String] in
            var failures: [String] = []
            for scope in inactive {
                do { try ledger.recordScan([], scope: scope, at: Date()) } catch { failures.append("\(scope): \(error)") }
            }
            return failures
        }.value
        for failure in failures { log.write("Couldn't mark a source that is off as not copied: \(failure)") }
        let sources = sourceAccess.makeSources(settings, isPro: isPro) { [weak self] id, data in
            Task { @MainActor in self?.renewSourceBookmark(id, data) }
        }
        let destinations = activeDestinations
        let locked = ProLimits.lockedDestinations(settings.destinations, isPro: isPro)
        resolver.keepOnly(Set(destinations.map(\.id)))
        let log = log
        let engine = Engine(ledger: ledger, sources: sources, destinations: destinations, resolver: resolver,
                            disk: SystemDisk(), floor: settings.diskFloorBytes,
                            fullCheck: settings.fullCheckDue.intersection(destinations.map(\.id)),
                            log: { line in log.write(line) })
        self.engine = engine
        statuses = [:]
        // Each destination counts as newly there at the next check, so a run follows.
        presence = [:]
        lastChecks = [:]
        await engine.refreshReports()
        reports = await engine.reports
        await refreshActiveProblems()
        log.write("Copying \(sources.map { StatusWords.scopeName($0.scope) }.joined(separator: ", ")) to "
                  + "\(activeDestinations.map(\.name).joined(separator: ", ")); \(settings.schedule), "
                  + "reminder after \(settings.reminderDays) days, pause below \(settings.diskFloorGB) GB free"
                  + (inactive.isEmpty ? "" : "; not copying \(inactive.joined(separator: ", "))")
                  + (locked.isEmpty ? "" : "; left alone without Pro: \(locked.map(\.name).joined(separator: ", "))"))
        enqueue { [weak self] in await self?.checkPresence(forceRun: false) }
        if let full = rerunAfterRebuild {
            rerunAfterRebuild = nil
            startRun(full: full, reason: full ? "Check everything, again after new settings" : "run again after new settings")
        }
    }

    // MARK: Pro

    /// Pro bought, approved, restored, refunded or revoked: settings unlock (or lock) at
    /// once, and the engine is rebuilt with the destinations and folders now allowed.
    private func proFlipped(_ isPro: Bool) {
        log.write(isPro ? "Pro unlocked" : "Pro no longer unlocked")
        if settings.setupDone { reconfigure() }
    }

    /// Buys Pro; the text to show if it didn't simply work.
    func buyPro() async -> String? {
        log.write("Buy Pro")
        let problem = await pro.buy()
        if let problem { log.write("Buying Pro: \(problem)") }
        if pro.waitingForApproval { log.write("Buying Pro: waiting for approval") }
        return problem
    }

    /// Restores Pro; the text to show if it isn't unlocked after.
    func restorePurchases() async -> String? {
        log.write("Restore purchases")
        let problem = await pro.restore()
        if let problem { log.write("Restore purchases: \(problem)") }
        return problem
    }

    // MARK: Problems

    func showProblems(for destination: DestinationID) {
        problemsDestination = destination
        problems = []
        problemsLoading = true
        Task { await loadProblems() }
    }

    func loadProblems() async {
        #if DEBUG
        if DemoMode.isOn, let id = problemsDestination {
            problems = DemoState(now: DemoMode.now ?? Date()).problems[id] ?? []
            problemsLoading = false
            return
        }
        #endif
        guard let ledger, let id = problemsDestination else { problemsLoading = false; return }
        problemsLoading = true
        let loaded = await Task.detached { try? ledger.problems(for: id) }.value
        // Another destination's list may have been asked for meanwhile.
        guard problemsDestination == id else { return }
        if let loaded { problems = DisplayRules.listed(loaded, activeScopes: Set(settings.activeScopes(isPro: isPro))) }
        problemsLoading = false
    }

    /// Dismisses every problem in `problems` (one group in the window) at once.
    func dismissAll(_ problems: [ItemProblem]) {
        guard let ledger, let id = problemsDestination, let first = problems.first else { return }
        log.write("Problems dismissed: \(problems.count) with \(first.reason)")
        Task {
            await Task.detached { try? ledger.dismissProblems(problems, for: id) }.value
            await afterDismissing()
        }
    }

    func dismiss(_ problem: ItemProblem) {
        guard let ledger, let id = problemsDestination else { return }
        log.write("Problem dismissed: \(problem.name): \(problem.reason)")
        Task {
            await Task.detached { try? ledger.dismissProblem(problem, for: id) }.value
            await afterDismissing()
        }
    }

    /// The list, counts and statuses again: with its problems dismissed, a destination at
    /// "Copied all but N" may be caught up (see `Engine.recountFinished`).
    private func afterDismissing() async {
        await loadProblems()
        if let engine {
            await engine.refreshReports()
            await engine.recountFinished()
            await refresh(from: engine)
        }
        await refreshActiveProblems()
    }

    // MARK: Changing the settings

    /// Writes `settings.json`, only when something changed since the last write.
    func save() {
        guard canSaveSettings else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings), data != savedSettings else { return }
        if AppFiles.write(data, to: AppFiles.settings, log: log) { savedSettings = data }
    }

    /// Changes the settings and saves them; `rebuild` for anything the engine uses.
    func update(rebuild: Bool, _ change: (inout AppSettings) -> Void) {
        change(&settings)
        save()
        if rebuild, settings.setupDone { reconfigure() }
    }

    /// The disk floor needs no new engine: the engine has it at once, and a run going on
    /// carries on (its next file is checked against it). Once the clicks settle, a
    /// destination paused for low disk is tried again.
    func setDiskFloor(_ gb: Int) {
        update(rebuild: false) { $0.diskFloorGB = gb }
        guard settings.setupDone, let engine else { return }
        let bytes = settings.diskFloorBytes
        let previous = floorUpdate
        floorUpdate = Task {
            await previous?.value
            await engine.setFloor(bytes)
        }
        floorSettle.schedule { [weak self] in self?.diskFloorSettled() }
    }

    private func diskFloorSettled() {
        log.write("Pause below \(settings.diskFloorGB) GB free")
        guard anyPausedForDisk else { return }
        if runPending {
            floorRetryQueued = true
        } else {
            startRun(full: false, reason: "new disk floor")
        }
    }

    private var anyPausedForDisk: Bool {
        activeDestinations.contains {
            if case .pausedLowDisk = statuses[$0.id] { return true }
            return false
        }
    }

    func finishSetup() {
        log.write("Setup finished")
        update(rebuild: true) { $0.setupDone = true }
        Task { await notifier.requestPermission() }
    }

    func requestPhotosAccess() async {
        photosAccess = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        log.write("Photos access: \(photosAccess.rawValue)")
    }

    func refreshPhotosAccess() {
        guard !DemoMode.isOn else { return }
        photosAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func chooseDrive() -> PickResult {
        let message = "Choose iCloud Drive. It's already open: click Choose."
        guard let url = FolderPicker.choose(message: message, prompt: "Choose", startingAt: FolderPicker.iCloudDrive) else {
            return .cancelled
        }
        if let clash = clash(url, ignoring: "drive") { return .refused(clash) }
        do {
            let bookmark = try FolderPicker.bookmark(for: url)
            update(rebuild: true) {
                $0.drive = SourceFolder(id: "drive", name: "iCloud Drive", bookmark: bookmark, isOn: true)
                $0.driveOn = true
                $0.pickedPaths["drive"] = FolderRules.storedPath(for: url)
            }
            log.write("iCloud Drive chosen: \(url.path)")
            return .done
        } catch {
            return .refused("DewPoint couldn't keep access to that folder: \(error.localizedDescription)")
        }
    }

    func addFolder() -> PickResult {
        guard ProLimits.canAddFolder(isPro: isPro) else { return .needsPro }
        guard let url = FolderPicker.choose(message: "Choose a folder to copy.", prompt: "Choose",
                                            startingAt: FolderPicker.realHome) else { return .cancelled }
        if let clash = clash(url, ignoring: nil) { return .refused(clash) }
        do {
            let bookmark = try FolderPicker.bookmark(for: url)
            let name = FolderRules.uniqueName(url.lastPathComponent,
                                              taken: settings.usedFolderNames + settings.folders.map(\.name))
            let folder = SourceFolder(id: UUID().uuidString, name: name, bookmark: bookmark, isOn: true)
            update(rebuild: true) {
                $0.folders.append(folder)
                $0.usedFolderNames.append(name)
                $0.pickedPaths[folder.id] = FolderRules.storedPath(for: url)
            }
            log.write("Folder added: \(name) at \(url.path)")
            return .done
        } catch {
            return .refused("DewPoint couldn't keep access to that folder: \(error.localizedDescription)")
        }
    }

    func removeFolder(_ id: String) {
        log.write("Folder removed: \(settings.folders.first { $0.id == id }?.name ?? id)")
        update(rebuild: true) {
            $0.folders.removeAll { $0.id == id }
            $0.pickedPaths[id] = nil
        }
    }

    func addDestination() -> PickResult {
        guard ProLimits.canAddDestination(have: settings.destinations.count, isPro: isPro) else { return .needsPro }
        let message = "Choose the folder on your NAS (or other disk) to copy to."
        guard let url = FolderPicker.choose(message: message, prompt: "Choose",
                                            startingAt: URL(fileURLWithPath: "/Volumes")) else { return .cancelled }
        if let clash = clash(url, ignoring: nil) { return .refused(clash) }
        do {
            let bookmark = try FolderPicker.bookmark(for: url)
            let destination = Destination(id: UUID().uuidString, name: defaultName(for: url), bookmark: bookmark)
            update(rebuild: true) {
                $0.destinations.append(destination)
                $0.destinationsAdded[destination.id] = Date()
                $0.pickedPaths[destination.id] = FolderRules.storedPath(for: url)
            }
            log.write("Destination added: \(destination.name) at \(url.path)")
            return .done
        } catch {
            return .refused("DewPoint couldn't keep access to that folder: \(error.localizedDescription)")
        }
    }

    /// For a destination that needs choosing again (moved or renamed): the same
    /// destination, so what was copied to it still counts.
    func chooseDestinationAgain(_ id: DestinationID) -> PickResult {
        guard let destination = settings.destinations.first(where: { $0.id == id }) else { return .cancelled }
        // Starts at /Volumes, not the old path: that may be on a NAS that is switched off.
        guard let url = FolderPicker.choose(message: "Choose the folder on \(destination.name) again.",
                                            prompt: "Choose", startingAt: URL(fileURLWithPath: "/Volumes")) else {
            return .cancelled
        }
        if let clash = clash(url, ignoring: id) { return .refused(clash) }
        do {
            let bookmark = try FolderPicker.bookmark(for: url)
            update(rebuild: true) {
                $0.destinationChosenAgain(id, bookmark: bookmark, path: FolderRules.storedPath(for: url))
            }
            log.write("Destination chosen again: \(destination.name) at \(url.path); every copy there is checked in the next run")
            return .done
        } catch {
            return .refused("DewPoint couldn't keep access to that folder: \(error.localizedDescription)")
        }
    }

    func removeDestination(_ id: DestinationID) {
        log.write("Destination removed: \(settings.destinations.first { $0.id == id }?.name ?? id)")
        update(rebuild: true) {
            $0.destinations.removeAll { $0.id == id }
            $0.pickedPaths[id] = nil
            $0.fullCheckDue.remove(id)
        }
        statuses[id] = nil
        reports[id] = nil
        presence[id] = nil
    }

    func renameDestination(_ id: DestinationID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = settings.destinations.firstIndex(where: { $0.id == id }),
              settings.destinations[index].name != trimmed else { return }
        log.write("Destination renamed: \(settings.destinations[index].name) to \(trimmed)")
        update(rebuild: true) { $0.destinations[index].name = trimmed }
    }

    private func defaultName(for url: URL) -> String {
        let volume = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
        return volume ?? url.lastPathComponent
    }

    /// Why `url` can't be used, if it is or holds or sits in a folder already picked (a
    /// destination inside a source would copy the archive into itself; a folder inside
    /// another source would be copied twice).
    private func clash(_ url: URL, ignoring id: String?) -> String? {
        for (other, path) in settings.pickedPaths.sorted(by: { $0.key < $1.key }) where other != id {
            guard FolderRules.overlap(url, storedPath: path) else { continue }
            let isDestination = settings.destinations.contains { $0.id == other }
            return isDestination
                ? "That folder is, holds or sits inside a destination. Choose another."
                : "That folder is, holds or sits inside a folder DewPoint copies from. Choose another."
        }
        return nil
    }

    private func renewDestinationBookmark(_ id: DestinationID, _ data: Data) {
        guard let index = settings.destinations.firstIndex(where: { $0.id == id }) else { return }
        // Saved for next time; the engine's copy still resolves, so no rebuild.
        settings.destinations[index].bookmark = data
        save()
    }

    private func renewSourceBookmark(_ id: String, _ data: Data) {
        if id == "drive" {
            settings.drive?.bookmark = data
        } else if let index = settings.folders.firstIndex(where: { $0.id == id }) {
            settings.folders[index].bookmark = data
        }
        save()
    }

    // MARK: Open at login

    var openAtLogin: Bool {
        get {
            _ = loginStatusTick
            return SMAppService.mainApp.status == .enabled
        }
        set {
            guard !DemoMode.isOn else { return }
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginError = nil
            } catch {
                loginError = error.localizedDescription
            }
            loginStatusTick += 1
        }
    }

    var loginNeedsApproval: Bool {
        _ = loginStatusTick
        return SMAppService.mainApp.status == .requiresApproval
    }

    private(set) var loginError: String?

    // MARK: Sleep

    private func observeSleepAndQuit() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didSleep() }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.log.write("DewPoint quit") }
        }
    }

    private func didSleep() {
        awake.didSleep(at: Date())
        AppFiles.save(awake, to: AppFiles.awakeClock, log: log)
        log.write("Mac going to sleep")
    }

    private func didWake() {
        awake.didWake(at: Date())
        AppFiles.save(awake, to: AppFiles.awakeClock, log: log)
        log.write("Mac woke")
        refreshPhotosAccess()
        checkIfIdle()
    }
}
