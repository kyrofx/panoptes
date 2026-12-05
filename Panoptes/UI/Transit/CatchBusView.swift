import CoreLocation
import MapKit
import SwiftUI

/// Bus interception: a stop ahead of the bus a friend is riding that you can walk to before the
/// bus gets there. "Walk 4 min to Torgersen Hall; the bus arrives in 7 min."
struct CatchBusView: View {
    let memberID: String
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(TransitStore.self) private var transit
    @Environment(LocationService.self) private var location
    @Environment(MapCoordinator.self) private var map
    @State private var plan: InterceptPlan?
    @State private var isLoading = true
    @State private var previewKey: String?

    private var ownerID: String { "catch-bus-\(memberID)" }

    var body: some View {
        let name = model.circles?.member(id: memberID)?.name ?? "Your friend"
        let bus = currentBus
        List {
            if let bus {
                let route = transit.routes[bus.routeID]
                Section {
                    HStack(spacing: 12) {
                        RouteBadge(route: route, id: bus.routeID)
                            .scaleEffect(1.3)
                            .frame(minWidth: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(name) is on the \(route?.name ?? bus.routeID) bus").font(.title3.bold())
                            Text("Bus \(bus.id)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    if let best = plan?.best {
                        TimelineView(.periodic(from: .now, by: 15)) { context in
                            let busMinutes = max(1, Int((best.busArrival.timeIntervalSince(context.date) / 60).rounded(.up)))
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Walk \(best.walkTime.travelTimeText) to \(best.stop.name); the bus arrives in \(busMinutes) min")
                                    .font(.headline)
                                Text(
                                    best.isLive ? "Arrival predicted by Blacksburg Transit." : "Arrival estimated from the bus's position."
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                        Button {
                            Directions.openInMaps(
                                to: best.stop.coordinate, name: best.stop.name, mode: MKLaunchOptionsDirectionsModeWalking)
                        } label: {
                            Label("Walking Directions", systemImage: "figure.walk")
                        }
                    } else if isLoading {
                        HStack {
                            ProgressView()
                            Text("Finding a stop ahead of the bus…").foregroundStyle(.secondary)
                        }
                    } else if plan?.options.isEmpty ?? true {
                        Text("None of the bus's next stops are within walking distance.").foregroundStyle(.secondary)
                    } else {
                        Text("You can't reach any of the bus's next stops before it does.").foregroundStyle(.secondary)
                    }
                }

                if let options = plan?.options, options.count > 1 {
                    Section("Stops Ahead") {
                        ForEach(options) { option in
                            InterceptRow(option: option, isBest: option.id == plan?.best?.id)
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "Not on a Bus", systemImage: "bus",
                    description: Text("\(name) doesn't seem to be riding a Blacksburg Transit bus right now.")
                )
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Catch the Same Bus")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: memberID) {
            await transit.loadNetwork()
            while !Task.isCancelled {
                await transit.refreshBusesIfStale(maxAge: 10)
                if let bus = currentBus {
                    plan = await transit.planIntercept(of: bus, from: location.location)
                    await updatePreview()
                }
                isLoading = false
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .onDisappear {
            if map.routePreview?.owner == ownerID { map.routePreview = nil }
        }
    }

    private var currentBus: BTBus? {
        guard let report = model.circles?.locations[memberID] else { return nil }
        return transit.bus(forMember: memberID, report: report)
    }

    /// Walking route to the chosen stop on the map; recalculated only when the stop changes.
    private func updatePreview() async {
        guard let best = plan?.best, let me = location.location else {
            if map.routePreview?.owner == ownerID { map.routePreview = nil }
            return
        }
        let key = best.stop.id
        guard key != previewKey || map.routePreview?.owner != ownerID else { return }
        previewKey = key
        let walk = try? await Directions.route(from: me.coordinate, to: best.stop.coordinate, transport: .walking)
        let coordinates = walk?.polyline.coordinateList ?? [me.coordinate, best.stop.coordinate]
        map.routePreview = RoutePreview(
            owner: ownerID,
            legs: [.init(style: .walk, coordinates: coordinates)],
            pins: [.init(title: best.stop.name, symbol: "bus", coordinate: best.stop.coordinate)]
        )
        var points = coordinates
        if let bus = plan?.bus { points.append(bus.coordinate) }
        map.fit(points)
    }
}

private struct InterceptRow: View {
    let option: InterceptOption
    let isBest: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(option.stop.name).lineLimit(1)
                Text("Walk \(option.walkTime.travelTimeText) · bus at \(option.busArrival.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: option.isReachable ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(option.isReachable ? (isBest ? Color.green : Color.secondary) : Color.red)
                .accessibilityLabel(option.isReachable ? "Reachable" : "Too far")
        }
    }
}

/// The Transit section at the end of a circle member's detail screen: Route Options to them,
/// and Catch the Same Bus while they're riding one. Both open in the Transit tab, where the
/// bus layer is on.
struct MemberTransitSection: View {
    let memberID: String
    @Environment(AppModel.self) private var model
    @Environment(TransitStore.self) private var transit
    @Environment(MapCoordinator.self) private var map

    var body: some View {
        if let report = model.circles?.locations[memberID] {
            let bus = transit.bus(forMember: memberID, report: report)
            Section("Transit") {
                Button {
                    open(.trip(.member(memberID)))
                } label: {
                    Label {
                        Text("Route Options")
                    } icon: {
                        IconTile(symbol: "arrow.triangle.turn.up.right.diamond.fill", color: .blue)
                    }
                }
                if let bus {
                    Button {
                        open(.catchBus(memberID))
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Catch the Same Bus")
                                Text("On the \(transit.routes[bus.routeID]?.name ?? bus.routeID) bus")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            IconTile(symbol: "bus.fill", color: RouteOption.Mode.transit.color)
                        }
                    }
                }
                #if DEBUG
                if bus == nil {
                    Button("Pretend They're on a Bus (Debug)", systemImage: "ladybug") {
                        Task {
                            await transit.refreshBuses()
                            if let nearest = transit.buses.min(by: {
                                Geo.distance($0.coordinate, report.coordinate) < Geo.distance($1.coordinate, report.coordinate)
                            }) {
                                transit.debugMemberBuses[memberID] = nearest.id
                            }
                        }
                    }
                }
                #endif
            }
            .tint(.primary)
            .task(id: memberID) {
                // Buses are otherwise only polled while the Transit tab is open.
                await transit.loadNetwork()
                while !Task.isCancelled {
                    await transit.refreshBusesIfStale(maxAge: 15)
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        }
    }

    private func open(_ screen: TransitRoute) {
        transit.pendingScreen = screen
        map.selectedTab = .transit
    }
}
