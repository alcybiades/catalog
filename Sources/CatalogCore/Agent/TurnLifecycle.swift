import Foundation

/// One thread's turn as the phone sees it, including what iOS does to apps:
/// a turn may run on briefly in the background (a background task
/// assertion), and if iOS suspends the app before it ends, the turn is cut
/// off, its partial reply kept, and the chat offers "Interrupted — tap to
/// continue". Pure, so the rules are tested without UIKit.
public struct TurnLifecycle: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case running
        /// Ended normally.
        case finished
        /// The user stopped it (Stop, or a new message to this agent).
        case stopped
        /// Ended with an error; `retryable` offers Retry (network, rate limit, overload).
        case failed(message: String, retryable: Bool)
        /// iOS cut it off (background time ran out, or the app was suspended).
        case suspended
    }

    public private(set) var state: State = .idle
    /// The app is in the background (the turn may be running on borrowed time).
    public private(set) var inBackground = false

    public init(state: State = .idle) {
        self.state = state
    }

    public var isRunning: Bool { state == .running }
    /// The chat shows "Interrupted — tap to continue".
    public var canContinue: Bool { state == .suspended }
    public var canRetry: Bool { if case .failed(_, true) = state { true } else { false } }

    public mutating func start() { state = .running }

    public mutating func finish() {
        guard state == .running else { return }
        state = .finished
    }

    public mutating func stopByUser() {
        guard state == .running || state == .suspended || canRetry else { return }
        state = .stopped
    }

    /// The app moved to the background: running turns carry on for now.
    public mutating func enteredBackground() { inBackground = true }

    /// Back in the foreground. A turn that was running stays running (it
    /// made it); one iOS cut off stays suspended until the user continues.
    public mutating func enteredForeground() { inBackground = false }

    /// The background task's time ran out (or the app is about to be
    /// suspended) while the turn ran: it is cut off and kept.
    public mutating func backgroundTimeExpired() {
        guard state == .running else { return }
        state = .suspended
    }

    /// The turn ended with `error`. Network failures while the app was in
    /// the background are iOS suspending it, not a real failure.
    public mutating func fail(_ error: Error) {
        guard state == .running else { return }
        if inBackground && Self.isConnectionLoss(error) {
            state = .suspended
            return
        }
        state = .failed(message: Self.message(for: error), retryable: Self.isRetryable(error))
    }

    /// Continue after a suspension, or retry after a retryable failure.
    public mutating func resume() -> Bool {
        guard canContinue || canRetry else { return false }
        state = .running
        return true
    }

    /// A saved chat whose turn was running when the app quit or was killed.
    public static func restored(wasRunning: Bool, suspended: Bool) -> TurnLifecycle {
        TurnLifecycle(state: wasRunning || suspended ? .suspended : .idle)
    }

    // MARK: Errors

    public static func isConnectionLoss(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.networkConnectionLost, .notConnectedToInternet, .timedOut, .cancelled, .cannotConnectToHost,
                    .dataNotAllowed, .backgroundSessionWasDisconnected].contains(url.code)
        }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && [53, 54, 57, 60].contains(ns.code)   // ECONNABORTED, ECONNRESET, ENOTCONN, ETIMEDOUT
    }

    public static func isRetryable(_ error: Error) -> Bool {
        if let agent = error as? AgentError {
            switch agent {
            case .rateLimited, .overloaded: return true
            case .api(let message): return message.contains("many steps")
            default: return false
            }
        }
        return isConnectionLoss(error)
    }

    public static func message(for error: Error) -> String {
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .dataNotAllowed: return "You're offline. Connect to the internet and try again."
            case .timedOut: return "Claude took too long to answer. Try again."
            default: return "The connection to Claude was lost. Try again."
            }
        }
        if isConnectionLoss(error) { return "The connection to Claude was lost. Try again." }
        return error.localizedDescription
    }
}
