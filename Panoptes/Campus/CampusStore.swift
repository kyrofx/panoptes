import CoreLocation
import Foundation
import Observation

/// Virginia Tech campus data: today's hours (dining, recreation, student centers, libraries),
/// dining menus, the building directory and parking lots. Everything is public and read
/// straight from the university's services (see `CampusClient`); nothing about the user is sent.
@Observable
final class CampusStore {
    private(set) var units: [CampusKind: [CampusUnit]] = [:]
    private(set) var hoursLoadedAt: Date?
    private(set) var hoursDay: String?
    private(set) var hoursFailed = false
    private(set) var isLoadingHours = false

    private(set) var buildings: [CampusBuilding] = []
    private(set) var lots: [ParkingLot] = []
    private(set) var permits: [Int: [ParkingPermitCount]] = [:]

    /// Parking lot outlines on the map (layers menu).
    var showsParking: Bool = UserDefaults.standard.bool(forKey: "campus.parking") {
        didSet {
            UserDefaults.standard.set(showsParking, forKey: "campus.parking")
            if showsParking { Task { await loadParking() } }
        }
    }
    /// The lot whose details are showing, from a tap on its badge.
    var selectedLot: ParkingLot?
    /// A building or dining hall picked in the Places tab, marked on the map.
    var pin: CampusBuilding?

    private let client = CampusClient()
    private var menus: [String: CampusMenu] = [:]

    init() {
        buildings = Self.readCache([CampusBuilding].self, "campus-buildings.json", maxAge: 7 * 86_400) ?? []
        if showsParking { Task { await loadParking() } }
    }

    // MARK: Hours

    /// Loads today's hours (Eastern) for every kind, at most every 30 minutes unless `force`.
    func loadHours(force: Bool = false) async {
        let today = CampusClient.dayString(.now, format: "yyyy-MM-dd")
        if !force, hoursDay == today, let hoursLoadedAt, hoursLoadedAt.timeIntervalSinceNow > -1800 { return }
        guard !isLoadingHours else { return }
        isLoadingHours = true
        defer { isLoadingHours = false }
        var failed = false
        for kind in CampusKind.allCases {
            do {
                units[kind] = try await client.units(kind)
            } catch {
                failed = true
            }
        }
        hoursFailed = failed && units.values.allSatisfy(\.isEmpty)
        hoursDay = today
        hoursLoadedAt = .now
    }

    func units(_ kind: CampusKind) -> [CampusUnit] { units[kind] ?? [] }

    func openCount(_ kind: CampusKind, at date: Date = .now) -> Int {
        units(kind).filter { $0.isOpen(at: date) }.count
    }

    /// Dining units grouped by hall, halls with something open first.
    func diningHalls(openOnly: Bool, at date: Date = .now) -> [(hall: String, units: [CampusUnit])] {
        let shown = units(.dining).filter { !openOnly || $0.isOpen(at: date) }
        let grouped = Dictionary(grouping: shown) { $0.hall ?? $0.name }
        return grouped.map {
            (hall: $0.key, units: $0.value.sorted { $0.shortName.localizedStandardCompare($1.shortName) == .orderedAscending })
        }
        .sorted { a, b in
            let aOpen = a.units.contains { $0.isOpen(at: date) }
            let bOpen = b.units.contains { $0.isOpen(at: date) }
            return aOpen != bOpen ? aOpen : a.hall < b.hall
        }
    }

    // MARK: Menus

    func menu(for unit: CampusUnit) async throws -> CampusMenu? {
        guard let location = unit.menuLocation else { return nil }
        let key = "\(location)-\(CampusClient.dayString(.now, format: "yyyy-MM-dd"))"
        if let cached = menus[key] { return cached }
        let menu = try await client.menu(location: location)
        menus[key] = menu
        return menu
    }

    // MARK: Buildings

    func loadBuildings() async {
        guard buildings.isEmpty, let fresh = try? await client.buildings(), !fresh.isEmpty else { return }
        buildings = fresh
        Self.writeCache(fresh, "campus-buildings.json")
    }

    /// Matches for `query`; with no query, named buildings nearest to `here` (or A to Z).
    /// Parenthesized names are minor structures like sheds and storage, shown only when searched.
    func searchBuildings(_ query: String, near here: CLLocation? = nil) -> [CampusBuilding] {
        let terms = query.lowercased().split(separator: " ").map(String.init)
        guard !terms.isEmpty else {
            let named = buildings.filter { !$0.name.hasPrefix("(") }
            guard let here else { return named }
            return named.sorted {
                here.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                    < here.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
            }
        }
        return buildings.filter { building in
            let haystack = "\(building.name) \(building.use ?? "")".lowercased()
            return terms.allSatisfy(haystack.contains)
        }
        .sorted { a, b in
            let aPrefix = a.name.lowercased().hasPrefix(terms[0])
            let bPrefix = b.name.lowercased().hasPrefix(terms[0])
            if aPrefix != bPrefix { return aPrefix }
            let aMinor = a.name.hasPrefix("(")
            let bMinor = b.name.hasPrefix("(")
            return aMinor != bMinor ? bMinor : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Where a dining hall or other unit is, from the building directory.
    func building(for unit: CampusUnit) -> CampusBuilding? {
        let hall = (unit.hall ?? unit.name).lowercased()
        let alias = Self.hallAliases.first { hall.hasPrefix($0.key) }?.value ?? hall
        return buildings.first { $0.name.lowercased() == alias }
            ?? buildings.first { $0.name.lowercased().hasPrefix(alias) }
            ?? buildings.first { $0.name.lowercased().contains(alias) }
    }

    /// Hours names that differ from the building's name in the campus map.
    private static let hallAliases: [String: String] = [
        "perry place": "hitt hall",
        "turner place": "lavery hall",
        "west end": "cochrane hall",
        "squires": "squires student center",
        "johnston student center": "g. burke johnston student center",
        "glc": "graduate life center",
        "dietrick": "dietrick hall",
        "owens": "owens hall",
        "mccomas": "mccomas hall",
        "war memorial": "war memorial hall",
    ]

    // MARK: Parking

    func loadParking() async {
        if lots.isEmpty {
            if let cached = Self.readCache([ParkingLot].self, "campus-parking.json", maxAge: 7 * 86_400) {
                lots = cached
            } else if let fresh = try? await client.parkingLots(), !fresh.isEmpty {
                lots = fresh
                Self.writeCache(fresh, "campus-parking.json")
            }
        }
        if permits.isEmpty {
            if let cached = Self.readCache([Int: [ParkingPermitCount]].self, "campus-permits.json", maxAge: 7 * 86_400) {
                permits = cached
            } else if let fresh = try? await client.parkingPermits(), !fresh.isEmpty {
                permits = fresh
                Self.writeCache(fresh, "campus-permits.json")
            }
        }
    }

    // MARK: Cache

    private static func cacheURL(_ name: String) -> URL {
        URL.cachesDirectory.appending(path: name)
    }

    private static func readCache<T: Decodable>(_ type: T.Type, _ name: String, maxAge: TimeInterval) -> T? {
        let url = cacheURL(name)
        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
            modified.timeIntervalSinceNow > -maxAge, let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func writeCache<T: Encodable>(_ value: T, _ name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: cacheURL(name), options: .atomic)
    }
}

extension ParkingPermitCount {
    /// Plain-language name for the campus parking codes.
    var label: String {
        switch type {
        case "C/G": "Commuter / Graduate"
        case "C/G CP": "Commuter / Graduate (pay)"
        case "F/S": "Faculty / Staff"
        case "F/S CP": "Faculty / Staff (pay)"
        case "F/S C/G": "Faculty / Staff, Commuter / Graduate"
        case "F/S/G": "Faculty / Staff / Graduate"
        case "F/S/V": "Faculty / Staff / Visitor"
        case "R": "Resident"
        case "SR": "Senior Resident"
        case "M": "Motorcycle"
        case "V": "Visitor"
        case "SV": "Service Vehicle"
        case "SV 24-hour": "Service Vehicle (24 hours)"
        case "SV Short Term": "Service Vehicle (short term)"
        case "ADA": "Accessible"
        case "Meter": "Metered"
        default: type
        }
    }
}
