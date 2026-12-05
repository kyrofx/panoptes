import CoreLocation
import MapKit
import SwiftUI

/// "On the Harding Avenue bus", shown at the top of the Transit tab while riding.
struct RideRow: View {
    let ride: BusRide
    @Environment(TransitStore.self) private var transit

    var body: some View {
        let route = transit.routes[ride.routeID]
        HStack(spacing: 12) {
            RouteBadge(route: route, id: ride.routeID)
                .frame(minWidth: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("On the \(route?.name ?? ride.routeID) bus")
                    .font(.headline)
                    .lineLimit(2)
                if let progress = transit.activeRideProgress {
                    RideProgressLine(progress: progress)
                } else {
                    Group {
                        if let bus = transit.rideBus, let next = transit.upcomingStops(of: bus, limit: 1).first {
                            Text("Next stop: \(next.name)")
                        } else {
                            Text("Bus \(ride.busID)")
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// "3 stops left · 6 min to Squires", or "Your stop is next · 1 min" in orange.
struct RideProgressLine: View {
    let progress: RideProgress

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let parts = [progress.headline, progress.timeLeftText(now: context.date)].compactMap(\.self)
            Text(parts.joined(separator: " · "))
                .font(.subheadline.weight(progress.stopsLeft <= 1 ? .semibold : .regular))
                .foregroundStyle(progress.stopsLeft <= 1 ? Color.orange : .secondary)
                .lineLimit(1)
                .contentTransition(.numericText())
                .animation(.default, value: progress.stopsLeft)
        }
    }
}

/// The ride's destination: stop name, stops left and arrival. Top of Your Ride.
struct RideProgressCard: View {
    let progress: RideProgress
    @Environment(TransitStore.self) private var transit

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            HStack(alignment: .top, spacing: 12) {
                let symbol = progress.stopsLeft <= 1 ? "bell.and.waves.left.and.right.fill" : "mappin.and.ellipse"
                IconTile(symbol: symbol, color: .orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(progress.headline)
                        .font(.title3.bold())
                        .foregroundStyle(progress.stopsLeft <= 1 ? Color.orange : .primary)
                        .contentTransition(.numericText())
                    Text("Get off at \(progress.stopName)")
                        .lineLimit(2)
                    if let arrival = progress.arrival, let left = progress.timeLeftText(now: context.date) {
                        let time = arrival.formatted(date: .omitted, time: .shortened)
                        Text("Arrives \(time) · \(left)\(progress.isLiveArrival ? "" : " (estimated)")")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Button("Cancel") { transit.reminders.cancelGetOff() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel get-off reminder")
            }
            .padding(.vertical, 4)
            .animation(.default, value: progress.stopsLeft)
        }
    }
}

struct GetOffReminderRow: View {
    let reminder: GetOffReminder
    @Environment(TransitStore.self) private var transit

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "bell.badge.fill", color: .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Get off at \(reminder.stopName)").lineLimit(2)
                Text(reminder.notifiedAt == nil ? "You'll be reminded about one stop before." : "Reminder sent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { transit.reminders.cancelGetOff() }
                .buttonStyle(.borderless)
        }
    }
}

struct DepartureReminderRow: View {
    let reminder: DepartureReminder
    @Environment(TransitStore.self) private var transit

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "bell.fill", color: .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Leave by \(reminder.notifyAt.addingTimeInterval(TransitReminders.leaveBuffer), format: .dateTime.hour().minute())")
                HStack(spacing: 4) {
                    RouteBadge(route: transit.routes[reminder.routeID], id: reminder.routeID, compact: true)
                    Text("\(reminder.stopName) at \(reminder.departure, format: .dateTime.hour().minute())")
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) {
                transit.reminders.removeDeparture(id: reminder.id)
            }
        }
    }
}

/// Where the car is parked: time, distance, Directions and Clear.
struct ParkedCarRow: View {
    let car: ParkedCar
    @Binding var detent: PresentationDetent
    @Environment(TransitStore.self) private var transit
    @Environment(LocationService.self) private var location
    @Environment(MapCoordinator.self) private var map
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                detent = HomeView.collapsed
                map.focus(car.coordinate, distance: 600)
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "car.fill", color: .blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Parked Car").font(.headline)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the car on the map")

            HStack(spacing: 8) {
                Button {
                    Directions.openInMaps(to: car.coordinate, name: "Parked Car", mode: MKLaunchOptionsDirectionsModeWalking)
                } label: {
                    Label("Directions", systemImage: "figure.walk")
                }
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("Clear", systemImage: "xmark")
                }
                .confirmationDialog("Forget where you parked?", isPresented: $confirmClear) {
                    Button("Clear Parked Car", role: .destructive) { transit.parking.clear() }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.leading, 42)
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts = ["Parked \(car.parkedAt.formatted(.relative(presentation: .named)))"]
        if let me = location.location {
            parts.append("\(Format.distance(me.distance(from: car.location))) away")
        }
        return parts.joined(separator: " · ")
    }
}
