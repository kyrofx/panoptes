import CoreLocation
import SwiftUI

struct TransitTab: View {
    @Binding var detent: PresentationDetent
    @Environment(TransitStore.self) private var transit
    @Environment(LocationService.self) private var location
    @Environment(MapCoordinator.self) private var map
    @Environment(DeviceMonitor.self) private var device
    @State private var path: [TransitRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                yourTransit

                if transit.routes.isEmpty {
                    if let error = transit.lastError {
                        ContentUnavailableView {
                            Label("Transit Unavailable", systemImage: "bus")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Try Again") { Task { await transit.loadNetwork() } }
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        HStack {
                            Spacer()
                            ProgressView("Loading Blacksburg Transit")
                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                    }
                } else {
                    let nearby = transit.nearbyStops(to: location.location, limit: 5)
                    if !nearby.isEmpty {
                        Section("Nearby Stops") {
                            ForEach(nearby, id: \.stop.id) { item in
                                NavigationLink(value: TransitRoute.stop(item.stop.id)) {
                                    NearbyStopRow(stop: item.stop, distance: item.distance)
                                }
                            }
                        }
                    } else if transit.isLoadingNetwork {
                        Section("Nearby Stops") {
                            HStack {
                                ProgressView()
                                Text("Finding stops…").foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section("Routes") {
                        ForEach(transit.sortedRoutes) { route in
                            NavigationLink(value: TransitRoute.route(route.id)) {
                                RouteRow(
                                    route: route,
                                    liveBuses: transit.buses(on: route.id).count,
                                    isFavorite: transit.favoriteRouteIDs.contains(route.id))
                            }
                            .swipeActions(edge: .leading) {
                                Button(
                                    transit.favoriteRouteIDs.contains(route.id) ? "Unfavorite" : "Favorite",
                                    systemImage: transit.favoriteRouteIDs.contains(route.id) ? "star.slash" : "star"
                                ) {
                                    transit.toggleFavorite(route.id)
                                }
                                .tint(.yellow)
                            }
                        }
                    }
                }

                Section {
                } footer: {
                    VStack(alignment: .leading, spacing: 2) {
                        if transit.isUsingSavedNetwork {
                            // Offline: routes and stops come from the last saved copy.
                            if let saved = transit.networkSavedAt {
                                Text("Offline. Showing routes and stops saved \(saved.formatted(.relative(presentation: .named))).")
                            } else {
                                Text("Offline. Showing saved routes and stops.")
                            }
                        } else {
                            Text("Live data from Blacksburg Transit.")
                        }
                        if let updated = transit.busesUpdatedAt {
                            Text("\(transit.buses.count) buses · updated \(FreshnessText.label(for: updated).lowercased())")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Transit")
            .navigationBarTitleDisplayMode(.inline)
            #if DEBUG
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { TransitDebugMenu() }
            }
            #endif
            .navigationDestination(for: TransitRoute.self) { destination in
                switch destination {
                case .stop(let id): StopDetailView(stopID: id, detent: $detent)
                case .route(let id): RouteDetailView(routeID: id, detent: $detent)
                case .ride: RideDetailView(detent: $detent)
                case .directions: TripDestinationSearchView()
                case .trip(let destination): RouteOptionsView(destination: destination, detent: $detent)
                case .catchBus(let memberID): CatchBusView(memberID: memberID, detent: $detent)
                }
            }
            .refreshable {
                await transit.refreshBuses()
            }
            .onChange(of: transit.pendingScreen, initial: true) { _, screen in
                // Opened from another tab (a friend's Route Options or Catch the Same Bus).
                guard let screen else { return }
                path = [screen]
                transit.pendingScreen = nil
            }
        }
    }

    /// The ride, reminders and parked car, above the stops.
    @ViewBuilder private var yourTransit: some View {
        Section {
            if let ride = transit.currentRide {
                NavigationLink(value: TransitRoute.ride) {
                    RideRow(ride: ride)
                }
            }
            if let reminder = transit.reminders.getOff {
                GetOffReminderRow(reminder: reminder)
            }
            if let car = transit.parking.car, device.activity != .automotive {
                ParkedCarRow(car: car, detent: $detent)
            }
            // Departed buses drop out here; the store forgets them at launch and on becoming active.
            ForEach(transit.reminders.departures.filter { $0.departure.timeIntervalSinceNow > -60 }) { reminder in
                DepartureReminderRow(reminder: reminder)
            }
            NavigationLink(value: TransitRoute.directions) {
                Label {
                    Text("Directions")
                } icon: {
                    IconTile(symbol: "arrow.triangle.turn.up.right.diamond.fill", color: .blue)
                }
            }
        }
    }
}

enum TransitRoute: Hashable {
    case stop(String)
    case route(String)
    /// The bus you're riding.
    case ride
    /// Pick a destination for Route Options.
    case directions
    case trip(TripDestination)
    /// Catch the bus a circle member is riding.
    case catchBus(String)
}

#if DEBUG
/// Debug builds only: drive features the simulator can't (motion activity, riding a real bus).
private struct TransitDebugMenu: View {
    @Environment(TransitStore.self) private var transit
    @Environment(LocationService.self) private var location

    var body: some View {
        Menu("Debug", systemImage: "ladybug") {
            Button("Park Car Here", systemImage: "car") {
                if let fix = location.location { transit.parking.park(at: fix) }
            }
            if transit.currentRide == nil {
                Button("Ride Nearest Bus", systemImage: "bus") {
                    Task { await transit.debugStartRide(near: location.location) }
                }
            } else {
                Button("End Ride", systemImage: "xmark") { transit.debugEndRide() }
            }
        }
    }
}
#endif

private struct NearbyStopRow: View {
    let stop: BTStop
    let distance: CLLocationDistance
    @Environment(TransitStore.self) private var transit

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(stop.name).font(.headline).lineLimit(1)
                Spacer()
                Text(Format.distance(distance)).font(.subheadline).foregroundStyle(.secondary)
            }
            let upcoming = Array((transit.departures[stop.id] ?? []).prefix(3))
            if upcoming.isEmpty {
                HStack(spacing: 4) {
                    ForEach(stop.routeIDs.prefix(6), id: \.self) { id in
                        RouteBadge(route: transit.routes[id], id: id, compact: true)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    ForEach(upcoming) { departure in
                        HStack(spacing: 4) {
                            RouteBadge(route: transit.routes[departure.routeID], id: departure.routeID, compact: true)
                            DepartureTime(time: departure.time, style: .short)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .task(id: stop.id) { await transit.loadDepartures(for: stop.id) }
    }
}

private struct RouteRow: View {
    let route: BTRoute
    let liveBuses: Int
    let isFavorite: Bool

    var body: some View {
        HStack(spacing: 12) {
            RouteBadge(route: route, id: route.id)
                .frame(minWidth: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(route.name).font(.body).lineLimit(1)
                if liveBuses > 0 {
                    // Plain HStack: a Label inside a List row takes the list's icon column width.
                    HStack(spacing: 4) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        Text("\(liveBuses) live")
                    }
                    .font(.caption)
                    .foregroundStyle(.green)
                }
            }
            Spacer()
            if isFavorite {
                Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
            }
        }
    }
}

/// "Now", "4 min", or a clock time when far off. Updates every 15 seconds.
struct DepartureTime: View {
    enum Style { case short, full }
    let time: Date
    var style: Style = .full

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let minutes = Int((time.timeIntervalSince(context.date) / 60).rounded(.down))
            Group {
                if minutes <= 0 {
                    Text("Now").foregroundStyle(.green)
                } else if minutes < 60 {
                    Text("\(minutes) min")
                } else {
                    Text(time, format: .dateTime.hour().minute())
                }
            }
            .font(style == .short ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
            .monospacedDigit()
        }
    }
}
