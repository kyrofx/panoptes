import CoreLocation
import MapKit
import SwiftUI

/// "Virginia Tech" section in the Places tab: dining, hours, buildings, parking and campus status.
/// Shown near Blacksburg (or when location is unknown).
struct CampusSection: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location

    static let campus = CLLocation(latitude: 37.2284, longitude: -80.4234)

    var body: some View {
        @Bindable var campus = model.campus
        if location.location.map({ $0.distance(from: Self.campus) < 50_000 }) ?? true {
            Section {
                NavigationLink {
                    DiningView(detent: $detent)
                } label: {
                    CampusRowLabel(
                        title: "Dining", symbol: "fork.knife", color: .orange,
                        detail: campus.hoursLoadedAt == nil ? nil : "\(campus.openCount(.dining)) open now")
                }
                NavigationLink {
                    CampusHoursView(detent: $detent)
                } label: {
                    CampusRowLabel(title: "Hours", symbol: "clock", color: .teal, detail: "Rec, student centers, libraries")
                }
                NavigationLink {
                    BuildingSearchView(detent: $detent)
                } label: {
                    CampusRowLabel(title: "Buildings", symbol: "building.columns", color: .brown, detail: nil)
                }
                Toggle(isOn: $campus.showsParking) {
                    CampusRowLabel(title: "Parking Lots on Map", symbol: "parkingsign", color: .blue, detail: nil)
                }
                Link(destination: URL(string: "https://www.vt.edu/status.html")!) {
                    CampusRowLabel(
                        title: "Campus Status", symbol: "exclamationmark.bubble", color: .red, detail: "Closings, delays and VT Alerts")
                }
                .tint(.primary)
            } header: {
                Text("Virginia Tech")
            }
            .task { await campus.loadHours() }
        }
    }
}

private struct CampusRowLabel: View {
    let title: String
    let symbol: String
    let color: Color
    let detail: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(color.gradient, in: .rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: Status

/// "Open · Lunch until 2:00 PM", "Closes soon · 8:00 PM", "Closed · Opens 5:00 PM".
struct CampusStatusText: View {
    let unit: CampusUnit
    var now: Date = .now

    var body: some View {
        let status = Self.status(unit, now: now)
        HStack(spacing: 4) {
            Text(status.headline).foregroundStyle(status.color).fontWeight(.medium)
            if let detail = status.detail {
                Text("·")
                Text(detail)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    static func status(_ unit: CampusUnit, now: Date) -> (headline: String, detail: String?, color: Color) {
        if unit.kind == .library {
            return unit.libraryOpen == true ? ("Open", unit.rendered, .green) : ("Closed", unit.rendered, .secondary)
        }
        let time = Date.FormatStyle(date: .omitted, time: .shortened)
        if let period = unit.currentPeriod(at: now) {
            let until = (period.label.isEmpty ? "Until " : "\(period.label) until ") + period.close.formatted(time)
            // A next period that starts when this one ends (Breakfast → Lunch) isn't closing.
            let continues = unit.periods.contains { $0.open > period.open && $0.open.timeIntervalSince(period.close) < 120 }
            if !continues, period.close.timeIntervalSince(now) < 1800 {
                return ("Closes soon", period.close.formatted(time), .orange)
            }
            return ("Open", until, .green)
        }
        if let next = unit.nextPeriod(after: now) {
            return ("Closed", "Opens \(next.open.formatted(time))", .secondary)
        }
        return ("Closed", unit.periods.isEmpty ? "Not open today" : "Done for today", .secondary)
    }
}

private func periodText(_ period: CampusPeriod) -> String {
    let time = Date.FormatStyle(date: .omitted, time: .shortened)
    return "\(period.open.formatted(time)) – \(period.close.formatted(time))"
}

// MARK: Dining

struct DiningView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @AppStorage("campus.diningOpenOnly") private var openOnly = false

    var body: some View {
        let campus = model.campus
        let halls = campus.diningHalls(openOnly: openOnly)
        List {
            if halls.isEmpty {
                if campus.isLoadingHours && campus.units(.dining).isEmpty {
                    ProgressView().frame(maxWidth: .infinity)
                } else if campus.hoursFailed {
                    ContentUnavailableView(
                        "Can't Load Dining Hours", systemImage: "wifi.slash",
                        description: Text("Virginia Tech's hours service didn't respond. Pull to try again."))
                } else {
                    ContentUnavailableView(openOnly ? "Nothing Open Right Now" : "No Dining Hours Today", systemImage: "fork.knife")
                }
            }
            ForEach(halls, id: \.hall) { hall in
                Section(hall.hall) {
                    ForEach(hall.units) { unit in
                        NavigationLink {
                            CampusUnitView(unit: unit, detent: $detent)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(unit.shortName).font(.headline)
                                CampusStatusText(unit: unit)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Dining")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Toggle("Open Now", systemImage: "clock.badge.checkmark", isOn: $openOnly)
                    .toggleStyle(.button)
            }
        }
        .task { await campus.loadHours() }
        .refreshable { await campus.loadHours(force: true) }
    }
}

/// A dining location, rec facility, student center or library: today's hours, where it is,
/// and (for dining) today's menu.
struct CampusUnitView: View {
    let unit: CampusUnit
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @State private var menu: CampusMenu?
    @State private var menuFailed = false
    @State private var meal: String?

    var body: some View {
        let building = model.campus.building(for: unit)
        List {
            Section {
                CampusStatusText(unit: unit)
                ForEach(unit.periods, id: \.self) { period in
                    LabeledContent(period.label.isEmpty ? "Hours" : period.label, value: periodText(period))
                }
                if unit.kind == .library, let rendered = unit.rendered {
                    LabeledContent("Today", value: rendered)
                }
                if let building {
                    Button("Show on Map", systemImage: "map") {
                        model.campus.pin = building
                        map.focus(building.coordinate, distance: 900)
                        detent = .medium
                    }
                    Button("Directions", systemImage: "figure.walk") {
                        Directions.openInMaps(to: building.coordinate, name: unit.name, mode: MKLaunchOptionsDirectionsModeWalking)
                    }
                }
            } header: {
                if let hall = unit.hall { Text(hall) }
            }

            if unit.menuLocation != nil {
                menuSections
            }

            if !unit.links.isEmpty {
                Section {
                    ForEach(unit.links, id: \.self) { link in
                        Link(link.label, destination: link.url)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle(unit.shortName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: unit.id) { await loadMenu() }
        .task { await model.campus.loadBuildings() }
        .onDisappear { if model.campus.pin == building { model.campus.pin = nil } }
    }

    @ViewBuilder private var menuSections: some View {
        if let menu {
            if menu.meals.isEmpty {
                Section("Menu") { Text("No menu posted for today.").foregroundStyle(.secondary) }
            } else {
                let selected = menu.meals.first { $0.name == meal } ?? menu.meals[0]
                Section {
                    if menu.meals.count > 1 {
                        Picker("Meal", selection: Binding(get: { selected.name }, set: { meal = $0 })) {
                            ForEach(menu.meals) { Text($0.name).tag($0.name) }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }
                } header: {
                    Text("Today's Menu")
                }
                ForEach(selected.sections) { section in
                    Section(section.name) {
                        ForEach(section.items) { item in
                            MenuItemRow(item: item)
                        }
                    }
                }
                Section {
                } footer: {
                    Text("From Virginia Tech Dining Services. Check allergens with staff; recipes and suppliers can change.")
                }
            }
        } else if menuFailed {
            Section("Menu") { Text("Couldn't load today's menu.").foregroundStyle(.secondary) }
        } else {
            Section("Menu") { ProgressView().frame(maxWidth: .infinity) }
        }
    }

    private func loadMenu() async {
        guard unit.menuLocation != nil else { return }
        do {
            menu = try await model.campus.menu(for: unit)
            // Start on the meal being served now, if the hours name it.
            if let current = unit.currentPeriod()?.label.lowercased(),
                let match = menu?.meals.first(where: { current.contains($0.name.lowercased()) || $0.name.lowercased().contains(current) })
            {
                meal = match.name
            }
        } catch {
            menuFailed = true
        }
    }
}

private struct MenuItemRow: View {
    let item: CampusMenu.Item

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(item.name).font(.body.weight(.medium))
                if item.isVegan {
                    DietBadge(text: "Vegan", color: .green)
                } else if item.isVegetarian {
                    DietBadge(text: "Vegetarian", color: .mint)
                }
            }
            if !item.detail.isEmpty {
                Text(item.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            if !item.allergens.isEmpty {
                Text("Contains: \(item.allergens)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .combine)
    }
}

private struct DietBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: .capsule)
    }
}

// MARK: Hours

struct CampusHoursView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @State private var kind: CampusKind = .recreation

    var body: some View {
        let campus = model.campus
        let units = campus.units(kind).sorted { a, b in
            a.isOpen() != b.isOpen() ? a.isOpen() : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        List {
            Section {
                Picker("Kind", selection: $kind) {
                    ForEach([CampusKind.recreation, .studentCenter, .library]) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            if units.isEmpty {
                if campus.isLoadingHours {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    ContentUnavailableView("No Hours Today", systemImage: kind.symbol)
                }
            }
            Section {
                ForEach(units) { unit in
                    NavigationLink {
                        CampusUnitView(unit: unit, detent: $detent)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(unit.name).font(.headline)
                            CampusStatusText(unit: unit)
                        }
                    }
                }
            } footer: {
                if !units.isEmpty {
                    Text(
                        kind == .library
                            ? "From University Libraries." : "From Virginia Tech's hours service. Holiday and event hours may differ.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Hours")
        .task { await campus.loadHours() }
        .refreshable { await campus.loadHours(force: true) }
    }
}

// MARK: Buildings

struct BuildingSearchView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(LocationService.self) private var location
    @State private var query = ""

    var body: some View {
        let campus = model.campus
        let results = campus.searchBuildings(query, near: location.location).prefix(query.isEmpty ? 40 : 150)
        List {
            if campus.buildings.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            }
            Section {
                ForEach(results) { building in
                    Button {
                        campus.pin = building
                        map.focus(building.coordinate, distance: 900)
                        detent = .medium
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(building.name).font(.headline)
                                HStack(spacing: 4) {
                                    if let use = building.use { Text(use) }
                                    if let me = location.location {
                                        if building.use != nil { Text("·") }
                                        Text(
                                            Format.distance(
                                                me.distance(from: CLLocation(latitude: building.latitude, longitude: building.longitude))))
                                    }
                                }
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if campus.pin == building {
                                Image(systemName: "mappin.circle.fill").foregroundStyle(.tint)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .tint(.primary)
                    .swipeActions {
                        Button("Directions", systemImage: "figure.walk") {
                            Directions.openInMaps(to: building.coordinate, name: building.name, mode: MKLaunchOptionsDirectionsModeWalking)
                        }
                        .tint(.blue)
                    }
                }
            } header: {
                if query.isEmpty, !campus.buildings.isEmpty, location.location != nil { Text("Nearby") }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Buildings")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Buildings")
        .task { await campus.loadBuildings() }
        .onDisappear { campus.pin = nil }
    }
}

// MARK: Parking

struct ParkingLotView: View {
    let lot: ParkingLot
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let permits = model.campus.permits[lot.number] ?? []
        NavigationStack {
            List {
                Section {
                    LabeledContent("Lot", value: "\(lot.number)")
                    if let precinct = lot.precinct { LabeledContent("Area", value: precinct) }
                    if let snow = lot.snowStatus { LabeledContent("Snow", value: snow) }
                    Button("Directions", systemImage: "car.fill") {
                        Directions.openInMaps(to: lot.center.clCoordinate, name: lot.name, mode: MKLaunchOptionsDirectionsModeDriving)
                    }
                }
                Section {
                    if permits.isEmpty {
                        Text("No space details for this lot.").foregroundStyle(.secondary)
                    }
                    ForEach(permits, id: \.self) { permit in
                        LabeledContent(permit.label, value: "\(permit.count)")
                    }
                } header: {
                    Text("Spaces")
                } footer: {
                    Text("From Virginia Tech's campus map. Follow the signs at the lot: rules change after hours and during events.")
                }
            }
            .navigationTitle(lot.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .opaqueSheetBackground()
    }
}
