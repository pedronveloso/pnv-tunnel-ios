import ActivityKit
import SwiftUI
import WidgetKit

struct ConnectionLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ConnectionAttributes.self) { context in
            let view = Status(context: context)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    view.title.font(.headline)
                    Spacer()
                    Text(context.attributes.profileName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                view.details
                view.disconnect
            }
            .padding(16)
        } dynamicIsland: { context in
            let view = Status(context: context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { view.title.font(.headline) }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.attributes.profileName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.trailing, 8)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        view.details
                        view.disconnect
                    }
                }
            } compactLeading: {
                Image(systemName: view.icon)
            } compactTrailing: {
                Text(view.short).font(.caption2)
            } minimal: {
                Image(systemName: view.icon).accessibilityLabel(view.name)
            }
        }
    }
}

private struct Status {
    let context: ActivityViewContext<ConnectionAttributes>

    private var state: ConnectionAttributes.ContentState { context.state }
    /// Whether what's shown can be taken as current.
    private var current: Bool { state.live && !context.isStale }

    var name: String {
        switch state.phase {
        case .connecting: current ? "Connecting…" : "Was connecting"
        case .connected: current ? "Connected" : "Last seen connected"
        case .reconnecting: current ? "Reconnecting…" : "Was reconnecting"
        case .disconnecting: current ? "Disconnecting…" : "Was disconnecting"
        }
    }

    var short: String {
        guard current else { return "as of \(state.updatedAt.formatted(date: .omitted, time: .shortened))" }
        return state.phase == .connected ? "↓\(Self.rate(state.receivedRate))" : "…"
    }

    var icon: String {
        guard current else { return "shield" }
        return state.phase == .connected ? "checkmark.shield.fill" : "shield.lefthalf.filled"
    }

    var title: some View { Label(name, systemImage: icon) }

    @ViewBuilder var details: some View {
        if current {
            if let since = state.connectedAt, state.phase == .connected || state.phase == .reconnecting {
                HStack(alignment: .firstTextBaseline) {
                    traffic("arrow.down", "Downloaded", state.received, state.receivedRate)
                    traffic("arrow.up", "Uploaded", state.sent, state.sentRate)
                    Spacer(minLength: 0)
                    Text(since, style: .timer)
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 80)
                        .accessibilityLabel("Connected for")
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if let since = state.connectedAt {
                    Text("Since \(since.formatted(date: .omitted, time: .shortened)) · ↓ \(Self.bytes(state.received)) · ↑ \(Self.bytes(state.sent))")
                }
                Text("As of \(state.updatedAt.formatted(date: .omitted, time: .shortened)). Open the app for current status.")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
        }
    }

    var disconnect: some View {
        Button(intent: DisconnectFromActivityIntent()) {
            Text("Disconnect").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private func traffic(_ icon: String, _ label: String, _ bytes: UInt64, _ rate: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(Self.bytes(bytes), systemImage: icon).font(.subheadline.weight(.semibold).monospacedDigit())
            Text("\(Self.rate(rate))bit/s").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(Self.bytes(bytes)), \(Self.rate(rate))bits per second")
    }

    private static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .decimal)
    }

    private static func rate(_ bits: Double) -> String {
        switch bits {
        case 1_000_000...: "\((bits / 1_000_000).formatted(.number.precision(.fractionLength(1)))) M"
        case 1_000...: "\(Int(bits / 1_000)) k"
        default: "\(Int(bits)) "
        }
    }
}
