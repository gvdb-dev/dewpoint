// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DewPoint",
    platforms: [.macOS(.v15)],
    products: [
        // For the Xcode project (project.yml), which builds the sandboxed app.
        .library(name: "ArchiveCore", targets: ["ArchiveCore"]),
        .library(name: "ArchiveSources", targets: ["ArchiveSources"]),
        .executable(name: "ArchiveApp", targets: ["ArchiveApp"]),
    ],
    targets: [
        // Path rules, manifest and copy logic: no UI, all tested.
        .target(name: "ArchiveCore"),
        // Readers for Photos, iCloud Drive and chosen folders.
        .target(name: "ArchiveSources", dependencies: ["ArchiveCore"]),
        // The menu bar app. Scripts/build-app.sh builds it, sandboxed, through project.yml.
        .executableTarget(name: "ArchiveApp", dependencies: ["ArchiveCore", "ArchiveSources"]),
        .testTarget(name: "ArchiveCoreTests", dependencies: ["ArchiveCore"]),
        .testTarget(name: "ArchiveSourcesTests", dependencies: ["ArchiveCore", "ArchiveSources"]),
    ]
)
