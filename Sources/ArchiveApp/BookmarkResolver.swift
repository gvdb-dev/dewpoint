import ArchiveCore
import Foundation

/// Proves a destination is there before anything is written to it.
///
/// Resolving the bookmark is not proof: with the NAS switched off, macOS keeps the share
/// listed as mounted, the bookmark resolves at once and says reachable, yet writes fail
/// after a long wait (NSCocoaError 512 wrapping ETIMEDOUT). So each check resolves the
/// bookmark with mounting allowed (an ejected share is mounted again, in about 4 s), then
/// writes, syncs and removes a probe file `.dewpoint-probe-<uuid>` at the folder's root.
/// After a good probe, DewPoint's own probe files left there over an hour ago (the NAS
/// went away mid-probe) are removed; nothing else is.
/// All of it runs on a thread of its own and must finish within `timeout`, or the
/// destination counts as away. The caller (the main thread, the engine) never waits longer.
/// A check that ends present after the limit (a share mounted again slowly) is remembered
/// and reported through `latePresent`, and the next resolve uses it at once.
///
/// After a good probe, `.partial-<uuid>-*` temp files over an hour old anywhere under the
/// folder are removed too, on a thread of their own, once per launch and then once a day.
final class BookmarkResolver: DestinationResolver, @unchecked Sendable {
    static let timeout: TimeInterval = 10

    private let lock = NSLock()
    /// Destinations with a check still going (perhaps stuck past its timeout). No second
    /// check is started for them, so a NAS that hangs can't pile up threads.
    private var checking: Set<DestinationID> = []
    /// The folder each destination resolved to, with its security-scoped access started.
    private var accessing: [DestinationID: URL] = [:]
    /// Checks that timed out and later ended present: when, and the folder.
    private var lateAnswers: [DestinationID: (at: Date, url: URL)] = [:]
    private var lastSweeps: [DestinationID: Date] = [:]
    private var sweeping: Set<DestinationID> = []
    private let log: @Sendable (String) -> Void
    private let bookmarkRefreshed: @Sendable (DestinationID, Data) -> Void
    private let latePresent: @Sendable (DestinationID) -> Void

    /// `bookmarkRefreshed` is handed new bookmark data when macOS says the old one is stale
    /// but it still resolved; it should be saved in place of the old one.
    /// `latePresent` is called when a check that had timed out ends present.
    init(log: @escaping @Sendable (String) -> Void,
         bookmarkRefreshed: @escaping @Sendable (DestinationID, Data) -> Void,
         latePresent: @escaping @Sendable (DestinationID) -> Void = { _ in }) {
        self.log = log
        self.bookmarkRefreshed = bookmarkRefreshed
        self.latePresent = latePresent
    }

    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> {
        let late: URL? = lock.withLock {
            guard let answer = lateAnswers.removeValue(forKey: d.id) else { return nil }
            return DisplayRules.lateAnswerCountsAsThere(endedPresentAt: answer.at, now: Date()) ? answer.url : nil
        }
        if let late {
            log("\(d.name): using the answer that came after the time limit: present")
            return .success(late)
        }
        let started = lock.withLock { checking.insert(d.id).inserted }
        guard started else { return .failure(.away) }
        let answer = Answer()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<URL, DestinationProblem>, Never>) in
            answer.set(continuation)
            let thread = Thread { [self] in
                let result = check(d)
                lock.withLock { _ = checking.remove(d.id) }
                if !answer.give(result) {
                    log("\(d.name): the check that timed out ended later with \(Self.describe(result))")
                    if case .success(let url) = result {
                        lock.withLock { lateAnswers[d.id] = (Date(), url) }
                        latePresent(d.id)
                    }
                }
            }
            thread.name = "DewPoint presence check"
            thread.qualityOfService = .utility
            thread.start()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.timeout) { [log] in
                if answer.give(.failure(.away)) {
                    log("\(d.name): no answer within \(Int(Self.timeout)) s, counted as away")
                }
            }
        }
    }

    /// Ends access to destinations no longer in use.
    func keepOnly(_ ids: Set<DestinationID>) {
        let dropped: [URL] = lock.withLock {
            let gone = accessing.filter { !ids.contains($0.key) }
            for id in gone.keys { accessing[id] = nil }
            return Array(gone.values)
        }
        for url in dropped { url.stopAccessingSecurityScopedResource() }
    }

    // MARK: The check (on its own thread)

    private func check(_ d: Destination) -> Result<URL, DestinationProblem> {
        var stale = false
        let url: URL
        do {
            // No .withoutMounting and no .withoutUI: the spike showed that with only
            // .withSecurityScope an ejected share is mounted again, silently, with the
            // credentials stored in the keychain and no prompt.
            url = try URL(resolvingBookmarkData: d.bookmark, options: [.withSecurityScope],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            log("\(d.name): bookmark didn't resolve: \(Self.describe(error))")
            return .failure(.away)
        }
        let root = startAccess(url, for: d)
        if stale {
            if let data = try? root.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil,
                                                 relativeTo: nil) {
                bookmarkRefreshed(d.id, data)
                log("\(d.name): bookmark was stale and has been renewed")
            } else {
                log("\(d.name): bookmark is stale and couldn't be renewed")
            }
        }
        return probe(root, d)
    }

    /// Starts security-scoped access once per destination and folder, and returns the URL
    /// that holds it.
    private func startAccess(_ url: URL, for d: Destination) -> URL {
        // Only one check per destination runs at a time, so this can't race with itself.
        if let held = lock.withLock({ accessing[d.id] }), held.path == url.path { return held }
        guard url.startAccessingSecurityScopedResource() else {
            // The probe will fail with EPERM and say so; tried again at the next check.
            log("\(d.name): access to \(url.path) wasn't granted")
            return url
        }
        let previous: URL? = lock.withLock {
            defer { accessing[d.id] = url }
            return accessing[d.id]
        }
        previous?.stopAccessingSecurityScopedResource()
        return url
    }

    /// Writes, syncs and removes a probe file. The write is what proves the NAS is there.
    private func probe(_ root: URL, _ d: Destination) -> Result<URL, DestinationProblem> {
        let file = root.appendingPathComponent("\(ProbeFiles.prefix)\(UUID().uuidString)")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return failed(errno, root, d, "create the probe file") }
        let bytes = Array("dewpoint\n".utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let writeError = written == bytes.count ? 0 : (written < 0 ? errno : EIO)
        let syncError = writeError == 0 && fsync(fd) != 0 ? errno : 0
        let closeError = close(fd) != 0 ? errno : 0
        let error = writeError != 0 ? writeError : (syncError != 0 ? syncError : closeError)
        if unlink(file.path) != 0 {
            log("\(d.name): couldn't remove the probe file \(file.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        if error != 0 { return failed(error, root, d, "write the probe file") }
        removeLeftoverProbes(at: root, d)
        sweepPartialsIfDue(at: root, d)
        return .success(root)
    }

    private func removeLeftoverProbes(at root: URL, _ d: Destination) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        let now = Date()
        for name in names where name.hasPrefix(ProbeFiles.prefix) {
            let path = root.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard ProbeFiles.isLeftover(name: name, modified: modified, now: now) else { continue }
            if unlink(path) == 0 {
                log("\(d.name): removed a probe file left from an earlier check: \(name)")
            } else {
                log("\(d.name): couldn't remove the leftover probe file \(name): \(String(cString: strerror(errno)))")
            }
        }
    }

    /// Removes our own old `.partial-*` temp files, in the background, if one is due.
    private func sweepPartialsIfDue(at root: URL, _ d: Destination) {
        let now = Date()
        let due = lock.withLock { () -> Bool in
            guard !sweeping.contains(d.id), PartialFiles.sweepDue(lastSweep: lastSweeps[d.id], now: now) else {
                return false
            }
            sweeping.insert(d.id)
            lastSweeps[d.id] = now
            return true
        }
        guard due else { return }
        let thread = Thread { [self] in
            let removed = PartialFiles.sweep(root: root, now: Date()) { [log] path, code in
                log("\(d.name): couldn't remove the old temp file \(path): \(String(cString: strerror(code)))")
            }
            lock.withLock { _ = sweeping.remove(d.id) }
            log("\(d.name): removed \(removed) old temp file\(removed == 1 ? "" : "s") left from earlier copies")
        }
        thread.name = "DewPoint temp file sweep"
        thread.qualityOfService = .background
        thread.start()
    }

    private func failed(_ code: Int32, _ root: URL, _ d: Destination, _ step: String) -> Result<URL, DestinationProblem> {
        let reason = "\(d.name): couldn't \(step): \(String(cString: strerror(code))) (\(code))"
        switch code {
        case ENOSPC, EDQUOT:
            // It is there, only full. Copies will fail and say so; waiting would hide it.
            log("\(reason), but it is there")
            return .success(root)
        case EACCES, EPERM, EROFS:
            log(reason)
            return .failure(.accessDenied)
        case ENOENT, ENOTDIR:
            // The folder is gone. If something above it is still there (the share is
            // mounted, or it was a folder on this Mac), it was moved or renamed; if only
            // /Volumes is left, the share or disk is not mounted, which is just away.
            if let found = Self.nearestExisting(above: root), found.path != "/", found.path != "/Volumes" {
                log("\(reason): \(found.path) is there but the folder isn't")
                return .failure(.stale)
            }
            log("\(reason): its volume isn't mounted")
            return .failure(.away)
        default:
            log(reason)
            return .failure(.away)
        }
    }

    private static func nearestExisting(above url: URL) -> URL? {
        var current = url.deletingLastPathComponent()
        while true {
            var info = stat()
            if lstat(current.path, &info) == 0 { return current }
            if current.path == "/" { return nil }
            current = current.deletingLastPathComponent()
        }
    }

    private static func describe(_ result: Result<URL, DestinationProblem>) -> String {
        switch result {
        case .success: return "present"
        case .failure(let problem): return "\(problem)"
        }
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = "\(ns.domain) \(ns.code)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " (\(underlying.domain) \(underlying.code))"
        }
        return text
    }
}

/// Hands a result to a continuation exactly once: the check or the timeout, whichever is first.
private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<URL, DestinationProblem>, Never>?
    private var given = false

    func set(_ continuation: CheckedContinuation<Result<URL, DestinationProblem>, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    /// False if a result was already given.
    func give(_ result: Result<URL, DestinationProblem>) -> Bool {
        let taken: CheckedContinuation<Result<URL, DestinationProblem>, Never>? = lock.withLock {
            guard !given else { return nil }
            given = true
            defer { continuation = nil }
            return continuation
        }
        guard let taken else { return false }
        taken.resume(returning: result)
        return true
    }
}
