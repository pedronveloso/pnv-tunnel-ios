import Foundation

/// The decisions behind the Live Activity, kept apart from ActivityKit so they can be tested.
enum ActivityRules {
    /// A live update not followed by another within this long is out of date.
    static let staleAfter: TimeInterval = 10

    /// Counted from when the values were read, not from when they're shown.
    static func staleDate(live: Bool, updatedAt: Date) -> Date? {
        live ? updatedAt.addingTimeInterval(staleAfter) : nil
    }

    /// What to remember about a swipe: the start time of the connection whose activity
    /// was swiped away (0 while unknown), or nil once a newer connection is up.
    /// `swipedStart` is the start time the swiped activity was showing, and `session`
    /// that of the connection now.
    static func dismissal(stored: Double?, swiped: Bool, swipedStart: Double?, session: Double?) -> Double? {
        let dismissed = swiped ? swipedStart ?? 0 : stored
        guard let dismissed, let session else { return dismissed }
        // Not exact: the time may have been through an encoder on the way.
        return dismissed == 0 || abs(dismissed - session) < 1 ? session : nil
    }

    /// Bits per second between two readings of one connection, or nil if they can't be
    /// compared. Across a suspension this would be a long average, not a speed: zero.
    static func rates(from previous: TunnelSnapshot, to sample: TunnelSnapshot,
                      after seconds: TimeInterval) -> (received: Double, sent: Double)? {
        guard previous.connectedAt == sample.connectedAt,
              sample.received >= previous.received, sample.sent >= previous.sent else { return nil }
        guard seconds <= 5 else { return (0, 0) }
        let seconds = max(0.1, seconds)
        return (Double(sample.received - previous.received) * 8 / seconds,
                Double(sample.sent - previous.sent) * 8 / seconds)
    }
}

/// Runs what it's given one at a time, in order.
@MainActor
final class SerialWork {
    private var last: Task<Void, Never>?

    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = last
        last = Task {
            await previous?.value
            await operation()
        }
    }

    /// Waits until nothing is left, including what's added while waiting.
    func flush() async {
        while let task = last {
            await task.value
            if task == last { return }
        }
    }
}
