// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DewPoint",
    platforms: [.macOS(.v15)],
    targets: [
        // Path rules, manifest and copy logic: no UI, all tested.
        .target(name: "ArchiveCore"),
        // Readers for Photos, iCloud Drive and chosen folders.
        .target(name: "ArchiveSources", dependencies: ["ArchiveCore"]),
        // The menu bar app.
        .executableTarget(name: "ArchiveApp", dependencies: ["ArchiveCore", "ArchiveSources"]),
        .testTarget(name: "ArchiveCoreTests", dependencies: ["ArchiveCore"]),
        .testTarget(name: "ArchiveSourcesTests", dependencies: ["ArchiveCore", "ArchiveSources"]),
    ]
)
