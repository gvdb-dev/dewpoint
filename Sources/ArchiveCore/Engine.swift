import Foundation

/// Free space on the Mac's own disk (iCloud files are downloaded there before copying).
public protocol DiskSpace: Sendable {
    func freeBytes() -> Int64
}

/// Copies pending items to each destination that is present: one file at a time, newest
/// first. Waits quietly while a destination is away, pauses when the Mac is low on disk,
/// and never deletes anything at a destination.
public actor Engine {
    static let batchSize = 50
    /// Once paused for low disk, copying resumes only at floor plus this. At the
    /// default floor of 10 GB that is 13 GB: less than the 14.8 GB or so macOS stops
    /// clearing space at, or a pause would never end.
    static let resumeMargin: Int64 = 3_000_000_000
    /// Files in the moving average used for the time estimate.
    static let rateWindow = 20
    /// Write failures (or timed-out copies) in a row, with no success between, that stop a
    /// destination's run. Failures on the source side don't count.
    static let failureLimit = 5
    /// Items of one source that fail to be read in a row, all for the same reason, that pause
    /// that source until the next run (iCloud Photos refusing every download, a full Mac).
    public static let sourceFailureLimit = 25
    /// Write failures in a row that stop a run even though the destination still takes the
    /// probe file after each `failureLimit` of them: past this, it is not just a few files.
    public static let itemFailureLimit = 25
    /// Copies that read back wrong, in one run of a destination, that stop it.
    static let verifyFailureLimit = 3
    /// The most time one caught-up run spends checking copies, so new copies and other
    /// destinations come first; the next caught-up run goes on where it stopped.
    static let auditSlice: TimeInterval = 15 * 60
    /// Copies looked for at the start of each run (the newest, then some at random); one
    /// missing starts a check of every copy, so an emptied or replaced folder isn't caught up.
    static let spotCheckNewest = 5
    static let spotCheckRandom = 15
    /// Copied files checked between yields during a full re-check.
    static let checkChunk = 500
    /// The remaining count and estimate are counted from the ledger at most this often
    /// during a run (a count reads the whole library); in between, each copy takes one off.
    static let progressInterval: TimeInterval = 30
    /// A source that can report its changes is still scanned in full at least this often.
    public static let fullScanInterval: TimeInterval = 7 * 86_400
    /// A full Photos scan that finds fewer than this share of the items the ledger has
    /// marks nothing removed: more likely a Photos hiccup than a mass deletion. A full scan
    /// of any source that finds nothing, where the ledger has items, marks nothing removed.
    static let photosScanFloor = 0.5

    private let ledger: Ledger
    private let sources: [any Source]
    private let destinations: [Destination]
    private let resolver: any DestinationResolver
    private let disk: any DiskSpace
    /// Copying pauses below this much free space on the Mac (see `setFloor`).
    private var floor: Int64
    private let now: @Sendable () -> Date
    private let fileExists: @Sendable (URL) throws -> Bool
    /// One line per status change, copy, failed check and audit, for the app's log.
    private let log: (@Sendable (String) -> Void)?

    public private(set) var statuses: [DestinationID: ArchiveStatus] = [:]
    /// How complete each destination's copy is, refreshed after each scan and each run, and
    /// every `progressInterval` while copying.
    public private(set) var reports: [DestinationID: DestinationReport] = [:]
    /// Each destination's own status, before any source problem is laid over it.
    private var ownStatuses: [DestinationID: ArchiveStatus] = [:]
    public private(set) var lastSeen: [DestinationID: Date] = [:]
    /// When each destination's whole tree was last swept for old temp files (this launch).
    private var lastPartialSweeps: [DestinationID: Date] = [:]
    /// Attention text by source index, for sources that could not be read.
    private var sourceProblems: [Int: String] = [:]
    /// Sources paused for the rest of this run because their items keep failing to be read
    /// the same way (see `sourceFailureLimit`). Unlike `sourceProblems`, a scan that ends
    /// meanwhile doesn't lift it; the next run does.
    private var readPauses: [Int: String] = [:]
    private var pausedForDisk = false
    private var stopRequested = false
    private var running = false
    private var scanning = false
    /// Sources (by index) whose scan is going. While any is, nothing is caught up, and the
    /// copy loop waits for more items rather than ending when it runs out.
    private var scanningSources: Set<Int> = []
    /// Copy loops waiting for a scan to record more items or finish.
    private var scanWaiters: [CheckedContinuation<Void, Never>] = []
    /// The scans of the current `scanAndRun`, cancelled by `stop`.
    private var scanTask: Task<Void, Never>?
    /// The sweep for old temp files going on, off this actor; cancelled by `stop`.
    private var sweepTask: Task<PartialFiles.Sweep, Error>?
    /// The full check's looking for one chunk of copies, off this actor; cancelled by `stop`.
    private var checkTask: Task<MissingLook, Never>?
    /// Counts `scanAndRun` calls, so a cancellation that arrives late stops only its own run.
    private var runNumber = 0
    /// A full run asked for while another run was going; done when that one finishes.
    private var fullRequested = false
    private var recent: [(bytes: Int64, seconds: TimeInterval)] = []
    /// The last count of what is left, and what has been copied since.
    private var progress: [DestinationID: (at: Date, pending: Int, pendingBytes: Int64)] = [:]
    /// Goes up with each report counted on the engine, so a count made off it that started
    /// before is dropped rather than put over a newer one.
    private var reportCounts: [DestinationID: Int] = [:]
    /// Destinations whose report is being counted off the engine.
    private var reportsCounting: Set<DestinationID> = []
    /// Copies that couldn't be read back (and were listed) when "Copied all but N" was
    /// published, so a recount after dismissing knows how many of the N were those.
    private var unreadableWhenFinished: [DestinationID: Int] = [:]
    /// The same, when `run` counted the N it returned: the lists are written before it is
    /// published, and a problem may be dismissed meanwhile.
    private var unreadableWhenCounted: [DestinationID: Int] = [:]
    /// For tests: handed to every writer, see `SafeWriter.beforeReadBack`.
    private var beforeReadBack: (@Sendable (URL) throws -> Void)?
    private var stallLimits = StallLimits.standard
    /// For tests: handed to every writer, see `SafeWriter.duringEachRead`.
    private var duringEachRead: (@Sendable () -> Void)?
    /// For tests: replaces every writer's `SafeWriter.turnOffCaching`.
    private var turnOffCaching: (@Sendable (Int32) -> Int32)?
    /// For tests: runs before each file the audit checks.
    private var beforeAuditCheck: (@Sendable () async -> Void)?
    /// For tests: told of every status published, in order.
    private var onPublish: (@Sendable (DestinationID, ArchiveStatus) -> Void)?
    /// Why `SHA256SUMS` could not be written at a destination's last try.
    private var checksumsErrors: [DestinationID: String] = [:]
    /// Destinations whose last run stopped at `itemFailureLimit`: their next run tries the
    /// newest items first again, failed or not, rather than walking on through the library
    /// (a NAS that takes the probe but no real file). The run after that walks on again.
    private var hitItemFailureLimit: Set<DestinationID> = []
    /// When a spot check last started a check of every copy, per destination.
    private var lastSpotFullCheck: [DestinationID: Date] = [:]
    /// Destinations whose every copy is checked in the next run that reaches them, as in a
    /// full run (one chosen again).
    private var fullChecksDue: Set<DestinationID>
    /// Destinations given in `fullCheck` whose every copy the latest run checked.
    public private(set) var fullChecksDone: Set<DestinationID> = []

    private enum Outcome {
        case copied
        /// Not copied for a reason on the source side; retried next run. The reason is
        /// recorded as the item's problem, unless there is none to tell (a cancelled copy) or
        /// the whole source is shown as needing attention (access denied).
        case skipped(String?)
        /// The source couldn't hand the item over (`SourceReadError`); like `skipped`, but
        /// counted, so a source failing every item the same way is paused, not listed item by item.
        case sourceReadFailed(String)
        /// The write failed at the destination for a reason other than it being gone.
        case failed(Error)
        /// Written, but the ledger could not record it; copied again (a no-op) next run.
        case notRecorded
        /// What the destination gave back was not what was written, also when retried.
        case verifyFailed
        /// The destination can't be read back uncached, so no copy to it can be checked.
        case cachingUnsupported
        case destinationGone
    }

    private struct ItemKey: Hashable {
        let id: String
        let kind: ItemKind
        init(_ item: SourceItem) { id = item.id; kind = item.kind }
    }

    /// `fileExists` is used by the full re-check: it returns false only when the file is
    /// plainly missing and throws for anything else (such as a network timeout). `log` is
    /// handed a line of English for each status change, copy, failed check and audit.
    /// Every copy at the destinations in `fullCheck` is checked in the next run that
    /// reaches them, full or not; `fullChecksDone` says when that has happened.
    public init(ledger: Ledger, sources: [any Source], destinations: [Destination],
                resolver: any DestinationResolver, disk: any DiskSpace,
                floor: Int64 = 10_000_000_000,
                now: @escaping @Sendable () -> Date = Date.init,
                fullCheck: Set<DestinationID> = [],
                fileExists: @escaping @Sendable (URL) throws -> Bool = Engine.fileExists,
                log: (@Sendable (String) -> Void)? = nil) {
        self.ledger = ledger
        self.sources = sources
        self.destinations = destinations
        self.resolver = resolver
        self.disk = disk
        self.floor = floor
        self.now = now
        self.fullChecksDue = fullCheck
        self.fileExists = fileExists
        self.log = log
    }

    /// A new disk floor, from Settings: the next file is checked against it. Changing it
    /// needs no new engine, so a run going on carries on, and a lower one has the run try
    /// again, before it ends, each destination it paused for low disk.
    public func setFloor(_ bytes: Int64) {
        if bytes < floor, running { floorLowered = true }
        floor = bytes
    }

    /// The floor was lowered during the run going on (see `setFloor`).
    private var floorLowered = false

    /// For tests: runs on each temp file just before it is read back.
    func setBeforeReadBack(_ hook: (@Sendable (URL) throws -> Void)?) {
        beforeReadBack = hook
    }

    /// For tests: when each writer gives up on a source or destination that stopped answering.
    func setStallLimits(_ limits: StallLimits) {
        stallLimits = limits
    }

    /// For tests: runs before each read of a read-back or check.
    func setDuringEachRead(_ hook: (@Sendable () -> Void)?) {
        duringEachRead = hook
    }

    /// For tests: how each writer turns caching off before a read-back.
    func setTurnOffCaching(_ body: (@Sendable (Int32) -> Int32)?) {
        turnOffCaching = body
    }

    /// For tests: told of every status published, in order (after any source problem is laid over it).
    func setOnPublish(_ hook: (@Sendable (DestinationID, ArchiveStatus) -> Void)?) {
        onPublish = hook
    }

    /// How often, during a run whose scans are still going, a destination that is away is
    /// looked for again (see `resumeWhenBack`).
    private var reprobeInterval: TimeInterval = 60

    /// For tests: a shorter `reprobeInterval`.
    func setReprobeInterval(_ seconds: TimeInterval) {
        reprobeInterval = seconds
    }

    /// For tests: runs before each file the audit checks (and before it asks whether to stop).
    func setBeforeAuditCheck(_ hook: (@Sendable () async -> Void)?) {
        beforeAuditCheck = hook
    }

    /// Asked by the audit before each file.
    private func auditShouldStop() async -> Bool {
        if let beforeAuditCheck { await beforeAuditCheck() }
        return stopRequested
    }

    private func makeWriter(root: URL) -> SafeWriter {
        var writer = SafeWriter(root: root, now: now)
        writer.beforeReadBack = beforeReadBack
        writer.stallLimits = stallLimits
        writer.duringEachRead = duringEachRead
        if let turnOffCaching { writer.turnOffCaching = turnOffCaching }
        return writer
    }

    /// False for ENOENT or ENOTDIR; throws the POSIX error for anything else.
    public static func fileExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let code = errno
        if code == ENOENT || code == ENOTDIR { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    // MARK: Scanning

    /// Scans every source, each on its own and all at once, and records what each finds
    /// under its own scope as it goes, so one failed source does not affect another. Only a
    /// scan that completed marks anything removed; a failed one leaves its source needing
    /// attention until a scan works. Each destination shows `.checking` meanwhile (a
    /// destination's own attention stays), never an old "caught up": what the scan finds may
    /// be new. `full` scans every source in full, even one that can report its changes. A
    /// call made while a scan is going returns at once.
    public func scanAll(full: Bool = false) async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        showChecking()
        scanningSources = Set(sources.indices)
        await scanSources(full: full)
        scanningSources = []
        // Lay a new problem over each destination, or take a cleared one away.
        for destination in destinations {
            if let own = ownStatuses[destination.id], Self.isAttention(own) {
                publish(own, for: destination.id)
            } else {
                publish(.checking, for: destination.id)
            }
            refreshReport(for: destination.id)
        }
    }

    /// Shows `.checking` for every destination that doesn't need attention: a run is about
    /// to start, so an old "caught up" no longer holds.
    public func showChecking() {
        for destination in destinations where !Self.isAttention(ownStatuses[destination.id]) {
            publish(.checking, for: destination.id)
        }
    }

    /// One run: scans every source and, alongside, copies to each destination whatever is
    /// known to be pending, newest first, one file at a time, taking each new item as soon
    /// as a scan records it. A destination is caught up only once every scan has finished,
    /// nothing is pending and the lists are written. `full` also scans every source in full
    /// and re-checks every copy (see `runOnce`). `stop` ends the copying and cancels the
    /// scans, which then remove nothing. A call made while a run is going returns at once.
    public func scanAndRun(full: Bool) async {
        guard !running, !scanning else {
            if full { fullRequested = true }
            return
        }
        scanning = true
        defer { scanning = false }
        showChecking()
        scanningSources = Set(sources.indices)
        runNumber += 1
        let number = runNumber
        let scans = Task { await self.scanSources(full: full) }
        scanTask = scans
        await withTaskCancellationHandler {
            await runOnce(full: full)
            if stopRequested || Task.isCancelled { scans.cancel() }
            await scans.value
        } onCancel: {
            // Cancelled other than through `stop()`: the scans end without finishing, so the
            // run is stopped as `stop()` would (and never ends caught up, see `halted`).
            scans.cancel()
            Task { await self.stopCancelledRun(number) }
        }
        scanTask = nil
        scanningSources = []
        // Lay each scan's outcome (a new or cleared source problem) over what each
        // destination's run ended with.
        for destination in destinations {
            publish(ownStatuses[destination.id] ?? .checking, for: destination.id)
            refreshReport(for: destination.id)
        }
    }

    private func scanSources(full: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            for index in sources.indices {
                group.addTask { await self.scanSource(index, full: full) }
            }
        }
    }

    /// Scans one source: only its changes if it can report them and a full scan isn't due,
    /// otherwise in full. Logs the kind of scan, the items it recorded and how long it took.
    private func scanSource(_ index: Int, full: Bool) async {
        defer {
            scanningSources.remove(index)
            wakeCopying()
        }
        let source = sources[index]
        let name = StatusWords.scopeName(source.scope)
        let started = now()
        let tracking = source as? any ChangeTracking
        var recorder = makeRecorder(for: source)
        var kind = "full scan"
        do {
            var completeKinds: Set<ItemKind>? = nil
            var token: Data?
            if let tracking, !full, let since = changesBase(for: source.scope, at: started) {
                token = await tracking.changeToken()
                kind = "scan of changes"
                log?("\(name): scan of changes started")
                do {
                    completeKinds = try await tracking.scanChanges(since: since, into: recorder).completeKinds
                } catch let unavailable as ChangesUnavailable {
                    log?("\(name): changes since the last scan aren't available (\(unavailable.reason)), scanning in full")
                    // Anything it recorded stays (it is only ever added); only the full scan's
                    // ids decide what is gone.
                    recorder = makeRecorder(for: source)
                    kind = "full scan"
                }
            }
            var liveBefore: Int?
            // Only Photos is held to a floor: files leave a folder by the hundred on purpose.
            let isPhotos = tracking != nil && source.kinds.contains(.photo)
            if completeKinds == nil {
                token = await tracking?.changeToken()
                // Photos, and also iCloud Drive and folders: an iCloud Drive still syncing on a
                // new Mac, or a folder briefly empty, lists nothing, and marking every file
                // removed would drop the counts to nothing and leave a missing copy unqueued.
                // Without that count an empty scan couldn't be told from a real one, so the
                // scan fails (and is tried again next run) rather than marking files removed.
                liveBefore = try ledger.liveItemCount(scope: source.scope)
                log?("\(name): full scan started")
                try await source.scan(into: recorder)
            }
            // A scan that was stopped may have missed items, so it removes nothing.
            try Task.checkCancellation()
            // Found: items recorded, and assets seen whose files couldn't be listed this time.
            let found = recorder.count + recorder.leftAsTheyWere
            if let liveBefore, found == 0 && (isPhotos || liveBefore > 0)
                || isPhotos && Double(found) < Double(liveBefore) * Self.photosScanFloor {
                // What it found is kept (it is only ever added); nothing is marked removed, and
                // the change token stays, so the next scan is in full again.
                log?("\(name): full scan found \(ScopeCount.grouped(found)) of "
                     + "\(ScopeCount.grouped(liveBefore)) items, so nothing was marked removed")
                sourceProblems[index] = nil
                refreshReports()
                return
            }
            try recorder.finish(kinds: completeKinds, at: now())
            if tracking != nil {
                try ledger.recordScanState(scope: source.scope, changeToken: token,
                                           fullScanStarted: completeKinds == nil ? started : nil)
            }
            sourceProblems[index] = nil
            log?("\(name): \(kind), \(Self.itemCount(recorder.count)) in \(StatusWords.duration(now().timeIntervalSince(started)))")
            let left = recorder.leftAsTheyWere
            if left == 1 {
                log?("\(name): 1 item had no files listed this time and was left as it was")
            } else if left > 1 {
                log?("\(name): \(ScopeCount.grouped(left)) items had no files listed this time and were left as they were")
            }
        } catch SourceError.accessDenied {
            sourceProblems[index] = Self.accessMessage(for: source)
        } catch SourceError.accessLimited {
            sourceProblems[index] = Self.limitedAccessMessage
        } catch SourceError.gone {
            // The source's folder isn't there: say so, rather than quietly copying nothing new.
            sourceProblems[index] = StatusWords.sourceGone(source.scope)
        } catch is CancellationError {
            // Stopped: what the ledger knew is kept, and so is any problem the source had.
            log?("\(name): \(kind) stopped after \(Self.itemCount(recorder.count)); nothing marked removed")
        } catch {
            // What the ledger knows is kept, but nothing new can be known: shown until a
            // scan works, so the run can't end looking caught up.
            let reason = Self.shortReason(error)
            sourceProblems[index] = "Couldn't check \(StatusWords.scopeName(source.scope)) for new files: \(reason)"
            log?("Couldn't scan \(StatusWords.scopeName(source.scope)): \(reason)")
        }
        refreshReports()
    }

    /// "1 item", "107,312 items".
    private static func itemCount(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(ScopeCount.grouped(count)) items"
    }

    /// The change token to scan changes since, or nil if a full scan is due: there is no
    /// token or full scan on record (or it can't be read), or the last full scan is
    /// `fullScanInterval` old (or in the future, after a clock change).
    private func changesBase(for scope: String, at date: Date) -> Data? {
        guard let state = try? ledger.scanState(scope: scope) else { return nil }
        guard let token = state.changeToken, let last = state.lastFullScan else { return nil }
        let age = date.timeIntervalSince(last)
        guard age >= 0, age < Self.fullScanInterval else { return nil }
        return token
    }

    private func makeRecorder(for source: any Source) -> ScanRecorder {
        ScanRecorder(ledger: ledger, scope: source.scope, now: now) { [weak self] in
            await self?.wakeCopying()
        }
    }

    /// Library photos and videos copied in this run that Photos gave no size for. Shared
    /// Album items never have one; a library item should, so many of these would mean Photos
    /// stopped answering the (private) size key, and copies are checked by read-back alone.
    private var unsizedCopies = 0

    private func logUnsizedCopies() {
        guard unsizedCopies > 0 else { return }
        let items = unsizedCopies == 1 ? "1 library item" : "\(ScopeCount.grouped(unsizedCopies)) library items"
        log?("Photos gave no file size for \(items) copied this run, so each was checked only by reading it back")
    }

    /// Stops run `number`, whose task was cancelled, if it is still going.
    private func stopCancelledRun(_ number: Int) {
        guard number == runNumber, scanning else { return }
        stopRequested = true
        wakeCopying()
    }

    /// The run was stopped, or its task cancelled: it must not end caught up, since a
    /// scan it waited for may have been cut short.
    private var halted: Bool { stopRequested || Task.isCancelled }

    /// Wakes every copy loop waiting for a scan.
    private func wakeCopying() {
        let waiting = scanWaiters
        scanWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Waits until a scan records more items or finishes, or the run is stopped.
    private func waitForScans() async {
        guard !scanningSources.isEmpty, !stopRequested, !Task.isCancelled else { return }
        await withCheckedContinuation { scanWaiters.append($0) }
    }

    private static func isAttention(_ status: ArchiveStatus?) -> Bool {
        if case .needsAttention = status { return true }
        return false
    }

    // MARK: Running

    /// One pass over every destination. `full` also re-checks that every copied file is
    /// still at the destination and queues missing ones again. A call made while a run is
    /// going returns at once, so there is never more than one file copying; if it asked for
    /// a full run, one is done when the current run finishes.
    public func runOnce(full: Bool) async {
        guard !running else {
            if full { fullRequested = true }
            return
        }
        running = true
        stopRequested = false
        floorLowered = false
        fullChecksDone = []
        readPauses = [:]
        unsizedCopies = 0
        defer {
            running = false
            logUnsizedCopies()
        }

        var full = full || fullRequested
        fullRequested = false
        while true {
            var albums: [(file: String, ids: [String])]?
            var away: [Destination] = []
            for destination in destinations {
                if stopRequested { break }
                if case .waiting = await runAndPublish(destination, full: full, albums: &albums) {
                    away.append(destination)
                }
            }
            await resumeWhenBack(away, full: full, albums: &albums)
            await retryPausedForDisk(full: full, albums: &albums)
            guard fullRequested, !halted else { break }
            fullRequested = false
            full = true
        }
    }

    /// Runs one destination and publishes how it ended. Returns that status.
    private func runAndPublish(_ destination: Destination, full: Bool,
                               albums: inout [(file: String, ids: [String])]?) async -> ArchiveStatus {
        let status = await run(destination, full: full)
        if Self.isFinished(status) {
            // Caught up (or all but failed items) is published only once the lists are written (in `finish`).
            // Lists are written only then, so they change when albums do, not with
            // every run of a long copy. A stopped run publishes nothing more.
            if !halted {
                if albums == nil { albums = await albumFiles() }
                await finish(destination, caughtUp: status, albums: albums ?? [])
            }
        } else {
            publish(status, for: destination.id)
        }
        refreshReport(for: destination.id)
        return status
    }

    /// While the scans of this run go on (which can take many minutes), the app's own
    /// presence check waits, so a destination that went away (a NAS restarted mid-copy) is
    /// looked for again here every `reprobeInterval`. One that answers is copied to again in
    /// this run, under the same rules. Ends when the scans end or the run is stopped; the
    /// app's presence check takes over from there.
    private func resumeWhenBack(_ away: [Destination], full: Bool,
                                albums: inout [(file: String, ids: [String])]?) async {
        var away = away
        while !away.isEmpty, !halted, !scanningSources.isEmpty {
            let deadline = ContinuousClock.now + .seconds(reprobeInterval)
            let timer = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                await self?.wakeCopying()
            }
            // Woken by each chunk recorded too, so the deadline is checked again.
            while !halted, !scanningSources.isEmpty, ContinuousClock.now < deadline {
                await waitForScans()
            }
            timer.cancel()
            if halted || scanningSources.isEmpty { break }
            var stillAway: [Destination] = []
            for destination in away {
                if halted { break }
                guard case .success = await resolver.resolve(destination) else {
                    stillAway.append(destination)
                    continue
                }
                log?("\(destination.name): back, carrying on")
                if case .waiting = await runAndPublish(destination, full: full, albums: &albums) {
                    stillAway.append(destination)
                }
            }
            away = stillAway
        }
    }

    /// The floor was lowered during this run: each destination it paused for low disk is
    /// run again (and again if the floor is lowered meanwhile).
    private func retryPausedForDisk(full: Bool, albums: inout [(file: String, ids: [String])]?) async {
        while floorLowered, !halted {
            floorLowered = false
            for destination in destinations {
                if halted { break }
                guard case .pausedLowDisk = ownStatuses[destination.id] else { continue }
                log?("\(destination.name): the disk floor was lowered, carrying on")
                _ = await runAndPublish(destination, full: full, albums: &albums)
            }
        }
    }

    // MARK: Once caught up

    /// Whether a run ended with nothing left to try: caught up, or only failed items left.
    private static func isFinished(_ status: ArchiveStatus) -> Bool {
        switch status {
        case .caughtUp, .copiedAllBut: return true
        default: return false
        }
    }

    /// For a destination whose run ended with nothing left to copy (or only items that
    /// failed in it): writes the album lists and `SHA256SUMS`, and only then publishes
    /// `caughtUp` (or `copiedAllBut`). Then checks the copies that are
    /// due, for at most `auditSlice` (reading only, so it runs under caught up). Copies found
    /// bad are copied again straight away, and the lists written again before caught up is
    /// published again.
    private func finish(_ destination: Destination, caughtUp: ArchiveStatus,
                        albums: [(file: String, ids: [String])]) async {
        let root: URL
        switch await resolver.resolve(destination) {
        case .success(let url): root = url
        case .failure(let problem):
            publish(problemStatus(problem, destination), for: destination.id)
            return
        }
        let writer = makeWriter(root: root)
        if await !publishAfterLists(caughtUp, albums, destination, writer) { return }

        let auditor = Auditor(ledger: ledger, now: now)
        let bad: [String]
        do {
            let result = try await auditor.run(destination: destination.id, root: root, reader: writer,
                                               timeLimit: Self.auditSlice,
                                               stillAnswers: { [resolver] in
                                                   // The resolver writes a probe file.
                                                   if case .success = await resolver.resolve(destination) { return true }
                                                   return false
                                               }, shouldStop: { [weak self] in
                                                   await self?.auditShouldStop() ?? true
                                               })
            bad = result.bad
            if result.checked > 0 || !result.bad.isEmpty || !result.unreadable.isEmpty {
                log?("Checked \(result.checked) \(result.checked == 1 ? "copy" : "copies") at \(destination.name): "
                     + "\(result.bad.count) bad, \(result.unreadable.count) unreadable")
            }
            for path in result.bad { log?("Bad copy at \(destination.name), copying it again: \(path)") }
            for path in result.unreadable { log?("Couldn't read the copy at \(destination.name) to check it: \(path)") }
        } catch WriteError.cachingUnsupported {
            publish(Self.cachingUnsupportedStatus(destination), for: destination.id)
            return
        } catch {
            // Gone, or stopped: what was checked keeps its verdict, the rest stays due. A bad
            // copy it found is pending again, so what was published no longer holds.
            log?("Checking copies at \(destination.name) stopped: \(Self.shortReason(error))")
            var failedBefore = 0
            // What is shown now: a problem may have been dismissed since `caughtUp`.
            if case .copiedAllBut(let failed, _)? = ownStatuses[destination.id] { failedBefore = failed }
            let unreadable = (try? unreadableCount(for: destination.id)) ?? 0
            // A copy it couldn't read isn't caught up either.
            if checksumsErrors[destination.id] == nil, let stats = try? ledger.stats(for: destination.id),
               stats.pending + unreadable > failedBefore {
                if case WriteError.destinationGone = error {
                    publish(.waiting(lastSeen: lastSeen[destination.id]), for: destination.id)
                } else if stats.pending > failedBefore {
                    publish(copyingStatus(for: destination.id), for: destination.id)
                } else {
                    let lastCopy = (try? ledger.lastCopy(for: destination.id)) ?? nil
                    publish(.copiedAllBut(failed: stats.pending + unreadable, lastCopy: lastCopy), for: destination.id)
                }
            }
            return
        }
        if !bad.isEmpty, !halted {
            let status = await run(destination, full: false)
            if Self.isFinished(status) {
                if !halted { _ = await publishAfterLists(status, albums, destination, writer) }
            } else {
                publish(status, for: destination.id)
            }
        } else if !halted, checksumsErrors[destination.id] == nil, let stats = try? ledger.stats(for: destination.id),
                  let count = try? unreadableCount(for: destination.id) {
            // What was published came before the audit: a copy it couldn't read (or could
            // again) changes it.
            let lastCopy = (try? ledger.lastCopy(for: destination.id)) ?? nil
            let after: ArchiveStatus = stats.pending + count == 0
                ? .caughtUp(lastCopy: lastCopy) : .copiedAllBut(failed: stats.pending + count, lastCopy: lastCopy)
            // Compared with what is shown now: a problem may have been dismissed since `caughtUp`.
            if after != ownStatuses[destination.id] { publish(after, for: destination.id) }
        }
    }

    /// Writes the lists, then publishes `caughtUp`, or why not: waiting if the destination
    /// went away, attention if `SHA256SUMS` couldn't be written, nothing if the run was
    /// stopped. Returns false if the destination went away or the run was stopped.
    private func publishAfterLists(_ caughtUp: ArchiveStatus, _ albums: [(file: String, ids: [String])],
                                   _ destination: Destination, _ writer: SafeWriter) async -> Bool {
        guard await writeLists(albums, to: destination.id, with: writer) else {
            if !halted { publish(.waiting(lastSeen: lastSeen[destination.id]), for: destination.id) }
            return false
        }
        if let reason = checksumsErrors[destination.id] {
            publish(.needsAttention(StatusWords.checksumsError(reason)), for: destination.id)
        } else {
            let counted = unreadableWhenCounted.removeValue(forKey: destination.id)
            publish(caughtUp, for: destination.id)
            if case .copiedAllBut = caughtUp, let counted {
                // A problem dismissed while the lists were written lowers N now.
                unreadableWhenFinished[destination.id] = counted
                recountFinished()
            }
        }
        return true
    }

    private func problemStatus(_ problem: DestinationProblem, _ destination: Destination) -> ArchiveStatus {
        switch problem {
        case .away: return .waiting(lastSeen: lastSeen[destination.id])
        case .stale, .accessDenied: return .needsAttention(StatusWords.chooseAgain(destination.name))
        }
    }

    /// The album lists, then `SHA256SUMS`. Returns false if the destination went away or
    /// the run was stopped.
    private func writeLists(_ albums: [(file: String, ids: [String])], to destination: DestinationID,
                            with writer: SafeWriter) async -> Bool {
        if await !writeAlbumLists(albums, to: destination, with: writer) { return false }
        if halted { return false }
        if await !writeChecksums(for: destination, with: writer) { return false }
        return !halted
    }

    /// Writes a file the app makes itself, replacing it in place only if it is still the
    /// one the app last wrote there (see `SafeWriter.writeIfChanged`), and remembers it.
    private func writeAppFile(_ relativePath: String, _ data: Data, to destination: DestinationID,
                              with writer: SafeWriter) async throws {
        let previous = try ledger.appFile(for: destination, path: relativePath)
        let result = try await writer.writeIfChanged(relativePath: relativePath, data: data, previous: previous)
        try ledger.recordAppFile(for: destination, path: relativePath, sha256: result.sha256, size: result.size)
    }

    // MARK: Album lists

    /// Every album of every album-listing source, with a file name that is safe and
    /// unique among them (case-insensitively, as the share may be).
    private func albumFiles() async -> [(file: String, ids: [String])] {
        var files: [(file: String, ids: [String])] = []
        var taken: Set<String> = []
        for source in sources {
            guard let listing = source as? any AlbumListing else { continue }
            let lists = await listing.albumLists()
            for title in lists.keys.sorted() {
                let file = Paths.deduplicated(Paths.safeName("\(title).txt"), taken: taken)
                taken.insert(file)
                files.append((file: file, ids: lists[title] ?? []))
            }
        }
        return files
    }

    /// Writes `Albums/<album>.txt` at a destination that is present and caught up (or has
    /// only failed items left): the archive paths of the album's items copied there, sorted,
    /// one per line. An album with none yet is
    /// left out, unless its list was written before: then it is emptied. Unchanged lists
    /// are left as they are; changed ones are replaced (see `writeAppFile`).
    /// Returns false if the destination went away.
    func writeAlbumLists(_ albums: [(file: String, ids: [String])], to destination: DestinationID,
                                 with writer: SafeWriter) async -> Bool {
        guard !albums.isEmpty else { return true }
        let copied: [String: String]
        do {
            copied = try ledger.copiedPaths(for: albums.lazy.flatMap(\.ids), kind: .photo, destination: destination)
        } catch {
            // Lists made without the ledger would leave out what is copied: written after the next run.
            log?("Couldn't make the album lists for \(name(of: destination)): \(Self.shortReason(error))")
            return true
        }
        for album in albums {
            if stopRequested { return true }
            let relativePath = "Albums/\(album.file)"
            let paths = album.ids.compactMap { copied[$0] }
            if paths.isEmpty, !writer.exists(relativePath) { continue }
            let text = paths.sorted().map { $0 + "\n" }.joined()
            do {
                try await writeAppFile(relativePath, Data(text.utf8), to: destination, with: writer)
            } catch WriteError.destinationGone {
                return false
            } catch {
                // A list that could not be written is written again after the next run.
            }
        }
        return true
    }

    /// Writes `SHA256SUMS` at the root, in the format `shasum -a 256 -c` reads: for every
    /// copied file, its hash, two spaces and its path from the root, sorted by path. A
    /// failure is shown in the destination's report until a later write succeeds.
    /// Returns false if the destination went away.
    func writeChecksums(for destination: DestinationID, with writer: SafeWriter) async -> Bool {
        do {
            // Read before the list, so a copy recorded meanwhile counts as a change next time.
            let inputs = try ledger.checksumInputs(for: destination)
            // Nothing it is made from has changed since it was written, and the file there is
            // still the size written: what building it again (some 30 MB for a big library)
            // and comparing would find. A file changed at the same size is not read either way.
            if try ledger.checksumsWritten(for: destination) == inputs,
               let previous = try ledger.appFile(for: destination, path: Self.checksumsFile),
               writer.regularFileSize(Self.checksumsFile) == previous.size {
                checksumsErrors[destination] = nil
                return true
            }
            let sums = try ledger.checksums(for: destination)
            if sums.isEmpty, !writer.exists(Self.checksumsFile) { return true }
            let text = sums.map { "\($0.sha256)  \($0.relativePath)\n" }.joined()
            try await writeAppFile(Self.checksumsFile, Data(text.utf8), to: destination, with: writer)
            // If this isn't kept, the file is only built again next time.
            try? ledger.recordChecksumsWritten(for: destination, inputs: inputs)
            checksumsErrors[destination] = nil
        } catch WriteError.destinationGone {
            return false
        } catch {
            checksumsErrors[destination] = Self.shortReason(error)
            log?("Couldn't write \(Self.checksumsFile) at \(name(of: destination)): \(Self.shortReason(error))")
        }
        return true
    }

    /// Recounts what the menu shows beside each destination's status, from the ledger, so
    /// it can be shown before the first run and after a problem is dismissed.
    public func refreshReports() {
        for destination in destinations { refreshReport(for: destination.id) }
    }

    /// Recounts what the menu shows beside a destination's status, from the ledger.
    private func refreshReport(for destination: DestinationID) {
        reportCounts[destination, default: 0] += 1
        let cutoff = now().addingTimeInterval(-Auditor.recheckInterval)
        guard let counted = Self.countReport(ledger, destination, before: cutoff) else { return }
        store(counted, for: destination)
    }

    /// The same count, off the engine, for during a run: at 300,000 items it takes most of a
    /// second, which the copy loop and the app's status reads must not wait for. At most one
    /// at a time per destination.
    private func refreshReportInBackground(for destination: DestinationID) {
        guard reportsCounting.insert(destination).inserted else { return }
        let generation = reportCounts[destination, default: 0]
        let ledger = ledger
        let cutoff = now().addingTimeInterval(-Auditor.recheckInterval)
        Task.detached(priority: .utility) { [weak self] in
            let counted = Self.countReport(ledger, destination, before: cutoff)
            await self?.storeCounted(counted, for: destination, generation: generation)
        }
    }

    private func storeCounted(_ counted: (counts: [ScopeCount], due: Int, problems: Int)?,
                              for destination: DestinationID, generation: Int) {
        reportsCounting.remove(destination)
        // A count made on the engine meanwhile (a scan or the run ended) is newer.
        guard let counted, reportCounts[destination, default: 0] == generation else { return }
        store(counted, for: destination)
    }

    private func store(_ counted: (counts: [ScopeCount], due: Int, problems: Int), for destination: DestinationID) {
        reports[destination] = DestinationReport(scopeCounts: counted.counts, auditDue: counted.due,
                                                 problemCount: counted.problems,
                                                 checksumsError: checksumsErrors[destination])
    }

    private static func countReport(_ ledger: Ledger, _ destination: DestinationID, before cutoff: Date)
        -> (counts: [ScopeCount], due: Int, problems: Int)? {
        guard let counts = try? ledger.scopeCounts(for: destination),
              let due = try? ledger.auditDueCount(for: destination, before: cutoff),
              let problems = try? ledger.problemCount(for: destination) else { return nil }
        return (counts, due, problems)
    }

    /// Copies that couldn't be read back, of the sources copied now (see `Ledger.unreadableCount`).
    private func unreadableCount(for destination: DestinationID) throws -> Int {
        try ledger.unreadableCount(for: destination, scopes: Set(sources.map(\.scope)))
    }

    /// After problems are dismissed: a destination left at "Copied all but N" is counted
    /// again, also while the run goes on to another destination (which can take days) or
    /// checks copies. A copy that couldn't be read back counts as good once its
    /// problem is dismissed (see `Ledger.unreadableCount`), so N goes down by each one
    /// dismissed, and with nothing left (and nothing new to copy) it is caught up, as the next
    /// run would say. An item that failed to copy is still pending, so it stays counted; items
    /// a later scan found never failed, so they don't change N.
    public func recountFinished() {
        for destination in destinations {
            guard case let .copiedAllBut(failed, lastCopy) = ownStatuses[destination.id],
                  let before = unreadableWhenFinished[destination.id],
                  let unreadable = try? unreadableCount(for: destination.id),
                  unreadable < before else { continue }
            let left = failed - (before - unreadable)
            if left > 0 {
                publish(.copiedAllBut(failed: left, lastCopy: lastCopy), for: destination.id)
            } else if let stats = try? ledger.stats(for: destination.id), stats.pending + unreadable == 0 {
                publish(.caughtUp(lastCopy: lastCopy), for: destination.id)
            }
        }
    }

    /// Lets the current file finish, then stops the run.
    public func stop() {
        stopRequested = true
        scanTask?.cancel()
        sweepTask?.cancel()
        checkTask?.cancel()
        wakeCopying()
    }

    /// Every status goes through here, so a source that needs attention stays visible.
    private func publish(_ status: ArchiveStatus, for destination: DestinationID) {
        let own = ownStatuses[destination]
        ownStatuses[destination] = status
        if case .copiedAllBut = status {
            // The same status published again (as when a run ends) keeps its count, so a
            // problem dismissed since it was counted still lowers N (see `recountFinished`).
            if status != own || unreadableWhenFinished[destination] == nil {
                unreadableWhenFinished[destination] = try? unreadableCount(for: destination)
            }
        } else {
            unreadableWhenFinished[destination] = nil
        }
        let previous = statuses[destination]
        if case .needsAttention = status {
            statuses[destination] = status
        } else {
            statuses[destination] = currentSourceProblem.map(ArchiveStatus.needsAttention) ?? status
        }
        if let current = statuses[destination] { onPublish?(destination, current) }
        if let log, let current = statuses[destination], previous.map({ !Self.sameState($0, current) }) ?? true {
            let name = name(of: destination)
            // "See Problems" only when one needs a look; the rest are only tried again.
            var needsLook = true
            if case .copiedAllBut = current, let counts = try? ledger.needsLookCountsByScope(for: destination) {
                let scopes = Set(sources.map(\.scope))
                needsLook = counts.contains { scopes.contains($0.key) }
            }
            log("\(name): \(StatusWords.text(current, destination: name, now: now(), needsLook: needsLook))")
        }
    }

    /// Same kind of status (and for attention, the same text): progress alone is not a change.
    private static func sameState(_ a: ArchiveStatus, _ b: ArchiveStatus) -> Bool {
        switch (a, b) {
        case (.caughtUp, .caughtUp), (.copying, .copying), (.waiting, .waiting), (.pausedLowDisk, .pausedLowDisk),
             (.checking, .checking):
            return true
        case let (.needsAttention(x), .needsAttention(y)):
            return x == y
        case let (.copiedAllBut(x, _), .copiedAllBut(y, _)):
            return x == y
        default:
            return false
        }
    }

    private func name(of destination: DestinationID) -> String {
        destinations.first { $0.id == destination }?.name ?? destination
    }

    private func run(_ destination: Destination, full: Bool) async -> ArchiveStatus {
        unreadableWhenCounted[destination.id] = nil
        let root: URL
        switch await resolver.resolve(destination) {
        case .failure(let problem):
            return problemStatus(problem, destination)
        case .success(let url):
            root = url
        }
        lastSeen[destination.id] = now()
        let writer = makeWriter(root: root)

        do {
            // Before any copy begins: runs are serial, so none of this app's writes is in flight,
            // and the copying below waits for it. The whole tree is walked once per launch and
            // then daily; otherwise only the root. It runs off this actor, so a walk of a big
            // archive doesn't hold up the statuses or `stop`.
            let whole = PartialFiles.sweepDue(lastSweep: lastPartialSweeps[destination.id], now: now())
            let sweep = Task.detached(priority: .utility) { try writer.cleanupPartials(wholeTree: whole) }
            sweepTask = sweep
            defer { sweepTask = nil }
            let result = try await sweep.value
            if whole, result.complete { lastPartialSweeps[destination.id] = now() }
            let removed = result.removed
            if removed > 0 {
                log?("\(destination.name): removed \(removed) old temp file\(removed == 1 ? "" : "s") left from earlier copies")
            }
        } catch WriteError.destinationGone {
            return .waiting(lastSeen: lastSeen[destination.id])
        } catch {
            // A leftover temp file is harmless; carry on copying.
        }

        var checkAll = full || fullChecksDue.contains(destination.id)
        if !checkAll {
            let missing = spotCheckMissing(destination, root: root)
            if !missing.isEmpty {
                queueMissing(missing, at: destination)
                // A check that is cut short (an unreadable folder) would stop at the same place
                // every run, so one started this way runs at most once a day.
                if now().timeIntervalSince(lastSpotFullCheck[destination.id] ?? .distantPast) >= 86_400 {
                    lastSpotFullCheck[destination.id] = now()
                    log?("\(destination.name): copies DewPoint made are missing there, so checking every copy")
                    checkAll = true
                }
            }
        }
        if checkAll {
            publish(.checking, for: destination.id)
            switch await requeueMissing(for: destination, root: root) {
            case .gone:
                return .waiting(lastSeen: lastSeen[destination.id])
            case .done:
                if fullChecksDue.remove(destination.id) != nil { fullChecksDone.insert(destination.id) }
            case .cutShort:
                break
            }
        }

        progress[destination.id] = nil
        // Items tried in this run that failed; not tried again in it.
        var skipped: Set<ItemKey> = []
        var failuresInARow = 0
        var timeoutsInARow = 0
        // Per source scope: the last read failure's reason, and how many in a row had it.
        var readFailures: [String: (reason: String, count: Int)] = [:]
        var fullInStreak = false
        var verifyFailures = 0
        let problemsLast = hitItemFailureLimit.remove(destination.id) == nil
        while !stopRequested {
            let batch: [SourceItem]
            do {
                // A source whose scan failed (it can't be read or found) waits: its own
                // attention text says why, and its items aren't tried one by one or listed
                // as problems.
                let blocked = Set(sourceProblems.keys.map { sources[$0].scope })
                    .union(readPauses.keys.map { sources[$0].scope })
                batch = try ledger.pending(for: destination.id, limit: Self.batchSize + skipped.count,
                                           excluding: blocked, problemsLast: problemsLast)
                    .filter { !skipped.contains(ItemKey($0)) }
            } catch {
                break
            }
            if batch.isEmpty {
                // Nothing to copy yet, but a scan may still find more.
                guard !scanningSources.isEmpty, !Task.isCancelled else { break }
                publish(.checking, for: destination.id)
                progress[destination.id] = nil
                await waitForScans()
                continue
            }

            for item in batch {
                if stopRequested { break }
                if let paused = checkDisk() { return paused }
                publish(progressStatus(for: destination.id), for: destination.id)
                switch await copy(item, to: destination.id, with: writer, verifyFailures: &verifyFailures) {
                case .copied:
                    readFailures[item.scope] = nil
                    failuresInARow = 0
                    timeoutsInARow = 0
                    fullInStreak = false
                    if let last = progress[destination.id] {
                        progress[destination.id] = (at: last.at, pending: max(0, last.pending - 1),
                                                    pendingBytes: max(0, last.pendingBytes - item.size))
                    }
                case .skipped(let reason):
                    skipped.insert(ItemKey(item))
                    if let reason { recordProblem(item, at: destination.id, reason) }
                case .sourceReadFailed(let reason):
                    skipped.insert(ItemKey(item))
                    recordProblem(item, at: destination.id, reason)
                    var streak = readFailures[item.scope] ?? (reason: reason, count: 0)
                    streak = streak.reason == reason ? (reason, streak.count + 1) : (reason, 1)
                    readFailures[item.scope] = streak
                    if streak.count >= Self.sourceFailureLimit,
                       let index = sources.firstIndex(where: { $0.scope == item.scope }), readPauses[index] == nil {
                        // Its other items wait (see `blocked` above) instead of each failing the same way.
                        let name = StatusWords.scopeName(item.scope)
                        let why = reason.hasPrefix("Couldn't read it from \(name): ")
                            ? String(reason.dropFirst("Couldn't read it from \(name): ".count)) : reason
                        readPauses[index] = "\(name) isn't handing over files just now: \(why) Trying again at the next run."
                        log?("\(name): \(streak.count) items in a row couldn't be read, all the same way, so its other items wait for the next run")
                    }
                case .notRecorded:
                    skipped.insert(ItemKey(item))
                case .cachingUnsupported:
                    // Every copy would fail the same way, so stop at once.
                    return Self.cachingUnsupportedStatus(destination)
                case .verifyFailed:
                    // Not counted as a failure in a row: the copy was written, it just came back wrong.
                    skipped.insert(ItemKey(item))
                    recordProblem(item, at: destination.id, "Didn't match after writing to \(destination.name).")
                    if verifyFailures >= Self.verifyFailureLimit {
                        return .needsAttention("Copies to \(destination.name) don't match after writing. The NAS may have a disk problem.")
                    }
                case .failed(let error):
                    skipped.insert(ItemKey(item))
                    var isFull = false
                    if case WriteError.destinationFull = error { isFull = true }
                    // Making room on the NAS is the user's to do.
                    recordProblem(item, at: destination.id, Self.shortReason(error), needsUser: isFull)
                    failuresInARow += 1
                    if isFull { fullInStreak = true }
                    // A full NAS still takes the tiny probe file, so the probe can't tell.
                    if fullInStreak, failuresInARow >= Self.failureLimit {
                        return .needsAttention("Copying to \(destination.name) keeps failing: \(Self.shortReason(error)). Is it full?")
                    }
                    if failuresInARow >= Self.itemFailureLimit {
                        // Alternate: if the newest items are themselves what fails, the run
                        // after next goes on past them.
                        if problemsLast { hitItemFailureLimit.insert(destination.id) }
                        return .needsAttention("Copying to \(destination.name) keeps failing: \(Self.shortReason(error)).")
                    }
                    if failuresInARow % Self.failureLimit == 0 {
                        // The destination, or just these files (a name the share refuses)? The
                        // resolver writes a probe file: if that works, the rest are tried.
                        if case .failure(let problem) = await resolver.resolve(destination) {
                            return problemStatus(problem, destination)
                        }
                        log?("\(destination.name) still takes files, so carrying on with the rest")
                    }
                case .destinationGone:
                    // A network error can come from the source too (iCloud timing out), so ask
                    // the resolver, which probes the destination, before calling it gone.
                    guard case .success = await resolver.resolve(destination) else {
                        return .waiting(lastSeen: lastSeen[destination.id])
                    }
                    skipped.insert(ItemKey(item))
                    recordProblem(item, at: destination.id, "Timed out while copying.")
                    // A NAS that answers the probe but never takes a write must not be tried for ever.
                    timeoutsInARow += 1
                    if timeoutsInARow >= Self.failureLimit {
                        return .needsAttention("Copying to \(destination.name) keeps timing out. It answers, but doesn't take files.")
                    }
                }
            }
        }

        // A cancelled run's scans may have been cut short, so it is never caught up.
        if scanningSources.isEmpty, !Task.isCancelled, let stats = try? ledger.stats(for: destination.id) {
            let lastCopy = (try? ledger.lastCopy(for: destination.id)) ?? nil
            // A copy that couldn't be read back isn't known to be good, so it isn't caught up.
            let unreadable = (try? unreadableCount(for: destination.id)) ?? 0
            unreadableWhenCounted[destination.id] = unreadable
            if stats.pending == 0 {
                return unreadable == 0 ? .caughtUp(lastCopy: lastCopy) : .copiedAllBut(failed: unreadable, lastCopy: lastCopy)
            }
            // Every item still pending was tried in this run and failed: nothing more can
            // be done now, so the lists, checksums and audit go ahead (see `finish`).
            if !stopRequested, onlyFailedLeft(for: destination.id, skipped: skipped) {
                return .copiedAllBut(failed: stats.pending + unreadable, lastCopy: lastCopy)
            }
        }
        return copyingStatus(for: destination.id)
    }

    /// Whether every item pending for the destination (of any source, also one that can't be
    /// read just now) is among `skipped`, the items that failed in this run.
    private func onlyFailedLeft(for destination: DestinationID, skipped: Set<ItemKey>) -> Bool {
        guard !skipped.isEmpty,
              let pending = try? ledger.pending(for: destination, limit: skipped.count + 1) else { return false }
        return pending.count <= skipped.count && pending.allSatisfy { skipped.contains(ItemKey($0)) }
    }

    /// Copies one item. It stays pending unless the copy fully succeeds. A copy that reads
    /// back wrong is tried once more at once; every such failure adds to `verifyFailures`,
    /// and none is retried once that reaches the limit.
    private func copy(_ item: SourceItem, to destination: DestinationID, with writer: SafeWriter,
                      verifyFailures: inout Int) async -> Outcome {
        guard let index = sources.firstIndex(where: { $0.scope == item.scope }) else {
            log?("Not copied to \(name(of: destination)): \(item.name): Its source is no longer set up.")
            return .skipped("Its source is no longer set up.")
        }
        // A source whose scan failed (it can't be read or found) waits (see `run`).
        if sourceProblems[index] != nil || readPauses[index] != nil { return .skipped(nil) }
        let source = sources[index]
        let relativePath: String
        do {
            relativePath = try path(for: item, folderName: source.folderName)
        } catch {
            log?("Not copied to \(name(of: destination)): \(item.name): Couldn't give it a name in the archive.")
            return .skipped("Couldn't give it a name in the archive.")
        }

        var outcome = await attempt(item, from: index, at: relativePath, to: destination, with: writer)
        if case .verifyFailed = outcome {
            verifyFailures += 1
            if verifyFailures < Self.verifyFailureLimit {
                outcome = await attempt(item, from: index, at: relativePath, to: destination, with: writer)
                if case .verifyFailed = outcome { verifyFailures += 1 }
            }
        }
        await source.release(item)
        return outcome
    }

    /// One try at copying an item, without giving it back to its source.
    private func attempt(_ item: SourceItem, from index: Int, at relativePath: String,
                         to destination: DestinationID, with writer: SafeWriter) async -> Outcome {
        let source = sources[index]
        let started = now()
        let outcome: Outcome
        do {
            let result = try await writer.write(relativePath: relativePath,
                                                expectedSize: item.size > 0 ? item.size : nil) { sink in
                try await source.export(item, into: sink)
            }
            let finished = now()
            lastSeen[destination] = finished
            recordRate(bytes: result.size, seconds: finished.timeIntervalSince(started))
            do {
                try ledger.markCopied(item, to: destination, result: result, at: finished)
                outcome = .copied
                if item.kind == .photo, item.size <= 0 { unsizedCopies += 1 }
                log?("Copied to \(name(of: destination)): \(result.relativePath), \(result.size) bytes, "
                     + "SHA-256 \(result.sha256) matched on reading back"
                     + (result.versionedPrevious.map { ", the earlier copy moved to \($0)" } ?? ""))
            } catch {
                outcome = .notRecorded
                log?("Copied to \(name(of: destination)) but couldn't record it, so it will be copied again: "
                     + "\(result.relativePath): \(Self.shortReason(error))")
            }
            return outcome
        } catch WriteError.destinationGone {
            outcome = .destinationGone
        } catch SourceError.accessDenied {
            sourceProblems[index] = Self.accessMessage(for: source)
            // The source's own attention text covers every item, so none is listed.
            outcome = .skipped(nil)
        } catch SourceError.accessLimited {
            sourceProblems[index] = Self.limitedAccessMessage
            outcome = .skipped(nil)
        } catch is SourceError {
            outcome = .skipped("Gone from the source before it could be copied.")
        } catch let error as SourceReadError {
            // The source's fault, not the destination's: listed, but not counted against it.
            outcome = .sourceReadFailed(Self.sourceReadReason(scope: source.scope, error: error.underlying))
        } catch WriteError.sizeMismatch {
            outcome = .skipped("Changed at the source while it was being copied.")
        } catch WriteError.verifyFailed {
            outcome = .verifyFailed
        } catch WriteError.cachingUnsupported {
            outcome = .cachingUnsupported
        } catch is CancellationError {
            outcome = .skipped(nil)
        } catch {
            outcome = .failed(error)
        }
        logFailure(outcome, item, relativePath, destination)
        return outcome
    }

    private func logFailure(_ outcome: Outcome, _ item: SourceItem, _ relativePath: String, _ destination: DestinationID) {
        guard let log else { return }
        let name = name(of: destination)
        switch outcome {
        case .copied, .notRecorded, .skipped(nil):
            // A source that can't be read is logged once, as the status it causes, not per item.
            break
        case .skipped(let reason?), .sourceReadFailed(let reason):
            log("Not copied to \(name): \(item.name): \(reason)")
        case .failed(let error):
            log("Couldn't write to \(name): \(relativePath): \(Self.shortReason(error))")
        case .verifyFailed:
            log("Didn't match on reading back from \(name): \(relativePath)")
        case .cachingUnsupported:
            log("Couldn't read back from \(name) with caching off: \(relativePath)")
        case .destinationGone:
            log("Lost \(name) while copying \(relativePath)")
        }
    }

    /// The item's permanent path: reused if assigned, otherwise the natural path made
    /// unique among the paths already given out in that folder.
    private func path(for item: SourceItem, folderName: String?) throws -> String {
        if let assigned = try ledger.assignedPath(for: item.id, kind: item.kind) { return assigned }
        let wanted = Paths.relativePath(for: item, folderName: folderName)
        func claim() throws -> String {
            let candidate = try ledger.freePath(wanted)
            try ledger.assignPath(candidate, to: item.id, kind: item.kind)
            return candidate
        }
        let claimed: String
        do {
            claimed = try claim()
        } catch {
            // Another item took the same path in the meantime: pick again, once.
            claimed = try claim()
        }
        return try ledger.assignedPath(for: item.id, kind: item.kind) ?? claimed
    }

    /// How a check of every copy at a destination ended.
    private enum CheckEnd {
        /// Every copy was looked at.
        case done
        /// Stopped, or stopped at something odd while the destination is still there.
        case cutShort
        case gone
    }

    /// Queues copies whose file is plainly missing (ENOENT) at the destination. Any other
    /// error stops the check, and the resolver is asked whether the destination is still
    /// there.
    ///
    /// An unmounted share makes every file look missing, so before a chunk's missing files
    /// are queued, the root must still be there; if not, nothing from that chunk is queued
    /// and the check stops. A missing top folder (such as `Photos`) with the root there
    /// means its files are missing: once the resolver has found the destination there and
    /// writable again, they are queued and the check goes on.
    ///
    /// The looking (an lstat per copy, hundreds of thousands on a NAS) is done off this
    /// actor a chunk at a time, so the statuses and `stop` don't wait behind it. A stop
    /// ends the chunk being looked at; what it had found is not queued (the check is cut
    /// short either way, and the next one looks again).
    private func requeueMissing(for destination: Destination, root: URL) async -> CheckEnd {
        let ledger = ledger
        let id = destination.id
        let read = Task.detached(priority: .utility) { try? ledger.auditCandidates(for: id, limit: Int.max) }
        let candidates = await read.value
        // A stop waits for this one read (it can't be cut off part way, and the ledger
        // answers nothing else meanwhile), but not for anything after it.
        guard let copies = candidates, !stopRequested else { return .cutShort }
        let exists = fileExists
        var topsLookedAt: Set<String> = []
        var start = 0
        while start < copies.count {
            if stopRequested { return .cutShort }
            let paths = copies[start..<min(start + Self.checkChunk, copies.count)].map(\.relativePath)
            let looked = topsLookedAt
            let look = Task.detached(priority: .utility) {
                Self.lookForMissing(paths, under: root, topsLookedAt: looked, exists: exists)
            }
            checkTask = look
            let found = await look.value
            checkTask = nil
            if found.stopped || stopRequested { return .cutShort }
            if found.failed {
                return await destinationStillThere(destination) ? .cutShort : .gone
            }
            let missing = found.missing
            if !missing.isEmpty {
                guard found.rootThere else {
                    return await destinationStillThere(destination) ? .cutShort : .gone
                }
                for (top, there) in found.tops {
                    topsLookedAt.insert(top)
                    // Only a plain "not there" is missing; anything else cuts the check short.
                    guard let there else {
                        return await destinationStillThere(destination) ? .cutShort : .gone
                    }
                    if there { continue }
                    guard await destinationStillThere(destination) else { return .gone }
                    log?("\(destination.name): \(top) is missing, copying it again")
                }
                for path in missing {
                    let removed = (try? ledger.isRemovedAtSource(relativePath: path, for: destination.id)) ?? false
                    do {
                        try ledger.markAudited(relativePath: path, for: destination.id, ok: false,
                                               reason: Auditor.missingReason(removedAtSource: removed), at: now())
                    } catch {
                        // Not queued, so the check is not done: it stays due and runs again.
                        log?("Missing at \(destination.name), and couldn't record it, so the full check "
                             + "will run again: \(path): \(Self.shortReason(error))")
                        return .cutShort
                    }
                    log?(removed ? "Missing at \(destination.name), no longer in the source, so not copied again: \(path)"
                                 : "Missing at \(destination.name), copying it again: \(path)")
                }
            }
            start += Self.checkChunk
        }
        return .done
    }

    /// What one chunk of the full check found (see `lookForMissing`).
    struct MissingLook: Sendable {
        /// Copies plainly missing (ENOENT), in order.
        var missing: [String] = []
        /// A copy could be looked at only with an error other than ENOENT: the chunk stopped there.
        var failed = false
        /// Its task was cancelled (a stop) before the end of the chunk.
        var stopped = false
        /// With copies missing: whether the root is there (false also if looking failed).
        var rootThere = false
        /// With copies missing and the root there: each of their top folders not looked at
        /// before, sorted, with whether it is there (nil: looking failed, and the list ends there).
        var tops: [(name: String, there: Bool?)] = []
    }

    /// Looks for each of `paths` under `root`, off the engine. Stops at the first error
    /// other than ENOENT, or when its task is cancelled. Missing copies are only half the
    /// answer: the root, and the top folders they are in, are looked at too.
    static func lookForMissing(_ paths: [String], under root: URL, topsLookedAt: Set<String>,
                               exists: (URL) throws -> Bool) -> MissingLook {
        var look = MissingLook()
        for path in paths {
            if Task.isCancelled {
                look.stopped = true
                return look
            }
            do {
                if try !exists(root.appendingPathComponent(path)) { look.missing.append(path) }
            } catch {
                look.failed = true
                return look
            }
        }
        guard !look.missing.isEmpty else { return look }
        look.rootThere = (try? exists(root)) == true
        guard look.rootThere else { return look }
        let tops = Set(look.missing.compactMap { $0.split(separator: "/").first.map(String.init) })
        for top in tops.sorted() where !topsLookedAt.contains(top) {
            let there = try? exists(root.appendingPathComponent(top))
            look.tops.append((top, there))
            if there == nil { break }
        }
        return look
    }

    /// Which of a few copies are plainly missing (ENOENT) while the root is there. Any other
    /// error is no answer (none): the run goes on as usual, and the next run looks again.
    private func spotCheckMissing(_ destination: Destination, root: URL) -> [String] {
        guard let paths = try? ledger.spotCheckPaths(for: destination.id, newest: Self.spotCheckNewest,
                                                     random: Self.spotCheckRandom) else { return [] }
        do {
            let missing = try paths.filter { try !fileExists(root.appendingPathComponent($0)) }
            return try missing.isEmpty || !fileExists(root) ? [] : missing
        } catch {
            return []
        }
    }

    /// Marks copies found missing: copied again, or if gone from the source, listed.
    private func queueMissing(_ paths: [String], at destination: Destination) {
        for path in paths {
            let removed = (try? ledger.isRemovedAtSource(relativePath: path, for: destination.id)) ?? false
            do {
                try ledger.markAudited(relativePath: path, for: destination.id, ok: false,
                                       reason: Auditor.missingReason(removedAtSource: removed), at: now())
            } catch {
                log?("Missing at \(destination.name), and couldn't record it: \(path): \(Self.shortReason(error))")
                continue
            }
            log?(removed ? "Missing at \(destination.name), no longer in the source, so not copied again: \(path)"
                         : "Missing at \(destination.name), copying it again: \(path)")
        }
    }

    /// Asked when the full check runs into something odd. Either way the check stops.
    private func destinationStillThere(_ destination: Destination) async -> Bool {
        if case .success = await resolver.resolve(destination) { return true }
        return false
    }

    // MARK: Disk and progress

    /// Nil if there is room to copy; otherwise the paused status.
    private func checkDisk() -> ArchiveStatus? {
        let free = disk.freeBytes()
        let needed = pausedForDisk ? floor + Self.resumeMargin : floor
        if free < needed {
            pausedForDisk = true
            return .pausedLowDisk(free: free)
        }
        pausedForDisk = false
        return nil
    }

    /// The copying status, from the ledger at most once per `progressInterval`.
    private func progressStatus(for destination: DestinationID) -> ArchiveStatus {
        let time = now()
        if let last = progress[destination], time.timeIntervalSince(last.at) < Self.progressInterval {
            return copyingStatus(pending: last.pending, pendingBytes: last.pendingBytes)
        }
        guard let stats = try? ledger.stats(for: destination) else { return copyingStatus(pending: 0, pendingBytes: 0) }
        // The ring and source counts at the same pace, so they move during a long copy. Not
        // at the first count of a stretch of copying: a scan's end has just counted them.
        if progress[destination] != nil { refreshReportInBackground(for: destination) }
        progress[destination] = (at: time, pending: stats.pending, pendingBytes: stats.pendingBytes)
        return copyingStatus(pending: stats.pending, pendingBytes: stats.pendingBytes)
    }

    private func copyingStatus(for destination: DestinationID) -> ArchiveStatus {
        guard let stats = try? ledger.stats(for: destination) else { return copyingStatus(pending: 0, pendingBytes: 0) }
        return copyingStatus(pending: stats.pending, pendingBytes: stats.pendingBytes)
    }

    private func copyingStatus(pending: Int, pendingBytes: Int64) -> ArchiveStatus {
        let soFar = !scanningSources.isEmpty
        let bytes = recent.reduce(Int64(0)) { $0 + $1.bytes }
        let seconds = recent.reduce(0) { $0 + $1.seconds }
        let eta: TimeInterval? = seconds > 0 && bytes > 0
            ? Double(pendingBytes) / (Double(bytes) / seconds)
            : nil
        return .copying(remaining: pending, eta: eta, soFar: soFar)
    }

    private func recordRate(bytes: Int64, seconds: TimeInterval) {
        recent.append((bytes: bytes, seconds: max(0, seconds)))
        if recent.count > Self.rateWindow { recent.removeFirst(recent.count - Self.rateWindow) }
    }

    // MARK: Problems and attention text

    static let checksumsFile = "SHA256SUMS"

    /// Best effort: a ledger that can't record a problem can't record a copy either, and
    /// the item stays pending.
    private func recordProblem(_ item: SourceItem, at destination: DestinationID, _ reason: String,
                               needsUser: Bool = false) {
        try? ledger.recordProblem(item, for: destination, reason: reason, needsUser: needsUser, at: now())
    }

    private static func cachingUnsupportedStatus(_ destination: Destination) -> ArchiveStatus {
        .needsAttention(StatusWords.cantBeChecked(destination.name))
    }

    private var currentSourceProblem: String? {
        sourceProblems.keys.sorted().first.flatMap { sourceProblems[$0] }
            ?? readPauses.keys.sorted().first.flatMap { readPauses[$0] }
    }

    /// The error's description, at most 80 characters.
    /// Why an item couldn't be read from its source, as its problem says it.
    public static func sourceReadReason(scope: String, error: Error) -> String {
        "Couldn't read it from \(StatusWords.scopeName(scope)): \(shortReason(error))"
    }

    private static func shortReason(_ error: Error) -> String {
        let text: String
        switch error {
        case WriteError.io(let message), WriteError.destinationFull(let message): text = message
        default: text = error.localizedDescription
        }
        return String(text.prefix(80))
    }

    static let limitedAccessMessage = StatusWords.photosAccessLimited

    private static func accessMessage(for source: any Source) -> String {
        if source.kinds.contains(.photo) || source.kinds.contains(.sharedPhoto) {
            return StatusWords.photosAccessOff
        }
        if let folderName = source.folderName { return StatusWords.cantRead(folderName) }
        return StatusWords.cantRead(source.kinds.contains(.driveFile) ? "iCloud Drive" : "the folder")
    }
}
