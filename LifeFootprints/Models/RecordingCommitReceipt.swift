import Foundation
import SwiftData

@Model
final class RecordingCommitReceipt {
    @Attribute(.unique) var key: String
    init(key: String) { self.key = key }
}
