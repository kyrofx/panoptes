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
        .padding(.vertical, 2)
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
                Text("You'll be reminded about one stop before.")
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
