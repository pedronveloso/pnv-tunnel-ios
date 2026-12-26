import ActivityKit
import UIKit

/// Keeps the Live Activity in step with the connection, while the app gets to run.
@MainActor
final class LiveActivityController {
    static let enabledKey = "liveActivity"

    private var last: ConnectionAttributes.ContentState?
    /// The last request to ActivityKit, so updates and ends happen in order.
    private var work: Task<Void, Never>?
    /// The connection whose activity you swiped away; it isn't brought back.
    private var dismissed: Date?

    private var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    /// `phase` nil ends the activity.
    func sync(phase: ConnectionAttributes.ContentState.Phase?, profileName: String?,
              snapshot: TunnelSnapshot?, rates: (received: Double, sent: Double),
              inFront: Bool? = nil) {
        let activities = Activity<ConnectionAttributes>.activities
        let running = activities.first { [.active, .stale].contains($0.activityState) }
        if activities.contains(where: { $0.activityState == .dismissed }) { dismissed = snapshot?.connectedAt }

        guard enabled, let phase, let profileName else {
            last = nil
            if phase == nil { dismissed = nil }
            if !activities.isEmpty { enqueue { await ConnectionAttributes.endAll() } }
            return
        }
        let inFront = inFront ?? (UIApplication.shared.applicationState == .active)
        var state = ConnectionAttributes.ContentState(
            phase: phase, live: inFront, updatedAt: Date(), connectedAt: snapshot?.connectedAt,
            received: snapshot?.received ?? 0, sent: snapshot?.sent ?? 0)
        if inFront, phase == .connected { (state.receivedRate, state.sentRate) = rates }

        if let running, running.attributes.profileName == profileName {
            // Values change twice a second; every few seconds is enough, and often
            // enough to stay ahead of the stale date.
            if let last, last.phase == state.phase, last.live == state.live,
               state.updatedAt.timeIntervalSince(last.updatedAt) < (inFront ? 3 : 30) { return }
            last = state
            let content = Self.content(state)
            enqueue { await running.update(content) }
            return
        }
        // Starting one needs the app in front.
        guard inFront, ActivityAuthorizationInfo().areActivitiesEnabled,
              dismissed == nil || dismissed != snapshot?.connectedAt else { return }
        last = state
        let content = Self.content(state)
        enqueue {
            await ConnectionAttributes.endAll()
            _ = try? Activity.request(attributes: ConnectionAttributes(profileName: profileName),
                                      content: content)
        }
    }

    nonisolated private static func content(_ state: ConnectionAttributes.ContentState) -> ActivityContent<ConnectionAttributes.ContentState> {
        ActivityContent(state: state, staleDate: state.live
            ? state.updatedAt.addingTimeInterval(ConnectionAttributes.staleAfter) : nil)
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
