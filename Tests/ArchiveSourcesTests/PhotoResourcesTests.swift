import Testing
@testable import ArchiveSources

// PHAssetResourceType raw values.
private let photo = 1, video = 2, alternatePhoto = 4, fullSizePhoto = 5, fullSizeVideo = 6
private let adjustmentData = 7, pairedVideo = 9, fullSizePairedVideo = 10, adjustmentBase = 16

private func names(_ planned: [(type: Int, name: String)]) -> [String] { planned.map(\.name) }
private func types(_ planned: [(type: Int, name: String)]) -> [Int] { planned.map(\.type) }

@Test func livePhotoKeepsBothParts() {
    let planned = PhotoResources.plan([(photo, "IMG_1.HEIC"), (pairedVideo, "IMG_1.MOV")], edited: false)
    #expect(types(planned) == [photo, pairedVideo])
    #expect(names(planned) == ["IMG_1.HEIC", "IMG_1.MOV"])
}

@Test func rawPairKeepsBoth() {
    let planned = PhotoResources.plan([(photo, "IMG_2.JPG"), (alternatePhoto, "IMG_2.DNG")], edited: false)
    #expect(types(planned) == [photo, alternatePhoto])
    #expect(names(planned) == ["IMG_2.JPG", "IMG_2.DNG"])
}

@Test func rawOnlyKeepsItsName() {
    let planned = PhotoResources.plan([(photo, "DSC_0042.NEF")], edited: false)
    #expect(names(planned) == ["DSC_0042.NEF"])
}

@Test func editedRawPairNamesTheEditAfterTheJPEG() {
    let planned = PhotoResources.plan(
        [(photo, "IMG_3.JPG"), (alternatePhoto, "IMG_3.DNG"), (fullSizePhoto, "FullSizeRender.jpeg"),
         (adjustmentData, "Adjustments.plist")], edited: true)
    #expect(names(planned) == ["IMG_3.JPG", "IMG_3.DNG", "IMG_3_edited.jpeg"])
}

@Test func burstFramesAreEachTheirOwnPhoto() {
    // With includeAllBurstAssets each frame is its own asset, planned on its own.
    let first = PhotoResources.plan([(photo, "IMG_0101.JPG")], edited: false)
    let second = PhotoResources.plan([(photo, "IMG_0102.JPG")], edited: false)
    #expect(names(first) == ["IMG_0101.JPG"])
    #expect(names(second) == ["IMG_0102.JPG"])
}

@Test func editedKeepsOriginalAndEdit() {
    let planned = PhotoResources.plan(
        [(photo, "IMG_1.HEIC"), (fullSizePhoto, "FullSizeRender.HEIC"), (adjustmentData, "Adjustments.plist")],
        edited: true)
    #expect(types(planned) == [photo, fullSizePhoto])
    #expect(names(planned) == ["IMG_1.HEIC", "IMG_1_edited.HEIC"])
}

@Test func editTakesItsOwnExtension() {
    let planned = PhotoResources.plan([(photo, "IMG_6570.PNG"), (fullSizePhoto, "FullSizeRender.jpeg")],
                                      edited: true)
    #expect(names(planned) == ["IMG_6570.PNG", "IMG_6570_edited.jpeg"])
}

@Test func editedLivePhotoKeepsAllFour() {
    let planned = PhotoResources.plan(
        [(photo, "IMG_5.HEIC"), (pairedVideo, "IMG_5.MOV"), (fullSizePhoto, "FullSizeRender.HEIC"),
         (fullSizePairedVideo, "FullSizeRender.MOV"), (adjustmentData, "Adjustments.plist")], edited: true)
    #expect(types(planned) == [photo, pairedVideo, fullSizePhoto, fullSizePairedVideo])
    #expect(names(planned) == ["IMG_5.HEIC", "IMG_5.MOV", "IMG_5_edited.HEIC", "IMG_5_edited.MOV"])
}

@Test func editedVideoIsNamedAfterTheVideo() {
    let planned = PhotoResources.plan([(video, "IMG_7.MOV"), (fullSizeVideo, "FullSizeRender.mov")],
                                      edited: true)
    #expect(names(planned) == ["IMG_7.MOV", "IMG_7_edited.mov"])
}

@Test func adjustmentDataDropped() {
    let planned = PhotoResources.plan(
        [(photo, "IMG_6192.HEIC"), (adjustmentData, "Adjustments.plist"), (adjustmentBase, "IMG_6192O.aae"),
         (99, "Unknown.bin")], edited: false)
    #expect(types(planned) == [photo])
}

@Test func leftoverEditOfAnUneditedAssetIsDropped() {
    let planned = PhotoResources.plan([(photo, "IMG_8.HEIC"), (fullSizePhoto, "FullSizeRender.HEIC")],
                                      edited: false)
    #expect(types(planned) == [photo])
}

@Test func albumTitleOrderIsStable() {
    let albums: [(localIdentifier: String, title: String?, ids: [String])] = [
        ("B-2", "Trip", ["x"]), ("A-1", "Trip", ["y"]), ("C-3", "trip", ["z"]), ("D-4", nil, ["w"]), ("E-5", "Notes.2026", []),
    ]
    // The album with the lowest identifier keeps the plain title, whatever order PhotoKit gives.
    let expected = ["Trip": ["y"], "Trip (2)": ["x"], "trip (3)": ["z"], "Album": ["w"], "Notes.2026": []]
    #expect(PhotosSource.albumLists(from: albums) == expected)
    #expect(PhotosSource.albumLists(from: Array(albums.reversed())) == expected)
    #expect(PhotosSource.albumLists(from: [albums[2], albums[0], albums[4], albums[1], albums[3]]) == expected)
}
