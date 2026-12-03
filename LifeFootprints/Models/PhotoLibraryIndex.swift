import Foundation
import SwiftData

/// Device/library-derived metadata, deliberately excluded from backups. PhotoRecord
/// remains the historical fact/reference; losing access never deletes that fact.
@Model final class PhotoLibraryIndexEntry {
    var localIdentifier: String
    var visibilityRaw: String
    var isLivePhoto: Bool
    var isScreenshot: Bool
    var isSelfie: Bool?
    var modificationDate: Date?
    init(id: String) {
        localIdentifier = id; visibilityRaw = PhotoLibraryVisibility.available.rawValue
        isLivePhoto = false; isScreenshot = false
    }
}

@Model final class PhotoLibraryIndexCheckpoint {
    var version: Int
    var accessRaw: String
    init(version: Int, access: PhotoLibraryAccess) {
        self.version = version; accessRaw = access.rawValue
    }
}

enum PhotoLibraryAccess: String, Sendable { case full, limited, unavailable }
enum PhotoLibraryVisibility: String, Sendable {
    case available, outsideLimitedSelection, permissionUnavailable, absentFromFullLibrary
}
