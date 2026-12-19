import Foundation

/// What the app's last check found at a destination.
public enum Presence: Equatable, Sendable {
    case present
    case away
    case problem(DestinationProblem)
}

/// Where the app's current run is.
public enum RunPhase: Equatable, Sendable {
    case idle
    /// Scanning the sources: nothing the engine said before can be called caught up.
    case scanning
    /// Copying (and, when caught up, writing lists and checking copies).
    case copying
}

/// How the app turns the engine's statuses and its own presence checks into what the menu
/// shows, when it checks for each destination and when it starts a run.
public enum DisplayRules {
    /// While a destination is away there is no disk to wake, so it is looked for every minute.
    public static let awayCheckInterval: TimeInterval = 60
    /// While it is there and idle, every ten minutes, so the NAS's disks can sleep. A run
    /// checks it again before copying, and losing it mid-run shows in the writes.
    public static let presentCheckInterval: TimeInterval = 600
    /// The minute timer can fire a little early.
    static let slack: TimeInterval = 5

    /// The status to show for one destination.
    /// - While a run scans, "checking" (an engine status from before the scan may be an old
    ///   "caught up"); only attention is shown over it.
    /// - Later in a run the engine's word is freshest; before the engine has one, "checking".
    /// - Otherwise a fresher presence check wins: a folder to choose again needs attention,
    ///   and a destination that is away shows as waiting (never as an old "caught up" over
    ///   new files waiting for it), unless the engine already says it needs attention.
    /// - A `.checking` left from a stopped run means nothing is known: nil.
    public static func status(engine: ArchiveStatus?, presence: Presence?, phase: RunPhase,
                              destinationName: String, lastSeen: Date?) -> ArchiveStatus? {
        switch phase {
        case .scanning:
            if case .needsAttention = engine { return engine }
            return .checking
        case .copying:
            return engine ?? .checking
        case .idle:
            break
        }
        let engine = engine == .checking ? nil : engine
        switch presence {
        case .problem:
            // The engine's own words for the same thing.
            return .needsAttention(StatusWords.chooseAgain(destinationName))
        case .away:
            switch engine {
            case .needsAttention, .waiting: return engine
            default: return .waiting(lastSeen: lastSeen)
            }
        case .present, nil:
            return engine
        }
    }

    /// What an engine status says about whether the destination is there, if anything.
    public static func presence(from status: ArchiveStatus?) -> Presence? {
        switch status {
        case .waiting: return .away
        case .copying, .caughtUp, .copiedAllBut, .pausedLowDisk: return .present
        case .checking, .needsAttention, nil: return nil
        }
    }

    /// Whether to look for a destination now. `lastCheck` is when the last check started: a
    /// check of a NAS that is off can take the whole 10 s timeout, and stamping its end would
    /// push the next one a whole tick later.
    public static func checkDue(presence: Presence?, lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck, presence != nil else { return true }
        let interval = presence == .present ? presentCheckInterval : awayCheckInterval
        return now.timeIntervalSince(lastCheck) >= interval - slack || now < lastCheck
    }

    /// How long an answer that came after the presence check's time limit stays usable.
    public static let lateAnswerLife: TimeInterval = 120

    /// A check that timed out and later ended present (a share being mounted again can take
    /// longer than the limit): the next decision counts the destination as there at once,
    /// rather than waiting for the next tick to find out again. Stale answers are ignored.
    public static func lateAnswerCountsAsThere(endedPresentAt: Date?, now: Date) -> Bool {
        guard let endedPresentAt else { return false }
        let age = now.timeIntervalSince(endedPresentAt)
        return age >= 0 && age <= lateAnswerLife
    }

    /// Whether a check should start a run: a destination that has just appeared starts one
    /// at once, otherwise the schedule decides, and only if something is there to copy to.
    /// A manual schedule never starts one.
    public static func shouldStartRun(schedule: RunSchedule, appeared: Bool, anyPresent: Bool,
                                      lastRun: Date?, now: Date, calendar: Calendar = .current) -> Bool {
        guard schedule.runsOnItsOwn else { return false }
        if appeared { return true }
        return anyPresent && schedule.isDue(lastRun: lastRun, now: now, calendar: calendar)
    }

    /// Whether a run that started at `runStarted` reached a destination (the engine found it
    /// there and got past resolving it), whatever it shows now: a source's attention laid
    /// over its status doesn't mean the destination wasn't checked.
    public static func reached(lastSeen: Date?, runStarted: Date) -> Bool {
        guard let lastSeen else { return false }
        return lastSeen >= runStarted
    }
}

/// Where Needs a look leads: the place that fixes its cause.
public enum AttentionFix: Equatable, Sendable {
    /// The Problems window for this destination, which has problems listed.
    case problems(DestinationID)
    /// System Settings, Privacy, Photos: access is off or limited.
    case photosAccess
    /// DewPoint's settings, Sources: a source folder (or iCloud Drive) can't be read or found.
    case sources
    /// DewPoint's settings, Destinations: a destination folder to choose again (or another).
    case destinations
}

extension DisplayRules {
    /// The fix for an attention text, or nil when nothing in reach fixes it (a NAS that keeps
    /// failing, a scan that failed and is tried again): the row's text says what to do. The
    /// text is compared whole with each text that has a fix, made again from the names of the
    /// destinations and the scopes of the sources copied, so it can't drift from the engine's.
    public static func fix(forAttention text: String, destinationNames: [String], scopes: [String]) -> AttentionFix? {
        fixes(destinationNames: destinationNames, scopes: scopes)[text]
    }

    /// Every attention text that has a fix, with it.
    static func fixes(destinationNames: [String], scopes: [String]) -> [String: AttentionFix] {
        var fixes: [String: AttentionFix] = [
            StatusWords.photosAccessOff: .photosAccess,
            StatusWords.photosAccessLimited: .photosAccess,
            StatusWords.cantRead("the folder"): .sources,
        ]
        for name in destinationNames {
            fixes[StatusWords.chooseAgain(name)] = .destinations
            fixes[StatusWords.cantBeChecked(name)] = .destinations
        }
        for scope in scopes where scope != "photos" {
            fixes[StatusWords.cantRead(StatusWords.scopeName(scope))] = .sources
            fixes[StatusWords.sourceGone(scope)] = .sources
        }
        return fixes
    }

    /// Where the header's Needs a look leads, from each destination shown (in order) with its
    /// name, status and count of problems that need a look, and the scopes of the sources copied. A
    /// cause with a fix comes first (it holds up everything else, and its problems are not
    /// listed), then the first destination with problems. Nil: nothing to open, so the header
    /// isn't a button.
    public static func attentionFix(
        _ destinations: [(id: DestinationID, name: String, status: ArchiveStatus?, problems: Int)],
        scopes: [String]) -> AttentionFix? {
        let fixes = fixes(destinationNames: destinations.map(\.name), scopes: scopes)
        for destination in destinations {
            if case .needsAttention(let text) = destination.status, let fix = fixes[text] { return fix }
        }
        return destinations.first { $0.problems > 0 }.map { .problems($0.id) }
    }

    /// The problems to list: those from sources still copied, as the header counts them. A
    /// source that is off has its items marked removed and counts nowhere else; turning it
    /// on again brings its problems back.
    public static func listed(_ problems: [ItemProblem], activeScopes: Set<String>) -> [ItemProblem] {
        problems.filter { activeScopes.contains($0.scope) }
    }
}

/// Which attention texts have been notified, so each is notified once, also across engine
/// rebuilds. Kept per destination id and text; a text shown at several destinations at once
/// (a source that can't be read) is notified once.
public struct AttentionNotices: Equatable, Sendable {
    private var notified: Set<String> = []

    public init() {}

    /// Takes the statuses shown now (nil or `.checking`: not known yet, which forgets nothing) and the ids
    /// of every destination still set up; returns the texts to notify.
    public mutating func update(_ shown: [DestinationID: ArchiveStatus?], destinations: Set<DestinationID>) -> [String] {
        notified = notified.filter { destinations.contains(Self.id(of: $0)) }
        var post: [String] = []
        for (id, status) in shown.sorted(by: { $0.key < $1.key }) {
            // Not known yet (a new engine, or a scan going): forgets nothing.
            guard let status, status != .checking else { continue }
            let mine = notified.filter { Self.id(of: $0) == id }
            if case .needsAttention(let text) = status {
                let key = Self.key(id, text)
                notified.subtract(mine.subtracting([key]))
                if !notified.contains(key) {
                    let alreadyShown = notified.contains { Self.text(of: $0) == text }
                    notified.insert(key)
                    if !alreadyShown, !post.contains(text) { post.append(text) }
                }
            } else {
                notified.subtract(mine)
            }
        }
        return post
    }

    private static func key(_ id: DestinationID, _ text: String) -> String { "\(id)\n\(text)" }
    private static func id(of key: String) -> String { String(key.prefix { $0 != "\n" }) }
    private static func text(of key: String) -> String {
        key.firstIndex(of: "\n").map { String(key[key.index(after: $0)...]) } ?? ""
    }
}

/// DewPoint's own presence probe files, `.dewpoint-probe-<uuid>`. One can be left behind if
/// the NAS went away between writing and removing it; those over an hour old are removed
/// after the next good probe. Nothing else at a destination is ever removed this way.
public enum ProbeFiles {
    public static let prefix = ".dewpoint-probe-"
    public static let leftoverAge: TimeInterval = 3600

    public static func isLeftover(name: String, modified: Date, now: Date) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        guard UUID(uuidString: String(rest)) != nil else { return false }
        return now.timeIntervalSince(modified) > leftoverAge
    }
}

/// DewPoint's own temp files, `.partial-<uuid>-<name>`. One is left behind when the app is
/// quit or the NAS goes away mid-copy. The engine removes those over an hour old at the
/// start of a run, before any copy begins; nothing else is.
public enum PartialFiles {
    public static let prefix = ".partial-"
    public static let leftoverAge: TimeInterval = 3600
    public static let sweepInterval: TimeInterval = 24 * 3600

    /// Whether `name` is `.partial-<UUID>-<anything>` and was last changed over an hour ago.
    public static func isLeftover(name: String, modified: Date, now: Date) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        let uuidLength = 36
        guard rest.count > uuidLength else { return false }
        let uuidEnd = rest.index(rest.startIndex, offsetBy: uuidLength)
        guard rest[uuidEnd] == "-", UUID(uuidString: String(rest[..<uuidEnd])) != nil else { return false }
        return now.timeIntervalSince(modified) > leftoverAge
    }

    /// One sweep per destination per app launch (`lastSweep` is nil until it has happened),
    /// then once a day, so a big archive isn't walked at every check.
    public static func sweepDue(lastSweep: Date?, now: Date) -> Bool {
        guard let lastSweep else { return true }
        return now.timeIntervalSince(lastSweep) >= sweepInterval || now < lastSweep
    }

    /// What a sweep did.
    public struct Sweep: Equatable, Sendable {
        public var removed: Int
        /// False if it stopped before looking everywhere it was to look.
        public var complete: Bool

        public init(removed: Int, complete: Bool) {
            self.removed = removed
            self.complete = complete
        }
    }

    /// Removes old `.partial-<uuid>-*` regular files anywhere under `root`, except in
    /// `.versions` (DewPoint writes no temp files there). Symbolic links and directories are
    /// never followed or removed. With `wholeTree` false only `root` itself is looked at.
    /// Stops when `shouldStop` (asked before each directory) says so, when the root is gone
    /// or at the first network error: a NAS going away mid-sweep is left alone.
    public static func sweep(root: URL, now: Date, wholeTree: Bool = true,
                             shouldStop: () -> Bool = { false },
                             failed: (String, Int32) -> Void = { _, _ in }) -> Sweep {
        var removed = 0
        var pending = [root.path]
        while let dir = pending.popLast() {
            if shouldStop() { return Sweep(removed: removed, complete: false) }
            var rootInfo = stat()
            guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else {
                return Sweep(removed: removed, complete: false)
            }
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: dir)
            } catch {
                if SafeWriter.isNetworkLoss(error) { return Sweep(removed: removed, complete: false) }
                continue
            }
            for name in names {
                let path = dir + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0 else {
                    if isNetworkLoss(errno) { return Sweep(removed: removed, complete: false) }
                    continue
                }
                if info.st_mode & S_IFMT == S_IFDIR {
                    if wholeTree, !(dir == root.path && name == ".versions") { pending.append(path) }
                    continue
                }
                guard info.st_mode & S_IFMT == S_IFREG else { continue }
                let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
                guard isLeftover(name: name, modified: modified, now: now) else { continue }
                if unlink(path) == 0 {
                    removed += 1
                } else {
                    let code = errno
                    if isNetworkLoss(code) { return Sweep(removed: removed, complete: false) }
                    failed(path, code)
                }
            }
        }
        return Sweep(removed: removed, complete: true)
    }

    private static func isNetworkLoss(_ code: Int32) -> Bool {
        SafeWriter.isNetworkLoss(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
    }
}
