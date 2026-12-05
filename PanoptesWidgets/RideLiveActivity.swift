import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen and Dynamic Island for a bus ride toward the get-off stop.
struct RideLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RideActivityAttributes.self) { context in
            RideLockScreenView(stopName: context.attributes.stopName, state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.75))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RouteTag(state: state)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let time = state.timeLeftText {
                        Text(time)
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                            .padding(.trailing, 4)
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(state.headline)
                        .font(.headline)
                        .foregroundStyle(state.isClose ? Color.orange : .primary)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(detail(stopName: context.attributes.stopName, state: state))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Image(systemName: "bus.fill")
                        .foregroundStyle(routeColor(state) ?? .orange)
                    Text(compactStops(state))
                        .foregroundStyle(state.isClose ? Color.orange : .primary)
                }
                .font(.caption.weight(.semibold))
            } compactTrailing: {
                Text(state.timeLeftText ?? (state.isAtStop ? "Now" : ""))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(state.isClose ? Color.orange : .primary)
            } minimal: {
                if state.isClose {
                    Image(systemName: "bell.fill").foregroundStyle(.orange)
                } else if let left = state.stopsLeft {
                    Text("\(left)").font(.caption.weight(.bold)).foregroundStyle(routeColor(state) ?? .orange)
                } else {
                    Image(systemName: "bus.fill").foregroundStyle(routeColor(state) ?? .orange)
                }
            }
            .keylineTint(.orange)
        }
    }

    /// "3 stops", "Next", "Here", or "Bus" (waiting).
    private func compactStops(_ state: RideActivityAttributes.ContentState) -> String {
        switch state.stopsLeft {
        case nil: "Bus"
        case 0: "Here"
        case 1: "Next"
        case let left?: "\(left) stops"
        }
    }
}

private struct RideLockScreenView: View {
    let stopName: String
    let state: RideActivityAttributes.ContentState

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            RouteTag(state: state)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.headline)
                    .font(.headline)
                    .foregroundStyle(state.isClose ? Color.orange : .white)
                Text("Get off at \(stopName)")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let time = state.timeLeftText {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(time)
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    if let arrival = state.arrival {
                        Text(arrival, format: .dateTime.hour().minute())
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            } else if state.isAtStop {
                Image(systemName: "bell.and.waves.left.and.right.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
    }
}

/// The route's badge ("HDG" on its color), or a bus symbol when the route isn't known.
private struct RouteTag: View {
    let state: RideActivityAttributes.ContentState

    var body: some View {
        if let routeID = state.routeID {
            Text(routeID)
                .font(.system(.callout, design: .rounded).weight(.bold))
                .foregroundStyle(hexColor(state.routeTextColorHex) ?? .white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(routeColor(state) ?? .orange, in: .rect(cornerRadius: 7))
        } else {
            Image(systemName: "bus.fill")
                .font(.title3)
                .foregroundStyle(.orange)
        }
    }
}

/// "Squires · arrives 5:06 PM", "Squires (estimated)", or the stop alone.
private func detail(stopName: String, state: RideActivityAttributes.ContentState) -> String {
    guard state.isRiding, !state.isAtStop, let arrival = state.arrival else { return "Get off at \(stopName)" }
    let time = arrival.formatted(date: .omitted, time: .shortened)
    return "Get off at \(stopName) · \(time)\(state.isLiveArrival ? "" : " (est.)")"
}

private func routeColor(_ state: RideActivityAttributes.ContentState) -> Color? {
    hexColor(state.routeColorHex)
}

private func hexColor(_ hex: String?) -> Color? {
    guard var string = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    if string.hasPrefix("#") { string.removeFirst() }
    guard string.count == 6, let value = UInt32(string, radix: 16) else { return nil }
    return Color(
        red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
        blue: Double(value & 0xFF) / 255)
}
