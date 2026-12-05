import CoreLocation
import Foundation

// Virginia Tech's public data, read directly by the app (no key, no account):
//   - Hours: apps.students.vt.edu (dining "hours", recreation "rshours", student centers "schours").
//     The same JSON the university's own hours pages load. Times are Eastern.
//   - Menus: foodpro.students.vt.edu/menus/API (JSON).
//   - Libraries: LibCal hours widget API (api3.libcal.com, institution 3029).
//   - Buildings and parking lots: the campus map's ArcGIS feature services (arcgis-central.gis.vt.edu).
// None of these are documented for outside use. See DECISIONS.md.

// MARK: Models

nonisolated enum CampusKind: String, Sendable, CaseIterable, Identifiable {
    case dining, recreation, studentCenter, library

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dining: "Dining"
        case .recreation: "Recreation"
        case .studentCenter: "Student Centers"
        case .library: "Libraries"
        }
    }

    var symbol: String {
        switch self {
        case .dining: "fork.knife"
        case .recreation: "figure.run"
        case .studentCenter: "building.2"
        case .library: "books.vertical"
        }
    }
}

/// One opening period today, for example Lunch 10:30 AM – 2:00 PM.
nonisolated struct CampusPeriod: Hashable, Sendable {
    var label: String
    var open: Date
    var close: Date
}

/// A dining location, recreation facility, student center or library with today's hours.
nonisolated struct CampusUnit: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    /// The building or hall, e.g. "Turner Place" for "Turner Place - Qdoba".
    var hall: String?
    var kind: CampusKind
    var periods: [CampusPeriod]
    /// For libraries, LibCal's own text ("12am - 10pm") and open flag; periods are empty.
    var rendered: String?
    var libraryOpen: Bool?
    /// FoodPro location number for the menu, from the unit's "Today's Menu" link.
    var menuLocation: String?
    var links: [CampusLink]

    /// Name without the hall prefix ("Qdoba" for "Turner Place - Qdoba").
    var shortName: String {
        guard let hall, name.hasPrefix(hall + " - ") else { return name }
        return String(name.dropFirst(hall.count + 3))
    }

    func isOpen(at date: Date = .now) -> Bool {
        if let libraryOpen { return libraryOpen }
        return periods.contains { $0.open <= date && date < $0.close }
    }

    func currentPeriod(at date: Date = .now) -> CampusPeriod? {
        periods.first { $0.open <= date && date < $0.close }
    }

    func nextPeriod(after date: Date = .now) -> CampusPeriod? {
        periods.filter { $0.open > date }.min { $0.open < $1.open }
    }
}

nonisolated struct CampusLink: Hashable, Sendable {
    var label: String
    var url: URL
}

nonisolated struct CampusMenu: Sendable {
    struct Meal: Identifiable, Sendable {
        var id: String { name }
        var name: String
        var sections: [Section]
    }
    struct Section: Identifiable, Sendable {
        var id: String { name }
        var name: String
        var items: [Item]
    }
    struct Item: Identifiable, Sendable {
        var id: String
        var name: String
        var detail: String
        var portion: String
        var allergens: String
        var isVegan: Bool
        var isVegetarian: Bool
    }
    var meals: [Meal]
}

nonisolated struct CampusBuilding: Identifiable, Hashable, Codable, Sendable {
    var id: String { name }
    var name: String
    var use: String?
    var latitude: Double
    var longitude: Double

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

nonisolated struct ParkingLot: Identifiable, Hashable, Codable, Sendable {
    var id: Int { number }
    var number: Int
    var name: String
    var precinct: String?
    var snowStatus: String?
    /// Outer rings, [longitude, latitude] pairs flattened to coordinates.
    var rings: [[Coordinate]]
    var center: Coordinate

    nonisolated struct Coordinate: Hashable, Codable, Sendable {
        var latitude: Double
        var longitude: Double
        var clCoordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }
}

/// How many spaces of each kind a lot has ("C/G": 120, "Visitor": 8, ...).
nonisolated struct ParkingPermitCount: Hashable, Codable, Sendable {
    var type: String
    var count: Int
}

// MARK: Client

nonisolated struct CampusClient: Sendable {
    static let eastern = TimeZone(identifier: "America/New_York")!

    static var easternCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = eastern
        return calendar
    }

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: Hours

    /// Today's (Eastern) hours for one of the three hours services.
    func units(_ kind: CampusKind, on date: Date = .now) async throws -> [CampusUnit] {
        let service: String
        switch kind {
        case .dining: service = "hours"
        case .recreation: service = "rshours"
        case .studentCenter: service = "schours"
        case .library: return try await libraries()
        }
        let day = Self.dayString(date, format: "yyyy-MM-dd")
        let url = URL(string: "https://apps.students.vt.edu/\(service)/Api/NonRestricted/UnitsOpenOnDay/Date/\(day)")!
        let raw = try JSONDecoder().decode([RawUnit].self, from: try await get(url))
        return raw.map { Self.unit(from: $0, kind: kind) }
    }

    func libraries() async throws -> [CampusUnit] {
        let url = URL(string: "https://api3.libcal.com/api_hours_today.php?iid=3029&lid=0&format=json&systemTime=0")!
        let raw = try JSONDecoder().decode(RawLibCal.self, from: try await get(url))
        // Top-level locations only; departments inside a library carry parent_lid.
        return raw.locations.filter { $0.parent_lid == nil }.map {
            CampusUnit(
                id: "library-\($0.lid)", name: $0.name, hall: nil, kind: .library, periods: [],
                rendered: $0.rendered, libraryOpen: $0.times?.currently_open ?? false,
                menuLocation: nil, links: URL(string: $0.url ?? "").map { [CampusLink(label: "Website", url: $0)] } ?? [])
        }
    }

    static func unit(from raw: RawUnit, kind: CampusKind) -> CampusUnit {
        let parts = raw.name.components(separatedBy: " - ")
        let links = raw.urls.compactMap { link -> CampusLink? in
            guard let url = URL(string: link.url.replacingOccurrences(of: "http://", with: "https://")) else { return nil }
            return CampusLink(label: link.label ?? "Website", url: url)
        }
        // "http://foodpro.students.vt.edu/menus/MenuAtLocation.aspx?locationNum=15&naFlag=1"
        let menu = raw.urls.lazy.compactMap { URLComponents(string: $0.url)?.queryItems?.first { $0.name == "locationNum" }?.value }.first
        let periods = raw.hours.compactMap(period).sorted { $0.open < $1.open }
        return CampusUnit(
            id: "\(kind.rawValue)-\(raw.id)", name: raw.name, hall: parts.count > 1 ? parts[0] : nil,
            kind: kind, periods: periods, rendered: nil, libraryOpen: nil, menuLocation: menu,
            links: links.filter { !$0.url.absoluteString.contains("MenuAtLocation") })
    }

    /// "2026-12-04" + "07:00:01" … "10:30:00", Eastern. A close before the open runs past midnight.
    static func period(_ raw: RawUnit.Hours) -> CampusPeriod? {
        guard let open = date(raw.start, raw.open_time), var close = date(raw.end ?? raw.start, raw.close_time) else { return nil }
        if close <= open { close = close.addingTimeInterval(86_400) }
        let label = raw.label?.trimmingCharacters(in: .whitespaces) ?? ""
        return CampusPeriod(label: label == "Regular Hours" ? "" : label, open: open, close: close)
    }

    private static func date(_ day: String, _ time: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = eastern
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: "\(day) \(time)")
    }

    static func dayString(_ date: Date, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = eastern
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    // MARK: Menus

    func menu(location: String, on date: Date = .now) async throws -> CampusMenu {
        var components = URLComponents(string: "https://foodpro.students.vt.edu/menus/API/MenuAtLocation.aspx")!
        components.queryItems = [
            .init(name: "locationNum", value: location),
            .init(name: "dtdate", value: Self.dayString(date, format: "MM/dd/yyyy")),
        ]
        let raw = try JSONDecoder().decode(RawMenu.self, from: try await get(components.url!))
        return Self.menu(from: raw)
    }

    static func menu(from raw: RawMenu) -> CampusMenu {
        CampusMenu(
            meals: (raw.meals ?? []).map { meal in
                CampusMenu.Meal(
                    name: meal.mealName,
                    sections: (meal.sections ?? []).map { section in
                        CampusMenu.Section(
                            name: section.sectionName,
                            items: (section.recipes ?? []).map { recipe in
                                let legend = Set((recipe.legendImages ?? []).map { $0.lowercased() })
                                let portion = [recipe.portionSize, recipe.portionUnit?.lowercased()].compactMap { $0?.nonEmpty }.joined(
                                    separator: " ")
                                return CampusMenu.Item(
                                    id: recipe.recipeId + section.sectionName, name: recipe.name.trimmingCharacters(in: .whitespaces),
                                    detail: recipe.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                                    portion: portion, allergens: recipe.allergens ?? "",
                                    isVegan: legend.contains("vegan"), isVegetarian: legend.contains("vegetarian"))
                            })
                    }.filter { !$0.items.isEmpty })
            }.filter { !$0.sections.isEmpty })
    }

    // MARK: Campus map

    private static let arcgis = "https://arcgis-central.gis.vt.edu/arcgis/rest/services/vtcampusmap"

    /// Every building with its center point (about 770, no shapes).
    func buildings() async throws -> [CampusBuilding] {
        var components = URLComponents(string: "\(Self.arcgis)/Buildings/FeatureServer/0/query")!
        components.queryItems = [
            .init(name: "where", value: "1=1"), .init(name: "outFields", value: "name,bldg_use,latitude,longitude"),
            .init(name: "returnGeometry", value: "false"), .init(name: "f", value: "json"),
        ]
        let raw = try JSONDecoder().decode(RawFeatures<RawBuilding>.self, from: try await get(components.url!))
        var seen = Set<String>()
        return raw.features.compactMap { feature in
            let b = feature.attributes
            guard let name = b.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty, let lat = b.latitude, let lon = b.longitude,
                lat != 0, seen.insert(name).inserted
            else { return nil }
            return CampusBuilding(name: name, use: b.bldg_use, latitude: lat, longitude: lon)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Active parking lots as simplified outlines (about 160).
    func parkingLots() async throws -> [ParkingLot] {
        var components = URLComponents(string: "\(Self.arcgis)/ParkingLots/FeatureServer/0/query")!
        components.queryItems = [
            .init(name: "where", value: "status='Active'"),
            .init(name: "outFields", value: "lot_name,lot_number,snow_status,precinct"),
            .init(name: "outSR", value: "4326"), .init(name: "geometryPrecision", value: "5"),
            .init(name: "maxAllowableOffset", value: "0.00003"), .init(name: "f", value: "geojson"),
        ]
        let raw = try JSONDecoder().decode(RawGeoJSON.self, from: try await get(components.url!))
        return raw.features.compactMap { feature in
            guard let number = feature.properties.lot_number, let geometry = feature.geometry else { return nil }
            let rings: [[ParkingLot.Coordinate]] = geometry.outerRings.map(Self.ring).filter { $0.count > 2 }
            guard let first = rings.first else { return nil }
            let name = feature.properties.lot_name?.trimmingCharacters(in: .whitespaces)
            return ParkingLot(
                number: Int(number), name: name ?? "Lot \(Int(number))",
                precinct: feature.properties.precinct, snowStatus: feature.properties.snow_status,
                rings: rings, center: Self.center(of: first))
        }
    }

    private static func ring(_ pairs: [[Double]]) -> [ParkingLot.Coordinate] {
        pairs.compactMap { pair -> ParkingLot.Coordinate? in
            guard pair.count >= 2 else { return nil }
            return ParkingLot.Coordinate(latitude: pair[1], longitude: pair[0])
        }
    }

    private static func center(of ring: [ParkingLot.Coordinate]) -> ParkingLot.Coordinate {
        var latitude = 0.0
        var longitude = 0.0
        for point in ring {
            latitude += point.latitude
            longitude += point.longitude
        }
        let count = Double(max(ring.count, 1))
        return ParkingLot.Coordinate(latitude: latitude / count, longitude: longitude / count)
    }

    /// Space counts by kind for every lot, keyed by lot number.
    func parkingPermits() async throws -> [Int: [ParkingPermitCount]] {
        var components = URLComponents(string: "\(Self.arcgis)/ParkingSpaces/FeatureServer/0/query")!
        components.queryItems = [
            .init(name: "where", value: "1=1"),
            .init(name: "outStatistics", value: #"[{"statisticType":"count","onStatisticField":"objectid","outStatisticFieldName":"n"}]"#),
            .init(name: "groupByFieldsForStatistics", value: "lotnumber,type"), .init(name: "f", value: "json"),
        ]
        let raw = try JSONDecoder().decode(RawFeatures<RawPermit>.self, from: try await get(components.url!))
        var result: [Int: [ParkingPermitCount]] = [:]
        for feature in raw.features {
            let p = feature.attributes
            guard let lot = p.lotnumber, let type = p.type?.nonEmpty, type != "Access Aisle", let n = p.n, n > 0 else { continue }
            result[Int(lot), default: []].append(ParkingPermitCount(type: type, count: n))
        }
        return result.mapValues { $0.sorted { $0.count > $1.count } }
    }

    // MARK: HTTP

    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    // MARK: Wire formats

    struct RawUnit: Decodable, Sendable {
        struct Link: Decodable, Sendable {
            let url: String
            let label: String?
        }
        struct Hours: Decodable, Sendable {
            let start: String
            let end: String?
            let open_time: String
            let close_time: String
            let label: String?
        }
        let id: String
        let name: String
        let urls: [Link]
        let hours: [Hours]
    }

    struct RawLibCal: Decodable, Sendable {
        struct Location: Decodable, Sendable {
            struct Times: Decodable, Sendable { let currently_open: Bool? }
            let lid: Int
            let name: String
            let url: String?
            let parent_lid: Int?
            let times: Times?
            let rendered: String?
        }
        let locations: [Location]
    }

    struct RawMenu: Decodable, Sendable {
        struct Meal: Decodable, Sendable {
            let mealName: String
            let sections: [Section]?
        }
        struct Section: Decodable, Sendable {
            let sectionName: String
            let recipes: [Recipe]?
        }
        struct Recipe: Decodable, Sendable {
            let recipeId: String
            let name: String
            let legendImages: [String]?
            let description: String?
            let portionSize: String?
            let portionUnit: String?
            let allergens: String?
        }
        let meals: [Meal]?
    }

    struct RawFeatures<A: Decodable & Sendable>: Decodable, Sendable {
        struct Feature: Decodable, Sendable { let attributes: A }
        let features: [Feature]
    }

    struct RawBuilding: Decodable, Sendable {
        let name: String?
        let bldg_use: String?
        let latitude: Double?
        let longitude: Double?
    }

    struct RawPermit: Decodable, Sendable {
        let lotnumber: Double?
        let type: String?
        let n: Int?
    }

    struct RawGeoJSON: Decodable, Sendable {
        struct Feature: Decodable, Sendable {
            struct Properties: Decodable, Sendable {
                let lot_name: String?
                let lot_number: Double?
                let snow_status: String?
                let precinct: String?
            }
            let geometry: Geometry?
            let properties: Properties
        }
        /// Polygon: [ring][point][lon, lat]. MultiPolygon: [polygon][ring][point][lon, lat].
        struct Geometry: Decodable, Sendable {
            let outerRings: [[[Double]]]

            private enum CodingKeys: String, CodingKey { case type, coordinates }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                switch try container.decode(String.self, forKey: .type) {
                case "Polygon":
                    outerRings = Array(try container.decode([[[Double]]].self, forKey: .coordinates).prefix(1))
                case "MultiPolygon":
                    outerRings = try container.decode([[[[Double]]]].self, forKey: .coordinates).compactMap(\.first)
                default:
                    outerRings = []
                }
            }
        }
        let features: [Feature]
    }
}
