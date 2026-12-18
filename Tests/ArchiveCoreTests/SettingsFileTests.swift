import Foundation
import Testing
@testable import ArchiveCore

@Suite struct SettingsFileTests {
    struct Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString)")
        var file: URL { url.appendingPathComponent("settings.json") }
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }
        func cleanUp() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try? FileManager.default.removeItem(at: url)
        }
    }

    func saved() throws -> Data {
        var settings = AppSettings()
        settings.setupDone = true
        settings.reminderDays = 9
        return try JSONEncoder().encode(settings)
    }

    @Test func noFileIsNotSetUp() throws {
        let folder = try Folder()
        defer { folder.cleanUp() }
        let loaded = SettingsFile.load(from: folder.file, wait: { _ in })
        #expect(!loaded.settings.setupDone)
        #expect(loaded.canSave && loaded.problem == nil && loaded.logLine == nil)
    }

    @Test func savedSettingsAreRead() throws {
        let folder = try Folder()
        defer { folder.cleanUp() }
        try saved().write(to: folder.file)
        let loaded = SettingsFile.load(from: folder.file, wait: { _ in })
        #expect(loaded.settings.setupDone && loaded.settings.reminderDays == 9)
        #expect(loaded.canSave && loaded.problem == nil)
    }

    /// Read but not settings: kept aside, and the app starts afresh.
    @Test func damagedSettingsAreSetAside() throws {
        let folder = try Folder()
        defer { folder.cleanUp() }
        try Data("{ not json".utf8).write(to: folder.file)
        let loaded = SettingsFile.load(from: folder.file, wait: { _ in })
        #expect(!loaded.settings.setupDone && loaded.canSave && loaded.problem == nil)
        let names = try folder.names()
        #expect(names.count == 1 && names[0].hasPrefix("settings-unreadable-"))
        #expect(try Data(contentsOf: folder.url.appendingPathComponent(names[0])) == Data("{ not json".utf8))
    }

    /// A read that fails and then works is just the settings.
    @Test func aReadThatFailsBrieflyIsTriedAgain() throws {
        let folder = try Folder()
        defer { folder.cleanUp() }
        try saved().write(to: folder.file)
        var reads = 0
        var waits: [TimeInterval] = []
        let loaded = SettingsFile.load(from: folder.file, read: { url in
            reads += 1
            if reads < 3 { throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: url)
        }, wait: { waits.append($0) })
        #expect(reads == 3 && waits.count == 2)
        #expect(loaded.settings.setupDone && loaded.canSave && loaded.problem == nil)
        #expect(try folder.names() == ["settings.json"])
    }

    /// A file that can't be read is not damaged: left where it is, never saved over, and
    /// the menu says why nothing is copied.
    @Test func settingsThatCantBeReadAreLeftAndNotSavedOver() throws {
        let folder = try Folder()
        defer { folder.cleanUp() }
        let data = try saved()
        try data.write(to: folder.file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.file.path)
        var waits = 0
        let loaded = SettingsFile.load(from: folder.file, wait: { _ in waits += 1 })
        #expect(waits == SettingsFile.attempts - 1)
        #expect(!loaded.canSave)
        #expect(loaded.problem == SettingsFile.unreadableMessage)
        #expect(loaded.logLine?.hasPrefix("Couldn't read the settings") == true)
        #expect(try folder.names() == ["settings.json"])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.file.path)
        #expect(try Data(contentsOf: folder.file) == data)
    }

    /// Damaged settings that can't be moved aside are still at their own name: not saved over.
    @Test func damagedSettingsThatCantBeSetAsideAreNotSavedOver() throws {
        let folder = try Folder()
        defer { folder.cleanUp() }
        try Data("{ not json".utf8).write(to: folder.file)
        let loaded = SettingsFile.load(from: folder.file, moveAside: { _, _ in throw CocoaError(.fileWriteNoPermission) },
                                       wait: { _ in })
        #expect(!loaded.canSave)
        #expect(loaded.problem == SettingsFile.notSetAsideMessage)
        #expect(try folder.names() == ["settings.json"])
    }
}
