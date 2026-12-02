import Foundation

/// One monotonic admission boundary for the entire sender lifetime. Broker
/// clocks can be replaced, but their old callbacks cannot acquire a new lease.
nonisolated final class NetworkContentRoute: @unchecked Sendable {
    private enum State {
        case unselected
        case selected(owner: UUID?)
        case invalidated
    }
    private let lock = NSLock()
    private var state: State = .unselected
    private var epoch: UInt64 = 0
    private var revision: UInt64 = 0

    func select(_ owner: UUID?) -> (epoch: UInt64, changed: Bool) {
        lock.lock(); defer { lock.unlock() }
        switch state {
        case .invalidated:
            return (epoch, false)
        case .selected(let current) where current == owner:
            return (epoch, false)
        case .unselected, .selected:
            state = .selected(owner: owner)
            epoch &+= 1
            return (epoch, true)
        }
    }

    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        guard case .invalidated = state else {
            state = .invalidated
            epoch &+= 1
            return
        }
    }

    func isCurrent(_ epoch: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard case .selected = state else { return false }
        return self.epoch == epoch
    }

    func admit(_ submission: NetworkMediaSubmission, epoch: UInt64, deliver: (NetworkMediaSubmission) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard case .selected = state, self.epoch == epoch else { return }
        revision &+= 1
        var value = submission; value.request.revision = revision; value.request.contentEpoch = epoch
        deliver(value)
    }

    func admitAudio(_ block: NetworkAudioBlock, epoch: UInt64, deliver: (NetworkAudioBlock) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard case .selected = state, self.epoch == epoch else { return }
        deliver(block)
    }
}
