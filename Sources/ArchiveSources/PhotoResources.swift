/// Which of an asset's resources to copy, and under what names. Pure, so it can be
/// tested without PhotoKit. Types are `PHAssetResourceType` raw values.
public enum PhotoResources {
    /// .photo, .video, .alternatePhoto (RAW in a RAW+JPEG pair), .pairedVideo (Live Photo).
    static let originalTypes: Set<Int> = [1, 2, 4, 9]
    /// .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo: the current edit.
    static let editedTypes: Set<Int> = [5, 6, 10]

    public static func isEdited(_ type: Int) -> Bool { editedTypes.contains(type) }

    /// Keeps originals under their own names and, if the asset is `edited`, its edited
    /// renders as `<base>_edited.<ext>`, where base is the original photo's (or video's)
    /// name without extension and ext is the render's own. Everything else (adjustment
    /// data and the like) is dropped. Order is kept.
    public static func plan(_ resources: [(type: Int, filename: String)], edited: Bool) -> [(type: Int, name: String)] {
        let base = baseName(of: resources)
        return resources.compactMap { resource in
            if originalTypes.contains(resource.type) { return (resource.type, resource.filename) }
            guard edited, editedTypes.contains(resource.type) else { return nil }
            return (resource.type, "\(base)_edited\(fileExtension(resource.filename))")
        }
    }

    private static func baseName(of resources: [(type: Int, filename: String)]) -> String {
        let original = resources.first { $0.type == 1 } ?? resources.first { $0.type == 2 }
            ?? resources.first { originalTypes.contains($0.type) }
        guard let filename = original?.filename, !filename.isEmpty else { return "Photo" }
        let ext = fileExtension(filename)
        let stem = String(filename.dropLast(ext.count))
        return stem.isEmpty ? "Photo" : stem
    }

    /// ".ext", or "" if there is none; a leading dot is not an extension.
    private static func fileExtension(_ filename: String) -> String {
        guard let dot = filename.lastIndex(of: "."), dot != filename.startIndex else { return "" }
        return String(filename[dot...])
    }
}
