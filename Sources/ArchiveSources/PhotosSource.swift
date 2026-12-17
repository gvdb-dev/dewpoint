import ArchiveCore
import Foundation
import Photos

/// The Photos library: every asset's originals and current edits, Live Photo videos, RAW
/// files and burst frames, plus Shared Albums (reduced size, as Apple keeps them).
/// Item ids are "<localIdentifier>#<resource type raw value>", so a Live Photo is two
/// items that sit side by side.
public final class PhotosSource: ChangeTracking, AlbumListing {
    public let kinds: Set<ItemKind> = [.photo, .sharedPhoto]
    public let folderName: String? = nil
    public let scope = "photos"
    private let includeShared: Bool

    /// Assets checked between cancellation checks during a scan.
    static let cancelCheckInterval = 1_000

    public init(includeShared: Bool = true) {
        self.includeShared = includeShared
    }

    // MARK: Scan

    /// Every asset, newest first, then Shared Albums, handed over in chunks as they are read.
    public func scan(into sink: ScanSink) async throws {
        try Self.checkAccess()
        let includeShared = includeShared
        try await runWalk(into: sink) { cancelled, emit in
            try Self.walk(includeShared: includeShared, cancelled: cancelled, emit: emit)
        }
    }

    /// An asset whose resources come back empty is not taken as gone: it is reported as
    /// seen without items, so what the ledger has of it is left as it was.
    private static func walk(includeShared: Bool, cancelled: CancelFlag,
                             emit: @escaping @Sendable (ScanEvent) -> Void) throws {
        var chunk = ChunkBuffer(emit)
        var seen: Set<String> = []
        var noFiles: Set<String> = []
        let library = PHAsset.fetchAssets(with: fetchOptions(sources: [.typeUserLibrary]))
        try visit(library, cancelled: cancelled) { asset in
            let items = Self.items(for: asset, kind: .photo, group: nil)
            if items.isEmpty { noFiles.insert(asset.localIdentifier) }
            if includeShared { for item in items { seen.insert(item.id) } }
            chunk.append(contentsOf: items)
        }
        chunk.flush()
        if includeShared {
            try walkSharedAlbums(seen: &seen, noFiles: &noFiles, cancelled: cancelled, chunk: &chunk)
            chunk.flush()
        }
        if !noFiles.isEmpty { emit(.seen(noFiles.sorted().map(ChangeSet.prefix))) }
    }

    /// Every Shared Album's assets, each item once (the first album it is in names its
    /// folder), leaving out the ids in `seen`. Assets whose resources come back empty are
    /// added to `noFiles`.
    private static func walkSharedAlbums(seen: inout Set<String>, noFiles: inout Set<String>, cancelled: CancelFlag,
                                         chunk: inout ChunkBuffer) throws {
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
        for index in 0..<albums.count {
            if cancelled.isSet { throw CancellationError() }
            let album = albums.object(at: index)
            let title = album.localizedTitle ?? "Shared Album"
            let assets = PHAsset.fetchAssets(in: album, options: fetchOptions(sources: [.typeCloudShared]))
            try visit(assets, cancelled: cancelled) { asset in
                let items = Self.items(for: asset, kind: .sharedPhoto, group: title)
                if items.isEmpty { noFiles.insert(asset.localIdentifier) }
                for item in items where seen.insert(item.id).inserted {
                    chunk.append(item)
                }
            }
        }
    }

    // MARK: Changes

    public func changeToken() async -> Data? {
        guard (try? Self.checkAccess()) != nil else { return nil }
        let token = PHPhotoLibrary.shared().currentChangeToken
        return try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    /// The library's assets added or changed since `token`, read again with their
    /// resources, and those deleted; Shared Albums, whose changes aren't reported, in full.
    public func scanChanges(since token: Data, into sink: ScanSink) async throws -> ScanSummary {
        try Self.checkAccess()
        let includeShared = includeShared
        try await runWalk(into: sink) { cancelled, emit in
            try Self.walkChanges(since: token, includeShared: includeShared, cancelled: cancelled, emit: emit)
        }
        return ScanSummary(completeKinds: [.sharedPhoto])
    }

    /// What each named asset comes to is decided by `ChangeSet.plan`: an asset is found
    /// only if it lists at least one file, so one whose resources come back empty, or a
    /// changed one that can't be fetched, is left as it was, never marked gone.
    private static func walkChanges(since data: Data, includeShared: Bool, cancelled: CancelFlag,
                                    emit: @escaping @Sendable (ScanEvent) -> Void) throws {
        let changes = try changedIdentifiers(since: data, cancelled: cancelled)
        let named = changes.changed.union(changes.deleted)
        var chunk = ChunkBuffer(emit)
        var fetchable: Set<String> = []
        var found: Set<String> = []
        if !named.isEmpty {
            // An asset said to be deleted that is still there is read again too: only what
            // is really gone is marked so.
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(named),
                                             options: fetchOptions(sources: [.typeUserLibrary]))
            try visit(assets, cancelled: cancelled) { asset in
                fetchable.insert(asset.localIdentifier)
                let items = Self.items(for: asset, kind: .photo, group: nil)
                guard !items.isEmpty else { return }
                found.insert(asset.localIdentifier)
                chunk.append(contentsOf: items)
            }
        }
        chunk.flush()
        let plan = ChangeSet.plan(changed: changes.changed, deleted: changes.deleted,
                                  fetchable: fetchable, foundWithItems: found)
        emit(.gone(plan.gonePrefixes.sorted()))
        var noFiles = plan.reread.subtracting(found)
        if includeShared {
            var seen: Set<String> = []
            try walkSharedAlbums(seen: &seen, noFiles: &noFiles, cancelled: cancelled, chunk: &chunk)
            chunk.flush()
        }
        if !noFiles.isEmpty { emit(.seen(noFiles.sorted().map(ChangeSet.prefix))) }
    }

    /// Asset ids added or changed, and deleted, since the archived token. Throws
    /// `ChangesUnavailable` if the token can't be read or used, or the history is incomplete.
    private static func changedIdentifiers(since data: Data, cancelled: CancelFlag) throws
        -> (changed: Set<String>, deleted: Set<String>) {
        let token: PHPersistentChangeToken
        do {
            guard let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
            else { throw ChangesUnavailable("the saved change token is empty") }
            token = decoded
        } catch let error as ChangesUnavailable {
            throw error
        } catch {
            throw ChangesUnavailable("the saved change token can't be read")
        }
        let result: PHPersistentChangeFetchResult
        do {
            result = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token)
        } catch {
            throw ChangesUnavailable(error.localizedDescription)
        }
        var changed: Set<String> = []
        var deleted: Set<String> = []
        for change in result {
            if cancelled.isSet { throw CancellationError() }
            try autoreleasepool {
                let details: PHPersistentObjectChangeDetails
                do {
                    details = try change.changeDetails(for: .asset)
                } catch {
                    throw ChangesUnavailable(error.localizedDescription)
                }
                changed.formUnion(details.insertedLocalIdentifiers)
                changed.formUnion(details.updatedLocalIdentifiers)
                deleted.formUnion(details.deletedLocalIdentifiers)
            }
        }
        return (changed: changed.subtracting(deleted), deleted: deleted)
    }

    /// Calls `body` for each asset, checking for cancellation every `cancelCheckInterval`.
    private static func visit(_ assets: PHFetchResult<PHAsset>, cancelled: CancelFlag,
                              _ body: (PHAsset) -> Void) throws {
        for index in 0..<assets.count {
            if index % cancelCheckInterval == 0, cancelled.isSet { throw CancellationError() }
            autoreleasepool { body(assets.object(at: index)) }
        }
    }

    private static func items(for asset: PHAsset, kind: ItemKind, group: String?) -> [SourceItem] {
        let resources = PHAssetResource.assetResources(for: asset)
        let planned = PhotoResources.plan(resources.map { (type: $0.type.rawValue, filename: $0.originalFilename) },
                                          edited: asset.hasAdjustments)
        let sizes = Dictionary(resources.map { ($0.type.rawValue, fileSize(of: $0)) }, uniquingKeysWith: { first, _ in first })
        let date = asset.creationDate ?? asset.modificationDate ?? Date(timeIntervalSince1970: 0)
        let editStamp = (asset.modificationDate ?? date).formatted(.iso8601)
        return planned.map { resource in
            SourceItem(id: "\(asset.localIdentifier)#\(resource.type)", kind: kind, scope: "photos",
                       name: resource.name, group: group, date: date, size: sizes[resource.type] ?? 0,
                       fingerprint: PhotoResources.isEdited(resource.type) ? editStamp : "original")
        }
    }

    /// The resource's size in bytes, or 0 if unknown (Shared Album photos report 0, and the
    /// engine then skips its size check). The key is not public API, so it is read only if
    /// the resource still answers to it; otherwise KVC would raise and end the app.
    private static func fileSize(of resource: PHAssetResource) -> Int64 {
        guard resource.responds(to: NSSelectorFromString("fileSize")) else { return 0 }
        return (resource.value(forKey: "fileSize") as? Int64) ?? 0
    }

    // MARK: Export

    public func export(_ item: SourceItem, into sink: ByteSink) async throws {
        try Self.checkAccess()
        guard let hash = item.id.lastIndex(of: "#"), let type = Int(item.id[item.id.index(after: hash)...]) else {
            throw SourceError.gone(item.id)
        }
        let identifier = String(item.id[..<hash])
        let options = Self.fetchOptions(sources: [.typeUserLibrary, .typeCloudShared])
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: options).firstObject,
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type.rawValue == type }) else {
            throw SourceError.gone(item.id)
        }
        let requestOptions = PHAssetResourceRequestOptions()
        requestOptions.isNetworkAccessAllowed = true
        let request = DataRequest()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // PhotoKit hands over the bytes in order, on one queue of its own.
                let id = PHAssetResourceManager.default().requestData(
                    for: resource, options: requestOptions,
                    dataReceivedHandler: { data in
                        guard !request.isStopped else { return }
                        do { try sink.write(data) } catch { request.fail(error) }
                    },
                    completionHandler: { error in
                        if let error = request.failure ?? error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    })
                request.started(id)
            }
        } onCancel: {
            request.fail(CancellationError())
        }
    }

    public func release(_ item: SourceItem) async {}

    // MARK: Albums

    /// User albums (regular ones, also those in folders; not smart or shared albums) as
    /// album title -> item ids of each asset's original photo or video. A repeated title
    /// gets a numbered one, as the archive does with file names (see `albumLists(from:)`).
    public func albumLists() async -> [String: [String]] {
        guard (try? Self.checkAccess()) != nil else { return [:] }
        return await withCheckedContinuation { (continuation: CheckedContinuation<[String: [String]], Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.readAlbums())
            }
        }
    }

    private static func readAlbums() -> [String: [String]] {
        var albums: [(localIdentifier: String, title: String?, ids: [String])] = []
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        for index in 0..<collections.count {
            autoreleasepool {
                let album = collections.object(at: index)
                let assets = PHAsset.fetchAssets(in: album, options: fetchOptions(sources: [.typeUserLibrary]))
                var ids: [String] = []
                for i in 0..<assets.count {
                    let asset = assets.object(at: i)
                    let type = asset.mediaType == .video ? PHAssetResourceType.video : .photo
                    ids.append("\(asset.localIdentifier)#\(type.rawValue)")
                }
                albums.append((localIdentifier: album.localIdentifier, title: album.localizedTitle, ids: ids))
            }
        }
        return albumLists(from: albums)
    }

    /// Album title -> item ids, titles made unique. Albums are taken in `localIdentifier`
    /// order, not PhotoKit's, so the same album keeps the same numbered title from run to run.
    static func albumLists(from albums: [(localIdentifier: String, title: String?, ids: [String])]) -> [String: [String]] {
        var lists: [String: [String]] = [:]
        var taken: Set<String> = []
        for album in albums.sorted(by: { $0.localIdentifier < $1.localIdentifier }) {
            // Deduplicate as a file name, so a dot in the title is not read as an extension.
            let file = Paths.deduplicated("\(album.title ?? "Album").txt", taken: taken)
            taken.insert(file)
            lists[String(file.dropLast(".txt".count))] = album.ids
        }
        return lists
    }

    // MARK: Helpers

    /// Newest first, so a long scan records the newest items first and they are copied first.
    private static func fetchOptions(sources: PHAssetSourceType) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = sources
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return options
    }

    /// The app asks for access during setup, so anything short of full access here is a
    /// problem. Limited access is not enough: the photos it leaves out would be taken as
    /// deleted.
    static func checkAccess(_ status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite))
        throws {
        switch status {
        case .authorized: return
        case .limited: throw SourceError.accessLimited("Photos")
        default: throw SourceError.accessDenied("Photos")
        }
    }
}

/// A PhotoKit data request that can be stopped from another thread (task cancellation, or
/// the sink failing), also before PhotoKit has returned its id.
private final class DataRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var id: PHAssetResourceDataRequestID?
    private var error: Error?

    /// Why the request was stopped, if it was. Thrown in place of PhotoKit's own error.
    var failure: Error? { lock.withLock { error } }
    var isStopped: Bool { failure != nil }

    func started(_ id: PHAssetResourceDataRequestID) {
        let stopNow = lock.withLock { () -> Bool in
            self.id = id
            return error != nil
        }
        if stopNow { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    /// Records the first reason to stop and cancels the request once its id is known.
    func fail(_ reason: Error) {
        let id = lock.withLock { () -> PHAssetResourceDataRequestID? in
            guard error == nil else { return nil }
            error = reason
            return self.id
        }
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }
}
