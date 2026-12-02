import Foundation

/// Thread-safe one-shot completion latch shared by background operations.
/// Supports either ordering of `setHandler(_:)` and `resolve(_:)`, invoking the
/// registered handler at most once outside the internal lock and releasing both
/// the handler and value immediately upon delivery.
nonisolated final class OneShotCompletion<Value>: @unchecked Sendable {
    private nonisolated enum State {
        case pending
        case awaiting((Value) -> Void)
        case resolved(Value)
        case delivered
    }

    private let lock = NSLock()
    private var state: State = .pending

    func setHandler(_ handler: @escaping (Value) -> Void) {
        let immediateValue: Value? = lock.withLock {
            switch state {
            case .pending, .awaiting:
                state = .awaiting(handler)
                return nil
            case .resolved(let value):
                state = .delivered
                return value
            case .delivered:
                return nil
            }
        }
        if let immediateValue {
            handler(immediateValue)
        }
    }

    @discardableResult
    func resolve(_ value: Value) -> Bool {
        let result: (won: Bool, handler: ((Value) -> Void)?) = lock.withLock {
            switch state {
            case .pending:
                state = .resolved(value)
                return (true, nil)
            case .awaiting(let handler):
                state = .delivered
                return (true, handler)
            case .resolved, .delivered:
                return (false, nil)
            }
        }
        result.handler?(value)
        return result.won
    }
}
