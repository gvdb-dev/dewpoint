import ArchiveCore
import Foundation
import Photos

/// The Photos library: every asset's originals and current edits, Live Photo videos, RAW
/// files and burst frames, plus Shared Albums (reduced size, as Apple keeps them).
/// Item ids are "<localIdentifier>#<resource type raw value>", so a Live Photo is two
/// items that sit side by side.
public final class PhotosSource: Source, AlbumListing {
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

    public func scan() async throws -> [SourceItem] {
        try Self.checkAccess()
        let includeShared = includeShared
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[SourceItem], Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do { continuation.resume(returning: try Self.walk(includeShared: includeShared, cancelled: cancelled)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    private static func walk(includeShared: Bool, cancelled: CancelFlag) throws -> [SourceItem] {
        var items: [SourceItem] = []
        let library = PHAsset.fetchAssets(with: fetchOptions(sources: [.typeUserLibrary]))
        try visit(library, cancelled: cancelled) { asset in
            items += Self.items(for: asset, kind: .photo, group: nil)
        }

        guard includeShared else { return items }
        var seen = Set(items.map(\.id))
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
        for index in 0..<albums.count {
            let album = albums.object(at: index)
            let title = album.localizedTitle ?? "Shared Album"
            let assets = PHAsset.fetchAssets(in: album, options: fetchOptions(sources: [.typeCloudShared]))
            try visit(assets, cancelled: cancelled) { asset in
                for item in Self.items(for: asset, kind: .sharedPhoto, group: title) where seen.insert(item.id).inserted {
                    items.append(item)
                }
            }
        }
        return items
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

    private static func fetchOptions(sources: PHAssetSourceType) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = sources
        return options
    }

    /// The app asks for access during setup, so anything short of access here is a problem.
    private static func checkAccess() throws {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: return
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
