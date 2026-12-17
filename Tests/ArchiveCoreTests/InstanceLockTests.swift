import Foundation
import Testing
@testable import ArchiveCore

@Suite struct InstanceLockTests {
    private func lockFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)")
    }

    @Test func secondCopyCantTakeTheLock() throws {
        let url = lockFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try InstanceLock(url: url)
        #expect(first != nil)
        #expect(try InstanceLock(url: url) == nil)
        withExtendedLifetime(first) {}
    }

    @Test func lockIsFreeOnceReleased() throws {
        let url = lockFile()
        defer { try? FileManager.default.removeItem(at: url) }
        var first = try InstanceLock(url: url)
        #expect(first != nil)
        first = nil
        #expect(try InstanceLock(url: url) != nil)
    }
}
