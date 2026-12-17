import Foundation
import Testing
@testable import ArchiveCore

func utc(_ s: String) -> Date {
    ISO8601DateFormatter().date(from: s)!
}

@Test func photoGoesUnderYearAndMonth() {
    let item = SourceItem(id: "A", kind: .photo, scope: "photos", name: "IMG_0001.HEIC", group: nil,
                          date: utc("2026-03-14T10:00:00Z"), size: 1, fingerprint: "f")
    #expect(Paths.relativePath(for: item, folderName: nil) == "Photos/2026/03/IMG_0001.HEIC")
}

@Test func sharedPhotoGoesUnderItsAlbum() {
    let item = SourceItem(id: "B", kind: .sharedPhoto, scope: "photos", name: "IMG_1.JPG", group: "Family (reduced size)",
                          date: utc("2026-03-14T10:00:00Z"), size: 1, fingerprint: "f")
    #expect(Paths.relativePath(for: item, folderName: nil) == "Shared Albums/Family (reduced size)/IMG_1.JPG")
}

@Test func driveFileKeepsItsTree() {
    let item = SourceItem(id: "C", kind: .driveFile, scope: "drive", name: "a.pdf", group: "Work/2025",
                          date: utc("2026-03-14T10:00:00Z"), size: 1, fingerprint: "f")
    #expect(Paths.relativePath(for: item, folderName: nil) == "Drive/Work/2025/a.pdf")
}

@Test func folderFileUsesFolderName() {
    let item = SourceItem(id: "D", kind: .folderFile, scope: "folder:Scans", name: "x.png", group: nil,
                          date: utc("2026-03-14T10:00:00Z"), size: 1, fingerprint: "f")
    #expect(Paths.relativePath(for: item, folderName: "Scans") == "Folders/Scans/x.png")
}

@Test func unsafeCharactersReplaced() {
    #expect(Paths.safeName("a:b?c*d\"e<f>g|h\\i") == "a_b_c_d_e_f_g_h_i")
    #expect(Paths.safeName("report. ") == "report")
    #expect(Paths.safeName(String(repeating: "é", count: 200) + ".jpg").utf8.count <= 255)
    #expect(Paths.safeName(String(repeating: "é", count: 200) + ".jpg").hasSuffix(".jpg"))
}

@Test func duplicatesGetANumber() {
    #expect(Paths.deduplicated("Photos/2026/03/IMG_0001.HEIC", taken: ["Photos/2026/03/IMG_0001.HEIC"])
            == "Photos/2026/03/IMG_0001 (2).HEIC")
    #expect(Paths.deduplicated("a/b.txt", taken: []) == "a/b.txt")
    #expect(Paths.deduplicated("a/b.txt", taken: ["a/b.txt", "a/b (2).txt"]) == "a/b (3).txt")
}

@Test func versionPathIsDated() {
    #expect(Paths.versionPath(for: "Drive/a.pdf", at: utc("2026-12-17T09:05:03Z"))
            == ".versions/Drive/a.pdf/2026-12-17 090503 a.pdf")
}

private func longName() -> String { String(repeating: "a", count: 251) + ".jpg" }

@Test func versionPathStaysWithinNameLimit() {
    let name = longName()
    #expect(name.utf8.count == 255)
    let path = Paths.versionPath(for: "Drive/" + name, at: utc("2026-12-17T09:05:03Z"))
    let leaf = String(path.split(separator: "/").last!)
    #expect(leaf.utf8.count <= 255)
    #expect(leaf.hasPrefix("2026-12-17 090503 aaa"))
    #expect(leaf.hasSuffix(".jpg"))
}

@Test func duplicatesIgnoreCase() {
    #expect(Paths.deduplicated("Photos/2026/03/IMG_0001.HEIC", taken: ["Photos/2026/03/img_0001.heic"])
            == "Photos/2026/03/IMG_0001 (2).HEIC")
    #expect(Paths.deduplicated("a/B.txt", taken: ["a/b.txt", "A/B (2).TXT"]) == "a/B (3).txt")
}

@Test func duplicateOfLongNameStaysWithinNameLimit() {
    let path = "Drive/" + longName()
    let result = Paths.deduplicated(path, taken: [path])
    let leaf = String(result.split(separator: "/").last!)
    #expect(leaf.utf8.count <= 255)
    #expect(leaf.hasSuffix(" (2).jpg"))
}
