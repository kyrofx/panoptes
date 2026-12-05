import SwiftUI

struct StopDetailView: View {
    let stopID: String
    @Binding var detent: PresentationDetent
    @Environment(TransitStore.self) private var transit
    @Environment(MapCoordinator.self) private var map
    @Environment(LocationService.self) private var location
    @State private var reminderResult: ReminderResult?

    var body: some View {
        List {
            if let stop = transit.stops[stopID] {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(stop.name).font(.title3.bold())
                        HStack(spacing: 6) {
                            Text("Stop \(stop.id)")
                            if let me = location.location {
                                Text("·")
                                Text(Format.distance(me.distance(from: stop.location)))
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            ForEach(stop.routeIDs, id: \.self) { id in
                                RouteBadge(route: transit.routes[id], id: id)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    NavigationLink(value: TransitRoute.trip(.stop(stop.id))) {
                        Label {
                            Text("Route Options")
                        } icon: {
                            IconTile(symbol: "arrow.triangle.turn.up.right.diamond.fill", color: .blue)
                        }
                    }
                }

                Section {
                    let departures = transit.departures[stopID] ?? []
                    if departures.isEmpty {
                        Text("No upcoming departures.").foregroundStyle(.secondary)
                    }
                    ForEach(departures) { departure in
                        DepartureRow(departure: departure, stop: stop) { result in reminderResult = result }
                    }
                } header: {
                    Text("Departures")
                } footer: {
                    if !(transit.departures[stopID] ?? []).isEmpty {
                        Text("Tap a departure to be reminded when to leave.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Stop")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await transit.loadDepartures(for: stopID, force: true) }
        .task {
            map.focusedStopID = stopID
            if let stop = transit.stops[stopID] { map.focus(stop.coordinate, distance: 900) }
            while !Task.isCancelled {
                await transit.loadDepartures(for: stopID, force: true)
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onDisappear { if map.focusedStopID == stopID { map.focusedStopID = nil } }
        .alert(
            reminderResult?.title ?? "",
            isPresented: Binding(
                get: { reminderResult != nil }, set: { if !$0 { reminderResult = nil } }
            )
        ) {
            Button("OK") { reminderResult = nil }
        } message: {
            Text(reminderResult?.message ?? "")
        }
    }
}

/// Outcome of "Remind Me When to Leave", shown in an alert.
struct ReminderResult {
    let title: String
    let message: String

    init(_ result: TransitReminders.DepartureResult) {
        switch result {
        case .scheduled(let reminder):
            title = "Reminder Set"
            let time = reminder.notifyAt.formatted(date: .omitted, time: .shortened)
            message = "You'll be reminded at \(time): a \(reminder.walkTime.travelTimeText) walk plus 2 minutes to spare."
        case .leaveNow(let walk):
            title = "Leave Now"
            message =
                walk > 0
                ? "It's a \(walk.travelTimeText) walk to the stop, so it's already time to go."
                : "It's already time to go."
        case .departed:
            title = "Already Left"
            message = "This bus has already left."
        }
    }
}

private struct DepartureRow: View {
    let departure: BTDeparture
    let stop: BTStop
    let onReminder: (ReminderResult) -> Void
    @Environment(TransitStore.self) private var transit
    @Environment(LocationService.self) private var location
    @State private var showsActions = false
    @State private var isWorking = false

    var body: some View {
        let reminder = transit.reminders.reminder(for: departure, stopID: stop.id)
        Button {
            showsActions = true
        } label: {
            HStack(spacing: 12) {
                RouteBadge(route: transit.routes[departure.routeID], id: departure.routeID)
                    .frame(minWidth: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(transit.routes[departure.routeID]?.name ?? departure.routeID)
                        .font(.body)
                    if let reminder {
                        HStack(spacing: 4) {
                            Image(systemName: "bell.fill")
                            Text(
                                "Leave by \(reminder.notifyAt.addingTimeInterval(TransitReminders.leaveBuffer), format: .dateTime.hour().minute())"
                            )
                        }
                        .font(.caption)
                        .foregroundStyle(.orange)
                    } else {
                        Text(departure.time, format: .dateTime.hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isWorking {
                    ProgressView()
                } else {
                    DepartureTime(time: departure.time)
                }
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .confirmationDialog(
            "\(departure.routeID) at \(departure.time.formatted(date: .omitted, time: .shortened))",
            isPresented: $showsActions, titleVisibility: .visible
        ) {
            if let reminder {
                Button("Cancel Reminder", role: .destructive) { transit.reminders.removeDeparture(id: reminder.id) }
            } else {
                Button("Remind Me When to Leave") { addReminder() }
            }
        }
        .swipeActions {
            if let reminder {
                Button("Cancel", systemImage: "bell.slash", role: .destructive) {
                    transit.reminders.removeDeparture(id: reminder.id)
                }
            } else {
                Button("Remind Me", systemImage: "bell") { addReminder() }
                    .tint(.orange)
            }
        }
    }

    private func addReminder() {
        isWorking = true
        Task {
            let result = await transit.reminders.addDeparture(departure, at: stop, from: location.location)
            isWorking = false
            onReminder(ReminderResult(result))
        }
    }
}

struct RouteDetailView: View {
    let routeID: String
    @Binding var detent: PresentationDetent
    @Environment(TransitStore.self) private var transit
    @Environment(MapCoordinator.self) private var map

    var body: some View {
        let route = transit.routes[routeID]
        let buses = transit.buses(on: routeID)
        List {
            Section {
                HStack(spacing: 12) {
                    RouteBadge(route: route, id: routeID)
                        .scaleEffect(1.3)
                        .frame(minWidth: 56)
                    VStack(alignment: .leading) {
                        Text(route?.name ?? routeID).font(.title3.bold())
                        Text(buses.isEmpty ? "No buses running now" : "\(buses.count) bus\(buses.count == 1 ? "" : "es") running")
                            .font(.subheadline)
                            .foregroundStyle(buses.isEmpty ? Color.secondary : Color.green)
                    }
                }
                .padding(.vertical, 4)
                if let url = route?.scheduleURL {
                    Link(destination: url) {
                        Label("Schedule (PDF)", systemImage: "calendar")
                    }
                }
            }

            if !buses.isEmpty {
                Section("Live Buses") {
                    ForEach(buses) { bus in
                        Button {
                            map.focus(bus.coordinate, distance: 1000)
                            detent = HomeView.collapsed
                        } label: {
                            HStack {
                                Label("Bus \(bus.id)", systemImage: "bus.fill")
                                Spacer()
                                if let stop = bus.stopCode.flatMap({ transit.stops[$0] }) {
                                    Text(bus.isAtStop ? "At \(stop.name)" : "Next: \(stop.name)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .tint(.primary)
                    }
                }
            }

            Section {
                ForEach(transit.stops(on: routeID)) { stop in
                    NavigationLink(value: TransitRoute.stop(stop.id)) {
                        HStack {
                            Text(stop.name)
                            Spacer()
                            if transit.reminders.getOff?.stopID == stop.id {
                                Image(systemName: "bell.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel("Get-off reminder")
                            }
                        }
                    }
                    .swipeActions(edge: .leading) {
                        getOffButton(for: stop)
                            .tint(.orange)
                    }
                    .contextMenu {
                        getOffButton(for: stop)
                    }
                }
            } header: {
                Text("Stops")
            } footer: {
                Text("Swipe right on a stop to be reminded to get off there.")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle(routeID)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                let isFavorite = transit.favoriteRouteIDs.contains(routeID)
                Button(isFavorite ? "Unfavorite" : "Favorite", systemImage: isFavorite ? "star.fill" : "star") {
                    transit.toggleFavorite(routeID)
                }
            }
        }
        .onAppear {
            transit.highlightedRouteID = routeID
            map.fit(transit.shapes(for: routeID).flatMap { $0 })
        }
        .onDisappear {
            if transit.highlightedRouteID == routeID { transit.highlightedRouteID = nil }
        }
    }

    @ViewBuilder private func getOffButton(for stop: BTStop) -> some View {
        if transit.reminders.getOff?.stopID == stop.id {
            Button("Cancel Reminder", systemImage: "bell.slash") { transit.reminders.cancelGetOff() }
        } else {
            Button("Remind Me to Get Off Here", systemImage: "bell") {
                Task { await transit.remindToGetOff(at: stop, routeID: routeID) }
            }
        }
    }
}
