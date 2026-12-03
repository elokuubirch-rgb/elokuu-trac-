import UIKit

@MainActor
protocol BackgroundTaskProviding: AnyObject {
    func beginBackgroundTask(withName taskName: String?,
                             expirationHandler handler: (@MainActor @Sendable () -> Void)?) -> UIBackgroundTaskIdentifier
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

extension UIApplication: BackgroundTaskProviding {}

@MainActor
final class BackgroundExecutionLease {
    private let provider: BackgroundTaskProviding
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var ended = false
    private let onExpiration: (@MainActor @Sendable () -> Void)?

    init(name: String, provider: BackgroundTaskProviding,
         onExpiration: (@MainActor @Sendable () -> Void)? = nil) {
        self.provider = provider
        self.onExpiration = onExpiration
        let token = provider.beginBackgroundTask(withName: name) { [weak self] in
            guard let self, !self.ended else { return }
            self.onExpiration?()
            self.end()
        }
        if ended {
            if token != .invalid { provider.endBackgroundTask(token) }
        } else {
            identifier = token
        }
    }

    static func begin(name: String,
                      onExpiration: (@MainActor @Sendable () -> Void)? = nil) -> BackgroundExecutionLease {
        BackgroundExecutionLease(name: name, provider: UIApplication.shared, onExpiration: onExpiration)
    }

    func end() {
        guard !ended else { return }
        ended = true
        guard identifier != .invalid else { return }
        let token = identifier
        identifier = .invalid
        provider.endBackgroundTask(token)
    }
}
