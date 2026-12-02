import Foundation

/// Balanced RAII lease for a security-scoped URL. Acquires access on init and
/// calls `stopAccessingSecurityScopedResource()` at most once across `release()`
/// and `deinit`.
nonisolated final class SecurityScopedAccess: @unchecked Sendable {
    let url: URL
    let didStartAccess: Bool
    private let lock = NSLock()
    private var stopAccess: (@Sendable (URL) -> Void)?

    init(
        url: URL,
        startAccess: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopAccess: @escaping @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    ) {
        self.url = url
        let started = startAccess(url)
        self.didStartAccess = started
        self.stopAccess = started ? stopAccess : nil
    }

    /// Explicitly ends security-scoped access. Safe to call multiple times.
    func release() {
        let stop: (@Sendable (URL) -> Void)? = lock.withLock {
            let pending = stopAccess
            stopAccess = nil
            return pending
        }
        stop?(url)
    }

    deinit {
        release()
    }
}
