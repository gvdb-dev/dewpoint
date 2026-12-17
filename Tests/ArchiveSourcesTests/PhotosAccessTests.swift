import Photos
import Testing
import ArchiveCore
@testable import ArchiveSources

@Suite struct PhotosAccessTests {
    @Test func fullAccessIsAllowed() throws {
        try PhotosSource.checkAccess(.authorized)
    }

    @Test func limitedAccessIsNotScanned() {
        // A scan of some photos would look like the rest were deleted.
        #expect(throws: SourceError.accessLimited("Photos")) { try PhotosSource.checkAccess(.limited) }
    }

    @Test func noAccessIsDenied() {
        for status in [PHAuthorizationStatus.denied, .restricted, .notDetermined] {
            #expect(throws: SourceError.accessDenied("Photos")) { try PhotosSource.checkAccess(status) }
        }
    }
}
