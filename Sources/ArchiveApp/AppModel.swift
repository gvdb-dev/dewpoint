import AppKit
import ArchiveCore
import Foundation
import Observation
import Photos
import ServiceManagement

/// Whether the last presence check found a destination.
enum Presence: Equatable {
    case present
    case away
    case problem(DestinationProblem)
}

/// What came of picking a folder.
enum PickResult: Equatable {
    case done
    case cancelled
    /// Not without Pro: show `ProLimits.pitch`.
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
    static let presenceInterval: Duration = .seconds(60)
    static let reminderCheckInterval: TimeInterval = 15 * 60

    let entitlements: any Entitlements
    var isPro: Bool { entitlements.isPro }

    private(set) var settings: AppSettings
    /// The engine's statuses, as last read.
    private(set) var statuses: [DestinationID: ArchiveStatus] = [:]
    private(set) var reports: [DestinationID: DestinationReport] = [:]
    private(set) var presence: [DestinationID: Presence] = [:]
    private(set) var isRunning = false
    /// "Check everything" was asked for during a run; it starts when the run ends.
    private(set) var fullQueued = false
    /// Set when the app can't work at all (the ledger couldn't be opened).
    private(set) var startupError: String?
    private(set) var photosAccess: PHAuthorizationStatus
    /// The destination whose problems the Problems window shows, and the list.
    private(set) var problemsDestination: DestinationID?
    private(set) var problems: [ItemProblem] = []

    let log: ActivityLog
    private let notifier = Notifier()
    private let ledger: Ledger?
    @ObservationIgnored private var engine: Engine?
    @ObservationIgnored private var resolver: BookmarkResolver!
    @ObservationIgnored private var sourceAccess: SourceAccess
    @ObservationIgnored private var awake: AwakeClock
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var jobs = 0
    @ObservationIgnored private var runPending = false
    @ObservationIgnored private var rebuildPending = false
    /// A run that is going should stop after its current file (new settings are waiting).
    @ObservationIgnored private var stopWanted = false
    @ObservationIgnored private var notifiedAttention: Set<String> = []
    @ObservationIgnored private var lastReminderCheck: Date?
    @ObservationIgnored private var loginStatusTick = 0

    init(entitlements: any Entitlements = FreeEntitlements()) {
        self.entitlements = entitlements
        let log = ActivityLog(url: AppFiles.log)
        self.log = log
        settings = AppFiles.loadSettings(log: log)
        awake = AppFiles.loadAwakeClock()
        photosAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        sourceAccess = SourceAccess(log: log)
        do {
            try AppFiles.createSupportDirectory()
            ledger = try Ledger(url: AppFiles.ledger)
        } catch {
            ledger = nil
            let message = "DewPoint couldn't open its list of copies, so it won't copy anything: \(error)"
            startupError = message
            log.write(message)
        }
        resolver = BookmarkResolver(
            log: { line in log.write(line) },
            bookmarkRefreshed: { [weak self] id, data in
                Task { @MainActor in self?.renewDestinationBookmark(id, data) }
            })
        log.write("DewPoint \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") started"
                  + (settings.setupDone ? "" : ", not set up yet"))

        observeSleepAndQuit()
        if settings.setupDone { reconfigure() }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.presenceInterval)
                guard let self else { return }
                self.checkIfIdle()
            }
        }
    }

    // MARK: What the menu shows

    /// The destinations copied to (without Pro, only the first).
    var activeDestinations: [Destination] {
        settings.setupDone ? ProLimits.usableDestinations(settings.destinations, isPro: isPro) : []
    }

    func isActive(_ destination: Destination) -> Bool {
        activeDestinations.contains { $0.id == destination.id }
    }

    /// The status to show: a fresher presence check wins over the engine's last word,
    /// so a destination switched off after it caught up shows as waiting, not caught up.
    func displayStatus(for destination: Destination) -> ArchiveStatus? {
        switch presence[destination.id] {
        case .problem:
            // The engine's own words for the same thing.
            return .needsAttention("Choose the folder on \(destination.name) again")
        case .away:
            if case .needsAttention = statuses[destination.id] { return statuses[destination.id] }
            if case .waiting = statuses[destination.id] { return statuses[destination.id] }
            return .waiting(lastSeen: settings.lastSeen[destination.id])
        case .present, nil:
            return statuses[destination.id]
        }
    }

    func statusText(for destination: Destination, now: Date = .now) -> String {
        guard let status = displayStatus(for: destination) else {
            return isRunning ? "Checking…" : "Not checked yet"
        }
        return StatusWords.text(status, destination: destination.name,
                                lastSeen: settings.lastSeen[destination.id], now: now)
    }

    var overallState: OverallState {
        guard settings.setupDone else { return .notSetUp }
        let active = activeDestinations
        let hasProblems = active.contains { d in
            guard let report = reports[d.id] else { return false }
            return report.problemCount > 0 || report.checksumsError != nil
        }
        return StatusWords.overall(active.map(displayStatus(for:)), hasProblems: hasProblems)
    }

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
                startRun(full: true, reason: "Check everything")
            }
        }
        guard let engine, !stopWanted else { return }
        let started = Date()
        settings.lastRun = started
        save()
        isRunning = true
        log.write("Run started (\(reason)\(full ? ", checking everything" : ""))")
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "DewPoint is copying to your archive")
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll(engine)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        await engine.scanAll()
        if let counts = await engine.reports.values.first?.scopeCounts {
            log.write("Scanned: " + counts.map { "\(StatusWords.scopeName($0.scope)) \($0.total)" }.joined(separator: ", "))
        }
        if !stopWanted { await engine.runOnce(full: full) }
        poller.cancel()
        ProcessInfo.processInfo.endActivity(activity)
        isRunning = false
        await refresh(from: engine)
        await afterRun(engine, started: started)
        log.write("Run ended")
    }

    /// During a run: the statuses, once a second, and the stop if new settings wait.
    private func poll(_ engine: Engine) async {
        // Asked again each time: a stop that reached the engine before its run began is reset.
        if stopWanted { await engine.stop() }
        await refresh(from: engine)
    }

    private func refresh(from engine: Engine) async {
        statuses = await engine.statuses
        reports = await engine.reports
        syncPresence()
        await notifyAttention()
    }

    /// A run finds out whether each destination is there sooner than the minute's check
    /// (which waits while a run goes), so its statuses update the presence shown.
    private func syncPresence() {
        for destination in activeDestinations {
            let found: Presence?
            switch statuses[destination.id] {
            case .waiting: found = .away
            case .copying, .caughtUp, .pausedLowDisk: found = .present
            case .needsAttention, nil: found = nil
            }
            guard let found, presence[destination.id] != found else { continue }
            if presence[destination.id] != nil { log.write("\(destination.name): \(Self.describe(found))") }
            presence[destination.id] = found
        }
    }

    private func afterRun(_ engine: Engine, started: Date) async {
        for (id, seen) in await engine.lastSeen where seen > (settings.lastSeen[id] ?? .distantPast) {
            settings.lastSeen[id] = seen
        }
        save()
        guard let ledger else { return }
        var anyCaughtUp = false
        for destination in activeDestinations {
            guard case .caughtUp = statuses[destination.id] else { continue }
            anyCaughtUp = true
            let id = destination.id
            let facts = await Task.detached { () -> (lastCopy: Date?, pending: Int)? in
                guard let stats = try? ledger.stats(for: id) else { return nil }
                return (lastCopy: (try? ledger.lastCopy(for: id)) ?? nil, pending: stats.pending)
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

    /// Every minute when nothing else is going: is each destination there? One that has
    /// just appeared is copied to at once; otherwise a run starts when the schedule says,
    /// if any destination is there to copy to.
    private func checkPresence(forceRun: Bool) async {
        guard settings.setupDone, engine != nil else { return }
        var appeared = false
        var anyPresent = false
        for destination in activeDestinations {
            let now: Presence
            switch await resolver.resolve(destination) {
            case .success:
                now = .present
                anyPresent = true
                settings.lastSeen[destination.id] = Date()
            case .failure(.away):
                now = .away
            case .failure(let problem):
                now = .problem(problem)
            }
            let before = presence[destination.id]
            if before != now { log.write("\(destination.name): \(Self.describe(now))") }
            if now == .present, before != .present { appeared = true }
            presence[destination.id] = now
        }
        save()
        await notifyAttention()
        await checkReminders()

        if forceRun {
            startRun(full: false, reason: "Run now")
        } else if settings.schedule.runsOnItsOwn {
            if appeared {
                startRun(full: false, reason: "destination appeared")
            } else if anyPresent, settings.schedule.isDue(lastRun: settings.lastRun, now: Date()) {
                startRun(full: false, reason: "schedule")
            }
        }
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
        for destination in activeDestinations where presence[destination.id] != .present {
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

    /// A notification for each attention text that wasn't showing before.
    private func notifyAttention() async {
        var texts: Set<String> = []
        for destination in activeDestinations {
            if case .needsAttention(let text) = displayStatus(for: destination) { texts.insert(text) }
        }
        let new = texts.subtracting(notifiedAttention)
        notifiedAttention = texts
        for text in new.sorted() {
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

    /// Stops any run after its current file and builds a new engine from the settings.
    /// Calls made while one is waiting are folded into it.
    func reconfigure() {
        stopWanted = runPending
        guard !rebuildPending else { return }
        rebuildPending = true
        enqueue { [weak self] in await self?.rebuild() }
    }

    private func rebuild() async {
        rebuildPending = false
        stopWanted = false
        guard settings.setupDone, let ledger else { return }
        let inactive = settings.inactiveScopes(isPro: isPro)
        await Task.detached {
            for scope in inactive { try? ledger.recordScan([], scope: scope, at: Date()) }
        }.value
        let sources = sourceAccess.makeSources(settings, isPro: isPro) { [weak self] id, data in
            self?.renewSourceBookmark(id, data)
        }
        let destinations = activeDestinations
        resolver.keepOnly(Set(destinations.map(\.id)))
        let log = log
        let engine = Engine(ledger: ledger, sources: sources, destinations: destinations, resolver: resolver,
                            disk: SystemDisk(), floor: settings.diskFloorBytes,
                            log: { line in log.write(line) })
        self.engine = engine
        statuses = [:]
        // Each destination counts as newly there at the next check, so a run follows.
        presence = [:]
        await engine.refreshReports()
        reports = await engine.reports
        log.write("Copying \(sources.map { StatusWords.scopeName($0.scope) }.joined(separator: ", ")) to "
                  + "\(destinations.map(\.name).joined(separator: ", ")); \(settings.schedule), "
                  + "reminder after \(settings.reminderDays) days, pause below \(settings.diskFloorGB) GB free"
                  + (inactive.isEmpty ? "" : "; not copying \(inactive.joined(separator: ", "))"))
        enqueue { [weak self] in await self?.checkPresence(forceRun: false) }
    }

    // MARK: Problems

    func showProblems(for destination: DestinationID) {
        problemsDestination = destination
        problems = []
        Task { await loadProblems() }
    }

    func loadProblems() async {
        guard let ledger, let id = problemsDestination else { return }
        problems = await Task.detached { (try? ledger.problems(for: id)) ?? [] }.value
    }

    func dismiss(_ problem: ItemProblem) {
        guard let ledger, let id = problemsDestination else { return }
        log.write("Problem dismissed: \(problem.name): \(problem.reason)")
        Task {
            await Task.detached { try? ledger.dismissProblem(problem, for: id) }.value
            await loadProblems()
            if let engine {
                await engine.refreshReports()
                reports = await engine.reports
            }
        }
    }

    // MARK: Changing the settings

    func save() {
        AppFiles.save(settings, to: AppFiles.settings, log: log)
    }

    /// Changes the settings and saves them; `rebuild` for anything the engine uses.
    func update(rebuild: Bool, _ change: (inout AppSettings) -> Void) {
        change(&settings)
        save()
        if rebuild, settings.setupDone { reconfigure() }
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
                $0.pickedPaths["drive"] = url.path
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
                $0.pickedPaths[folder.id] = url.path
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
                $0.pickedPaths[destination.id] = url.path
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
        let start = settings.pickedPaths[id].map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        guard let url = FolderPicker.choose(message: "Choose the folder on \(destination.name) again.",
                                            prompt: "Choose", startingAt: start ?? URL(fileURLWithPath: "/Volumes")) else {
            return .cancelled
        }
        if let clash = clash(url, ignoring: id) { return .refused(clash) }
        do {
            let bookmark = try FolderPicker.bookmark(for: url)
            update(rebuild: true) {
                if let index = $0.destinations.firstIndex(where: { $0.id == id }) {
                    $0.destinations[index].bookmark = bookmark
                }
                $0.pickedPaths[id] = url.path
            }
            log.write("Destination chosen again: \(destination.name) at \(url.path)")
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
            guard FolderRules.overlap(url, URL(fileURLWithPath: path)) else { continue }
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
