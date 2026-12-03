import Foundation
import SwiftData

/// Saved in the same ModelContext transaction as its point. The key encodes
/// dataset epoch, raw sample UUID and algorithm version.
@Model
final class RecordingCommitReceipt {
    @Attribute(.unique) var key: String
    init(key: String) { self.key = key }
}
