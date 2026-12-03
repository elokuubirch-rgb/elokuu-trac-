import Foundation

/// Identity is emitted into an immutable source snapshot by the release tool.
/// A matching marketing version alone never identifies a historical build.
struct AppBuildManifest: Codable, Equatable, Sendable {
    let formatVersion: Int
    let releaseID: String
    let marketingVersion: String
    let buildNumber: String
    let displayName: String
    let sourceVariant: String
    let sourceSHA256: String
    let gitCommit: String
    let builtAt: String
    let configuration: String
    let deliveryStatus: String

    func matches(version: String, build: String) -> Bool {
        formatVersion == 1 && marketingVersion == version && buildNumber == build
            && !releaseID.isEmpty && !sourceVariant.isEmpty
            && sourceSHA256.count == 64 && sourceSHA256.allSatisfy(\.isHexDigit)
            && gitCommit.count == 40 && gitCommit.allSatisfy(\.isHexDigit)
            && ISO8601DateFormatter().date(from: builtAt) != nil
    }
}

struct AppBuildInfo: Sendable {
    static let current = load()
    enum State: Equatable, Sendable { case identified, unmarked, invalid }
    let version: String
    let build: String
    let state: State
    let manifest: AppBuildManifest?

    init(version: String, build: String, data: Data?) {
        self.version = version; self.build = build
        guard let data else { state = .unmarked; manifest = nil; return }
        guard let decoded = try? JSONDecoder().decode(AppBuildManifest.self, from: data),
              decoded.matches(version: version, build: build) else {
            state = .invalid; manifest = nil; return
        }
        state = .identified; manifest = decoded
    }

    static func load(bundle: Bundle = .main) -> Self {
        let data = bundle.url(forResource: "TraceBuildManifest", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
        return Self(version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—",
                    build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—", data: data)
    }

    var versionText: String { "\(version) (\(build))" }
    var builtAt: Date? {
        guard let text = manifest?.builtAt else { return nil }
        return ISO8601DateFormatter().date(from: text)
    }
}
