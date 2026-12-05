import CoreLocation
import MapKit
import Observation
import UIKit
import WeatherKit

/// Weather radar over the map (NOAA NEXRAD via the Iowa Environmental Mesonet) and current
/// conditions, forecast and alerts (Apple WeatherKit, falling back to the National Weather
/// Service when WeatherKit isn't available, such as unsigned development builds).
@Observable
final class WeatherStore {
    var showsRadar: Bool = UserDefaults.standard.bool(forKey: "weather.radar") {
        didSet {
            UserDefaults.standard.set(showsRadar, forKey: "weather.radar")
            if showsRadar { Task { await loadRadar() } } else { radar = nil }
        }
    }
    var isShowingDetails = false

    /// The radar image and the map rect it covers.
    private(set) var radar: (image: UIImage, rect: MKMapRect)?
    private(set) var radarValidAt: Date?
    private(set) var isMapMoving = false

    private(set) var current: Conditions?
    private(set) var hourly: [Hour] = []
    private(set) var alerts: [Alert] = []
    /// "Apple Weather" or "National Weather Service".
    private(set) var source: Source?
    private(set) var appleAttribution: (light: URL, dark: URL, legal: URL)?
    private(set) var lastUpdated: Date?

    enum Source { case apple, nws }

    struct Conditions {
        var temperature: Measurement<UnitTemperature>
        var symbol: String
        var summary: String
    }

    struct Hour: Identifiable {
        var date: Date
        var temperature: Measurement<UnitTemperature>
        var symbol: String
        var precipitationChance: Double?
        var id: Date { date }
    }

    struct Alert: Identifiable {
        var id: String
        var title: String
        var severity: String
        var summary: String
        var source: String
        var ends: Date?
        var detailsURL: URL?
    }

    @ObservationIgnored private var visibleRect: MKMapRect?
    @ObservationIgnored private var viewSize: CGSize = .zero
    @ObservationIgnored private var radarTask: Task<Void, Never>?
    @ObservationIgnored private var isRefreshing = false

    /// Cheap to call on every location fix: refreshes only when stale and idle.
    func refreshIfNeeded(at location: CLLocation) {
        guard !isRefreshing, lastUpdated.map({ $0.timeIntervalSinceNow < -900 }) ?? true else { return }
        isRefreshing = true
        Task {
            await refresh(at: location, force: true)
            isRefreshing = false
        }
    }

    // MARK: Radar

    func mapMoving() {
        if showsRadar, !isMapMoving { isMapMoving = true }
    }

    func mapSettled(rect: MKMapRect, size: CGSize) {
        visibleRect = rect
        viewSize = size
        isMapMoving = false
        guard showsRadar else { return }
        radarTask?.cancel()
        radarTask = Task { await loadRadar() }
    }

    /// Re-fetches the radar for the visible map. The mosaic updates every 5 minutes.
    func loadRadar() async {
        guard showsRadar, let rect = visibleRect, viewSize.width > 0 else { return }
        // The composite is ~500 m per pixel. Asking for more pixels than that only returns
        // big blocks, so request at most one pixel per 500 m and let the image view smooth it.
        let metersWide = rect.width * MKMetersPerMapPointAtLatitude(rect.origin.coordinate.latitude)
        let scale = min(2, 1024 / max(viewSize.width, viewSize.height), max(16, metersWide / 500) / viewSize.width)
        let width = max(4, Int(viewSize.width * scale))
        let height = max(4, Int(viewSize.height * scale))
        guard let url = Self.radarURL(rect: rect, width: width, height: height),
            let (data, response) = try? await URLSession.shared.data(from: url),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let image = UIImage(data: data), !Task.isCancelled
        else { return }
        radar = (image, rect)
        if radarValidAt == nil || radarValidAt!.timeIntervalSinceNow < -300 { await loadRadarTime() }
    }

    private func loadRadarTime() async {
        struct Info: Decodable { let valid: Date }
        guard let url = URL(string: "https://mesonet.agron.iastate.edu/data/gis/images/4326/USCOMP/n0q_0.json"),
            let (data, _) = try? await URLSession.shared.data(from: url)
        else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        radarValidAt = (try? decoder.decode(Info.self, from: data))?.valid
    }

    /// WMS GetMap for NEXRAD base reflectivity, in EPSG:3857 meters.
    static func radarURL(rect: MKMapRect, width: Int, height: Int) -> URL? {
        let half = 20_037_508.342789244
        let k = 2 * half / MKMapSize.world.width
        let minX = rect.minX * k - half
        let maxX = rect.maxX * k - half
        let maxY = half - rect.minY * k
        let minY = half - rect.maxY * k
        var components = URLComponents(string: "https://mesonet.agron.iastate.edu/cgi-bin/wms/nexrad/n0q.cgi")
        components?.queryItems = [
            .init(name: "SERVICE", value: "WMS"), .init(name: "VERSION", value: "1.1.1"),
            .init(name: "REQUEST", value: "GetMap"), .init(name: "LAYERS", value: "nexrad-n0q-900913"),
            .init(name: "STYLES", value: ""), .init(name: "SRS", value: "EPSG:3857"),
            .init(name: "BBOX", value: String(format: "%.0f,%.0f,%.0f,%.0f", minX, minY, maxX, maxY)),
            .init(name: "WIDTH", value: "\(width)"), .init(name: "HEIGHT", value: "\(height)"),
            .init(name: "FORMAT", value: "image/png"), .init(name: "TRANSPARENT", value: "TRUE"),
        ]
        return components?.url
    }

    // MARK: Conditions

    /// Loads conditions for `location` at most every 15 minutes, unless `force`.
    func refresh(at location: CLLocation?, force: Bool = false) async {
        guard let location else { return }
        if !force, let lastUpdated, lastUpdated.timeIntervalSinceNow > -900 { return }
        if await loadApple(location) == false { await loadNWS(location) }
        lastUpdated = .now
    }

    private func loadApple(_ location: CLLocation) async -> Bool {
        do {
            let service = WeatherService.shared
            let (now, hours, weatherAlerts) = try await service.weather(for: location, including: .current, .hourly, .alerts)
            current = Conditions(temperature: now.temperature, symbol: now.symbolName, summary: now.condition.description)
            hourly = hours.forecast.filter { $0.date > .now.addingTimeInterval(-3600) }.prefix(12).map {
                Hour(date: $0.date, temperature: $0.temperature, symbol: $0.symbolName, precipitationChance: $0.precipitationChance)
            }
            alerts = (weatherAlerts ?? []).map {
                Alert(
                    id: $0.detailsURL.absoluteString, title: $0.summary, severity: $0.severity.description,
                    summary: $0.region ?? "", source: $0.source, ends: nil, detailsURL: $0.detailsURL)
            }
            let attribution = try await service.attribution
            appleAttribution = (attribution.combinedMarkLightURL, attribution.combinedMarkDarkURL, attribution.legalPageURL)
            source = .apple
            return true
        } catch {
            return false
        }
    }

    // MARK: National Weather Service fallback (api.weather.gov, no key)

    private func loadNWS(_ location: CLLocation) async {
        // ~1 km precision: enough for the NWS 2.5 km forecast grid and alert zones, without
        // telling a third party exactly where the user is.
        let lat = String(format: "%.2f", location.coordinate.latitude)
        let lon = String(format: "%.2f", location.coordinate.longitude)
        struct Point: Decodable {
            struct P: Decodable { let forecastHourly: URL }
            let properties: P
        }
        struct Hourly: Decodable {
            struct P: Decodable { let periods: [Period] }
            struct Period: Decodable {
                let startTime: Date
                let temperature: Double
                let temperatureUnit: String
                let shortForecast: String
                let isDaytime: Bool
                let probabilityOfPrecipitation: Value?
            }
            struct Value: Decodable { let value: Double? }
            let properties: P
        }
        struct Alerts: Decodable {
            struct Feature: Decodable {
                let id: String
                let properties: P
            }
            struct P: Decodable {
                let event: String
                let severity: String
                let headline: String?
                let senderName: String?
                let ends: Date?
            }
            let features: [Feature]
        }
        if let point: Point = await Self.nws("https://api.weather.gov/points/\(lat),\(lon)"),
            let forecast: Hourly = await Self.nws(point.properties.forecastHourly.absoluteString)
        {
            let periods = forecast.properties.periods.filter { $0.startTime > .now.addingTimeInterval(-3600) }.prefix(12)
            hourly = periods.map {
                Hour(
                    date: $0.startTime, temperature: Self.temperature($0.temperature, $0.temperatureUnit),
                    symbol: Self.symbol(for: $0.shortForecast, daytime: $0.isDaytime),
                    precipitationChance: $0.probabilityOfPrecipitation?.value.map { $0 / 100 })
            }
            if let first = periods.first {
                current = Conditions(
                    temperature: Self.temperature(first.temperature, first.temperatureUnit),
                    symbol: Self.symbol(for: first.shortForecast, daytime: first.isDaytime),
                    summary: first.shortForecast)
            }
            source = .nws
        }
        if let active: Alerts = await Self.nws("https://api.weather.gov/alerts/active?point=\(lat),\(lon)") {
            alerts = active.features.map {
                Alert(
                    id: $0.id, title: $0.properties.event, severity: $0.properties.severity,
                    summary: $0.properties.headline ?? "", source: $0.properties.senderName ?? "National Weather Service",
                    ends: $0.properties.ends, detailsURL: URL(string: "https://alerts.weather.gov"))
            }
        }
    }

    private static func nws<T: Decodable>(_ address: String) async -> T? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        // NWS asks API clients to identify themselves; a generic app name is enough.
        request.setValue("Panoptes iOS app", forHTTPHeaderField: "User-Agent")
        request.setValue("application/geo+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(T.self, from: data)
    }

    private static func temperature(_ value: Double, _ unit: String) -> Measurement<UnitTemperature> {
        Measurement(value: value, unit: unit == "C" ? .celsius : .fahrenheit)
    }

    /// SF Symbol for an NWS short forecast like "Chance Light Rain".
    static func symbol(for forecast: String, daytime: Bool) -> String {
        let text = forecast.lowercased()
        if text.contains("thunder") { return "cloud.bolt.rain.fill" }
        if text.contains("snow") || text.contains("flurr") { return "cloud.snow.fill" }
        if text.contains("sleet") || text.contains("freezing") { return "cloud.sleet.fill" }
        if text.contains("rain") || text.contains("shower") || text.contains("drizzle") { return "cloud.rain.fill" }
        if text.contains("fog") || text.contains("haze") { return "cloud.fog.fill" }
        if text.contains("partly") || text.contains("mostly sunny") || text.contains("mostly clear") {
            return daytime ? "cloud.sun.fill" : "cloud.moon.fill"
        }
        if text.contains("cloudy") || text.contains("overcast") { return "cloud.fill" }
        if text.contains("wind") { return "wind" }
        return daytime ? "sun.max.fill" : "moon.stars.fill"
    }
}
