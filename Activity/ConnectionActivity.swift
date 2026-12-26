import ActivityKit
import AppIntents
import Foundation

/// The connection shown as a Live Activity. Only the app can update it (the packet
/// tunnel can't, and there is no push server), so anything that changes by itself,
/// speed above all, is shown only while the app is in front and says when it was read.
struct ConnectionAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable { case connecting, connected, reconnecting, disconnecting }

        var phase: Phase
        /// The app is in front and updating this.
        var live: Bool
        /// When these values were read.
        var updatedAt: Date
        var connectedAt: Date?
        var received: UInt64 = 0
        var sent: UInt64 = 0
        /// Bits per second.
        var receivedRate: Double = 0
        var sentRate: Double = 0
    }

    var profileName: String

    /// A live update not followed by another within this long is out of date.
    static let staleAfter: TimeInterval = 10
}

/// The Disconnect button on the Live Activity. A LiveActivityIntent runs in the app's
/// process, so it works while the app is in the background.
struct DisconnectFromActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Disconnect PNV Tunnel"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    func perform() async throws -> some IntentResult {
        try await VPNQuickControl.set(false)
        await ConnectionAttributes.endAll()
        return .result()
    }
}

extension ConnectionAttributes {
    static func endAll() async {
        for activity in Activity<ConnectionAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
