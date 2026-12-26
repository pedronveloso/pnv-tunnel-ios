import ActivityKit
import UIKit

/// Keeps the Live Activity in step with the connection, while the app gets to run.
@MainActor
final class LiveActivityController {
    static let enabledKey = "liveActivity"
    /// The activity the app is keeping, to tell a swipe from an end it asked for.
    private static let shownKey = "liveActivityShown"
    /// The connection (its start time, 0 while unknown) whose activity you swiped away.
    private static let dismissedKey = "liveActivityDismissed"

    private let defaults = UserDefaults.standard
    private var last: (state: ConnectionAttributes.ContentState, sent: Date)?
    /// Activities asked to end that may not have yet.
    private var ending: Set<String> = []
    /// The last request to ActivityKit, so updates and ends happen in order.
    private var work: Task<Void, Never>?

    private var enabled: Bool { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }

    /// `phase` nil ends the activity. `sampledAt` is when the tunnel gave `snapshot`.
    func sync(phase: ConnectionAttributes.ContentState.Phase?, profileName: String?,
              snapshot: TunnelSnapshot?, sampledAt: Date?, rates: (received: Double, sent: Double),
              inFront: Bool? = nil) {
        let activities = Activity<ConnectionAttributes>.activities.filter { !ending.contains($0.id) }
        noteDismissal(in: activities, phase: phase, snapshot: snapshot)

        guard enabled, let phase, let profileName else {
            last = nil
            end(activities)
            return
        }
        let now = Date()
        let inFront = inFront ?? (UIApplication.shared.applicationState == .active)
        let running = activities.first {
            [.active, .stale].contains($0.activityState) && $0.attributes.profileName == profileName
        }
        var state = ConnectionAttributes.ContentState(
            phase: phase, live: inFront, updatedAt: now, connectedAt: snapshot?.connectedAt,
            received: snapshot?.received ?? 0, sent: snapshot?.sent ?? 0)
        if let sampledAt, snapshot != nil {
            state.updatedAt = sampledAt
            if inFront, phase == .connected, now.timeIntervalSince(sampledAt) < 3 {
                (state.receivedRate, state.sentRate) = rates
            }
        } else if phase == .connected || phase == .reconnecting, let shown = running?.content.state,
                  shown.connectedAt != nil {
            // Nothing read from the tunnel yet: keep what's there, with its own time.
            (state.connectedAt, state.received, state.sent, state.updatedAt)
                = (shown.connectedAt, shown.received, shown.sent, shown.updatedAt)
        }

        if let running {
            defaults.set(running.id, forKey: Self.shownKey)
            // Values change twice a second; every few seconds is enough, and often
            // enough to stay ahead of the stale date.
            if let last, last.state.phase == state.phase, last.state.live == state.live,
               last.state.connectedAt == state.connectedAt,
               now.timeIntervalSince(last.sent) < (inFront ? 3 : 30) { return }
            last = (state, now)
            let content = Self.content(state)
            enqueue { await running.update(content) }
            return
        }
        // Starting one needs the app in front.
        guard inFront, ActivityAuthorizationInfo().areActivitiesEnabled,
              defaults.object(forKey: Self.dismissedKey) == nil,
              let activity = try? Activity.request(attributes: ConnectionAttributes(profileName: profileName),
                                                   content: Self.content(state)) else { return }
        last = (state, now)
        defaults.set(activity.id, forKey: Self.shownKey)
        end(activities) // another profile's, or one iOS ended at its time limit
    }

    /// A swipe lasts until that connection ends.
    private func noteDismissal(in activities: [Activity<ConnectionAttributes>],
                               phase: ConnectionAttributes.ContentState.Phase?, snapshot: TunnelSnapshot?) {
        guard phase != nil else { return defaults.removeObject(forKey: Self.dismissedKey) }
        let session = snapshot?.connectedAt.timeIntervalSince1970
        let shown = activities.first { $0.id == defaults.string(forKey: Self.shownKey) }
        switch shown?.activityState {
        case .dismissed:
            defaults.set(session ?? 0, forKey: Self.dismissedKey)
            defaults.removeObject(forKey: Self.shownKey)
        case .ended:
            // iOS's doing; clearing it away afterwards doesn't mean you want none.
            defaults.removeObject(forKey: Self.shownKey)
        default: break
        }
        guard let session, let dismissed = defaults.object(forKey: Self.dismissedKey) as? Double else { return }
        if dismissed == 0 {
            defaults.set(session, forKey: Self.dismissedKey)
        } else if dismissed != session {
            defaults.removeObject(forKey: Self.dismissedKey) // a newer connection
        }
    }

    private func end(_ activities: [Activity<ConnectionAttributes>]) {
        guard !activities.isEmpty else { return }
        for activity in activities {
            ending.insert(activity.id)
            if activity.id == defaults.string(forKey: Self.shownKey) {
                defaults.removeObject(forKey: Self.shownKey)
            }
        }
        enqueue {
            for activity in activities { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private static func content(_ state: ConnectionAttributes.ContentState) -> ActivityContent<ConnectionAttributes.ContentState> {
        ActivityContent(state: state, staleDate: state.live
            ? Date().addingTimeInterval(ConnectionAttributes.staleAfter) : nil)
    }

    private func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = work
        work = Task {
            await previous?.value
            await operation()
        }
    }

    /// Waits for what's been asked so far, e.g. before iOS suspends the app.
    func flush() async { await work?.value }
}
