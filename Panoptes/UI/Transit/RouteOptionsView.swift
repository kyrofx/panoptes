import CoreLocation
import MapKit
import SwiftUI

/// Walking, driving, cycling and Blacksburg Transit to a friend, a stop or a place. The selected
/// option is drawn on the map, ETAs refresh as you move (every 30 s or 100 m), and Go hands off
/// to Apple Maps for turn-by-turn.
struct RouteOptionsView: View {
    let destination: TripDestination
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(TransitStore.self) private var transit
    @Environment(LocationService.self) private var location
    @Environment(MapCoordinator.self) private var map
    @State private var planner = RouteOptionsModel()
    @State private var reminderResult: ReminderResult?

    private var ownerID: String { "route-options-\(destination)" }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(destinationName).font(.title3.bold())
                    if let updated = planner.updatedAt {
                        HStack(spacing: 4) {
                            if planner.isLoading { ProgressView().controlSize(.mini) }
                            Text("Updated \(FreshnessText.label(for: updated).lowercased())")
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            if location.location == nil {
                ContentUnavailableView(
                    "Location Unavailable", systemImage: "location.slash",
                    description: Text("Route Options needs your current location.")
                )
                .listRowBackground(Color.clear)
            } else if destinationCoordinate == nil {
                ContentUnavailableView(
                    "No Location", systemImage: "mappin.slash",
                    description: Text("There's no location for \(destinationName) yet.")
                )
                .listRowBackground(Color.clear)
            } else {
                Section("Options") {
                    if planner.options.isEmpty && planner.isLoading {
                        HStack {
                            ProgressView()
                            Text("Finding routes…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(planner.options) { option in
                        Button {
                            planner.selectedMode = option.mode
                        } label: {
                            OptionRow(option: option, isSelected: planner.selected?.mode == option.mode)
                        }
                        .tint(.primary)
                    }
                    ForEach(RouteOption.Mode.allCases.filter { planner.unavailable[$0] != nil }) { mode in
                        HStack(spacing: 12) {
                            IconTile(symbol: mode.symbol, color: .gray)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.title)
                                Text(planner.unavailable[mode] ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let plan = planner.selected?.transit {
                    Section("Steps") {
                        TransitSteps(plan: plan, destinationName: destinationName)
                        Button {
                            Task {
                                let departure = BTDeparture(
                                    routeID: plan.routeID, patternName: plan.patternName,
                                    stopName: plan.boardStop.name, time: plan.departure)
                                let result = await transit.reminders.addDeparture(departure, at: plan.boardStop, from: location.location)
                                reminderResult = ReminderResult(result)
                            }
                        } label: {
                            Label("Remind Me When to Leave", systemImage: "bell")
                        }
                        Button {
                            Task { await transit.remindToGetOff(at: plan.alightStop, routeID: plan.routeID) }
                        } label: {
                            Label(
                                transit.reminders.getOff?.stopID == plan.alightStop.id
                                    ? "Get-Off Reminder Set" : "Remind Me to Get Off",
                                systemImage: transit.reminders.getOff?.stopID == plan.alightStop.id ? "bell.fill" : "bell.badge")
                        }
                        .disabled(transit.reminders.getOff?.stopID == plan.alightStop.id)
                    }
                }

                if let option = planner.selected {
                    Section {
                        Button {
                            go(option)
                        } label: {
                            Text("Go").font(.headline).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .listRowBackground(Color.clear)
                        .listRowInsets(.init())
                    } footer: {
                        if let plan = option.transit {
                            Text("Opens walking directions to \(plan.boardStop.name) in Maps.")
                        } else {
                            Text("Opens turn-by-turn directions in Maps.")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Route Options")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refresh(force: true) }
        .task(id: destination) {
            // Dynamic ETA: re-plan every 30 s, or sooner after 100 m of movement (yours or the
            // friend's); `refreshIfNeeded` decides, this loop just asks often.
            while !Task.isCancelled {
                await refresh(force: false)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onChange(of: planner.selectedMode) { _, _ in showPreview(fit: true) }
        .onChange(of: planner.updatedAt) { _, _ in showPreview(fit: false) }
        .onDisappear {
            if map.routePreview?.owner == ownerID { map.routePreview = nil }
        }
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

    // MARK: Destination

    private var destinationName: String {
        switch destination {
        case .member(let id): model.circles?.member(id: id)?.name ?? "Friend"
        case .stop(let id): transit.stops[id]?.name ?? "Stop \(id)"
        case .place(let name, _, _): name
        }
    }

    private var destinationCoordinate: CLLocationCoordinate2D? {
        switch destination {
        case .member(let id): model.circles?.locations[id]?.coordinate
        case .stop(let id): transit.stops[id]?.coordinate
        case .place(_, let latitude, let longitude): .init(latitude: latitude, longitude: longitude)
        }
    }

    // MARK: Actions

    private func refresh(force: Bool) async {
        if case .stop = destination { await transit.loadNetwork() }
        guard let origin = location.location, let target = destinationCoordinate else { return }
        let hadOptions = !planner.options.isEmpty
        if force {
            await planner.refresh(from: origin, to: target, transit: transit)
        } else {
            await planner.refreshIfNeeded(from: origin, to: target, transit: transit)
        }
        if !hadOptions { showPreview(fit: true) }
    }

    private func showPreview(fit: Bool) {
        guard let target = destinationCoordinate,
            let preview = planner.preview(owner: ownerID, destinationName: destinationName, destination: target)
        else { return }
        map.routePreview = preview
        if fit {
            var points = preview.allCoordinates
            if let me = location.location { points.append(me.coordinate) }
            map.fit(points)
        }
    }

    private func go(_ option: RouteOption) {
        if let plan = option.transit {
            // The drop-off stop becomes the ride's destination: stops left and "Your stop is next".
            if transit.reminders.getOff?.stopID != plan.alightStop.id {
                Task { await transit.remindToGetOff(at: plan.alightStop, routeID: plan.routeID) }
            }
            Directions.openInMaps(to: plan.boardStop.coordinate, name: plan.boardStop.name, mode: MKLaunchOptionsDirectionsModeWalking)
        } else if let target = destinationCoordinate {
            Directions.openInMaps(to: target, name: destinationName, mode: option.mode.mapsMode)
        }
    }
}

private struct OptionRow: View {
    let option: RouteOption
    let isSelected: Bool
    @Environment(TransitStore.self) private var transit

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: option.mode.symbol, color: option.mode.color)
            VStack(alignment: .leading, spacing: 2) {
                if let plan = option.transit {
                    HStack(spacing: 6) {
                        RouteBadge(route: transit.routes[plan.routeID], id: plan.routeID, compact: true)
                        Text("from \(plan.boardStop.name)").lineLimit(1)
                    }
                } else {
                    Text(option.mode.title)
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(max(option.arrival.timeIntervalSinceNow, 60).travelTimeText)
                .font(.headline)
                .monospacedDigit()
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(.tint)
                .opacity(isSelected ? 1 : 0)
                .accessibilityHidden(!isSelected)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var subtitle: String {
        let arrive = "Arrive \(option.arrival.formatted(date: .omitted, time: .shortened))"
        if let plan = option.transit {
            return "Departs \(plan.departure.formatted(date: .omitted, time: .shortened)) · \(arrive)"
        }
        if let distance = option.distance { return "\(Format.distance(distance)) · \(arrive)" }
        return arrive
    }
}

/// Walk to the stop, ride, walk the rest.
private struct TransitSteps: View {
    let plan: TransitPlan
    let destinationName: String
    @Environment(TransitStore.self) private var transit

    var body: some View {
        step(
            symbol: "figure.walk", color: .orange,
            title: "Walk \(plan.walkToStop.travelTimeText) to \(plan.boardStop.name)",
            detail: "Leave by \(plan.departure.addingTimeInterval(-plan.walkToStop).formatted(date: .omitted, time: .shortened))")
        HStack(spacing: 12) {
            RouteBadge(route: transit.routes[plan.routeID], id: plan.routeID)
                .fixedSize()
                .frame(minWidth: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Departs")
                    Text(plan.departure, format: .dateTime.hour().minute())
                }
                Text(
                    "Ride \(plan.rideTime.travelTimeText) · \(plan.stopCount) stop\(plan.stopCount == 1 ? "" : "s") to \(plan.alightStop.name)\(plan.isLiveArrival ? "" : " (estimated)")"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            DepartureTime(time: plan.departure, style: .short)
        }
        step(
            symbol: "figure.walk", color: .orange,
            title: "Walk \(plan.walkFromStop.travelTimeText) to \(destinationName)",
            detail: "Arrive \(plan.arrival.formatted(date: .omitted, time: .shortened))")
    }

    private func step(symbol: String, color: Color, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
