import SwiftUI

/// The bus you're riding: next stops with predicted arrivals, and get-off reminders.
struct RideDetailView: View {
    @Binding var detent: PresentationDetent
    @Environment(TransitStore.self) private var transit
    @Environment(MapCoordinator.self) private var map
    @State private var arrivals: [String: PredictedArrival] = [:]

    var body: some View {
        List {
            if let ride = transit.currentRide {
                let route = transit.routes[ride.routeID]
                Section {
                    HStack(spacing: 12) {
                        RouteBadge(route: route, id: ride.routeID)
                            .scaleEffect(1.3)
                            .frame(minWidth: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("On the \(route?.name ?? ride.routeID) bus").font(.title3.bold())
                            Text("Bus \(ride.busID) · since \(ride.startedAt.formatted(date: .omitted, time: .shortened))")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    if let bus = transit.rideBus {
                        Button {
                            detent = HomeView.collapsed
                            map.focus(bus.coordinate, distance: 800)
                        } label: {
                            Label("Show Bus", systemImage: "scope")
                        }
                    }
                }

                if let progress = transit.activeRideProgress {
                    Section {
                        RideProgressCard(progress: progress)
                    }
                } else if let reminder = transit.reminders.getOff {
                    Section {
                        GetOffReminderRow(reminder: reminder)
                    } footer: {
                        if transit.rideBus != nil {
                            Text("This bus doesn't seem to be heading to that stop.")
                        }
                    }
                }

                Section {
                    let stops = upcomingStops
                    if stops.isEmpty {
                        Text("Waiting for the bus's position…").foregroundStyle(.secondary)
                    }
                    ForEach(stops) { stop in
                        let isReminder = transit.reminders.getOff?.stopID == stop.id
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stop.name)
                                    .fontWeight(isReminder ? .semibold : nil)
                                if let arrival = arrivals[stop.id] {
                                    HStack(spacing: 4) {
                                        Text(arrival.time, format: .dateTime.hour().minute())
                                        if !arrival.isLive { Text("(estimated)") }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button {
                                if isReminder {
                                    transit.reminders.cancelGetOff()
                                } else {
                                    Task { await transit.remindToGetOff(at: stop, routeID: ride.routeID) }
                                }
                            } label: {
                                Image(systemName: isReminder ? "bell.fill" : "bell")
                                    .foregroundStyle(isReminder ? Color.orange : Color.accentColor)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(isReminder ? "Cancel get-off reminder" : "Remind me to get off at \(stop.name)")
                        }
                    }
                } header: {
                    Text("Next Stops")
                } footer: {
                    Text("Tap the bell on your stop to see stops left and be reminded when it's next.")
                }
            } else {
                ContentUnavailableView(
                    "Not on a Bus", systemImage: "bus",
                    description: Text("Panoptes notices when you're riding a Blacksburg Transit bus.")
                )
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Your Ride")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: transit.currentRide?.busID) {
            while !Task.isCancelled {
                if let bus = transit.rideBus, let pattern = transit.pattern(for: bus) {
                    let positions = Array(transit.upcomingStopPositions(of: bus, on: pattern).prefix(5))
                    let predicted = await transit.predictArrivals(of: bus, on: pattern, at: positions)
                    var byStop: [String: PredictedArrival] = [:]
                    for arrival in predicted where byStop[pattern.stopCodes[arrival.position]] == nil {
                        byStop[pattern.stopCodes[arrival.position]] = arrival
                    }
                    arrivals = byStop
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// Next stops, each once (loops list their first stop again at the end).
    private var upcomingStops: [BTStop] {
        guard let bus = transit.rideBus else { return [] }
        var seen = Set<String>()
        return transit.upcomingStops(of: bus, limit: 12).filter { seen.insert($0.id).inserted }
    }
}
