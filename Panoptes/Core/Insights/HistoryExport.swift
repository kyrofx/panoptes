import CoreLocation
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

nonisolated enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case gpx, kml, csv, geojson

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gpx: "GPX"
        case .kml: "KML"
        case .csv: "CSV"
        case .geojson: "GeoJSON"
        }
    }

    var detail: String {
        switch self {
        case .gpx: "Maps, hiking and fitness apps"
        case .kml: "Google Earth"
        case .csv: "Spreadsheets"
        case .geojson: "GIS tools and web maps"
        }
    }

    // GPX and KML aren't declared by iOS, and this target can't declare types in its
    // Info.plist, so they use dynamic types that conform to XML.
    var contentType: UTType {
        switch self {
        case .gpx: UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml
        case .kml: UTType(filenameExtension: "kml", conformingTo: .xml) ?? .xml
        case .csv: .commaSeparatedText
        case .geojson: .geoJSON
        }
    }
}

/// A history export, written to a temporary file when the share sheet asks for it.
nonisolated struct HistoryExport: Transferable, Sendable {
    var format: ExportFormat
    var points: [HistoryPoint]
    var interval: DateInterval
    /// For naming visits in GPX and KML.
    var places: [PlaceRef] = []
    var names: [CachedPlaceName] = []

    var filename: String {
        let day = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        let start = interval.start.formatted(day)
        let end = interval.end.addingTimeInterval(-1).formatted(day)
        return "Panoptes History \(start == end ? start : "\(start) to \(end)").\(format.rawValue)"
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: ExportFormat.gpx.contentType) { SentTransferredFile(try await $0.writeFile()) }
            .exportingCondition { $0.format == .gpx }
        FileRepresentation(exportedContentType: ExportFormat.kml.contentType) { SentTransferredFile(try await $0.writeFile()) }
            .exportingCondition { $0.format == .kml }
        FileRepresentation(exportedContentType: ExportFormat.csv.contentType) { SentTransferredFile(try await $0.writeFile()) }
            .exportingCondition { $0.format == .csv }
        FileRepresentation(exportedContentType: ExportFormat.geojson.contentType) { SentTransferredFile(try await $0.writeFile()) }
            .exportingCondition { $0.format == .geojson }
    }

    /// Renders the file off the main actor into its own temporary folder.
    @concurrent func writeFile() async throws -> URL {
        let text = HistoryExporter.render(self)
        let folder = URL.temporaryDirectory.appending(path: "Export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: filename)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }
}

/// Standards-conformant writers: GPX 1.1, KML 2.2, RFC 4180 CSV and RFC 7946 GeoJSON.
/// Numbers use `String(format:)`, which ignores the user's locale (always a "." decimal).
nonisolated enum HistoryExporter {
    static func render(_ export: HistoryExport) -> String {
        switch export.format {
        case .gpx: gpx(export)
        case .kml: kml(export)
        case .csv: csv(export.points)
        case .geojson: geoJSON(export.points)
        }
    }

    // MARK: GPX 1.1

    static func gpx(_ export: HistoryExport) -> String {
        let points = export.points
        var out = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="KyroNET Panoptes" xmlns="http://www.topografix.com/GPX/1/1" \
            xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" \
            xsi:schemaLocation="http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd">
              <metadata>
                <name>\(xml(export.filename))</name>
                <time>\(time(.now))</time>

            """
        out.reserveCapacity(points.count * 110 + 1024)
        if let bounds = bounds(points) {
            out += String(
                format: "    <bounds minlat=\"%.7f\" minlon=\"%.7f\" maxlat=\"%.7f\" maxlon=\"%.7f\"/>\n",
                bounds.minLat, bounds.minLon, bounds.maxLat, bounds.maxLon)
        }
        out += "  </metadata>\n"
        // Visits as waypoints (wpt comes before trk in the schema).
        for stay in visits(points) {
            out += String(format: "  <wpt lat=\"%.7f\" lon=\"%.7f\">\n", stay.latitude, stay.longitude)
            out += "    <time>\(time(stay.start))</time>\n"
            out += "    <name>\(xml(name(for: stay, export)))</name>\n"
            out += "    <desc>\(xml(visitDescription(stay)))</desc>\n"
            out += "    <type>Visit</type>\n  </wpt>\n"
        }
        out += "  <trk>\n    <name>Panoptes History</name>\n"
        for segment in segments(points) {
            out += "    <trkseg>\n"
            for point in segment {
                out += String(format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\">", point.latitude, point.longitude)
                if let altitude = point.altitude { out += String(format: "<ele>%.1f</ele>", altitude) }
                out += "<time>\(time(point.timestamp))</time></trkpt>\n"
            }
            out += "    </trkseg>\n"
        }
        out += "  </trk>\n</gpx>\n"
        return out
    }

    // MARK: KML 2.2

    static func kml(_ export: HistoryExport) -> String {
        let points = export.points
        var out = """
            <?xml version="1.0" encoding="UTF-8"?>
            <kml xmlns="http://www.opengis.net/kml/2.2">
              <Document>
                <name>\(xml(export.filename))</name>
                <Style id="track"><LineStyle><color>ff0045ff</color><width>4</width></LineStyle></Style>
                <Style id="visit"><IconStyle><color>ff0045ff</color></IconStyle></Style>

            """
        out.reserveCapacity(points.count * 40 + 1024)
        let lines = segments(points).filter { $0.count >= 2 }
        if let first = points.first, let last = points.last, !lines.isEmpty {
            out += "    <Placemark>\n      <name>Track</name>\n"
            out += "      <TimeSpan><begin>\(time(first.timestamp))</begin><end>\(time(last.timestamp))</end></TimeSpan>\n"
            out += "      <styleUrl>#track</styleUrl>\n"
            if lines.count > 1 { out += "      <MultiGeometry>\n" }
            for line in lines {
                out += "      <LineString><tessellate>1</tessellate><altitudeMode>clampToGround</altitudeMode><coordinates>\n"
                for point in line {
                    out += String(format: "%.7f,%.7f,%.1f\n", point.longitude, point.latitude, point.altitude ?? 0)
                }
                out += "      </coordinates></LineString>\n"
            }
            if lines.count > 1 { out += "      </MultiGeometry>\n" }
            out += "    </Placemark>\n"
        }
        let stays = visits(points)
        if !stays.isEmpty {
            out += "    <Folder>\n      <name>Visits</name>\n"
            for stay in stays {
                out += "      <Placemark>\n"
                out += "        <name>\(xml(name(for: stay, export)))</name>\n"
                out += "        <description>\(xml(visitDescription(stay)))</description>\n"
                out += "        <TimeSpan><begin>\(time(stay.start))</begin><end>\(time(stay.end))</end></TimeSpan>\n"
                out += "        <styleUrl>#visit</styleUrl>\n"
                out += String(format: "        <Point><coordinates>%.7f,%.7f</coordinates></Point>\n", stay.longitude, stay.latitude)
                out += "      </Placemark>\n"
            }
            out += "    </Folder>\n"
        }
        out += "  </Document>\n</kml>\n"
        return out
    }

    // MARK: CSV (RFC 4180)

    static func csv(_ points: [HistoryPoint]) -> String {
        var out = "timestamp,latitude,longitude,altitude_m,horizontal_accuracy_m,speed_mps,course_deg,floor,activity,battery_level\r\n"
        out.reserveCapacity(points.count * 90 + 128)
        for p in points {
            let fields = [
                time(p.timestamp),
                String(format: "%.7f", p.latitude),
                String(format: "%.7f", p.longitude),
                p.altitude.map { String(format: "%.1f", $0) } ?? "",
                p.horizontalAccuracy >= 0 ? String(format: "%.1f", p.horizontalAccuracy) : "",
                p.speed.map { String(format: "%.2f", $0) } ?? "",
                p.course.map { String(format: "%.1f", $0) } ?? "",
                p.floor.map(String.init) ?? "",
                p.activity.rawValue,
                p.batteryLevel.map { String(format: "%.2f", $0) } ?? "",
            ]
            out += fields.joined(separator: ",")
            out += "\r\n"
        }
        return out
    }

    // MARK: GeoJSON (RFC 7946)

    /// One LineString feature for the route, then one Point feature per sample with its
    /// properties. Positions are [longitude, latitude].
    static func geoJSON(_ points: [HistoryPoint]) -> String {
        var features: [String] = []
        features.reserveCapacity(points.count + 1)
        if points.count >= 2, let first = points.first, let last = points.last {
            let coordinates = points.map { String(format: "[%.6f,%.6f]", $0.longitude, $0.latitude) }.joined(separator: ",")
            let times = points.map { "\"\(time($0.timestamp))\"" }.joined(separator: ",")
            features.append(
                """
                {"type":"Feature","geometry":{"type":"LineString","coordinates":[\(coordinates)]},\
                "properties":{"name":"Panoptes History","start":"\(time(first.timestamp))","end":"\(time(last.timestamp))",\
                "pointCount":\(points.count),"coordTimes":[\(times)]}}
                """)
        }
        for p in points {
            var geometry = String(format: "[%.6f,%.6f", p.longitude, p.latitude)
            if let altitude = p.altitude { geometry += String(format: ",%.1f", altitude) }
            geometry += "]"
            let properties = [
                "\"time\":\"\(time(p.timestamp))\"",
                "\"altitude\":\(json(p.altitude, "%.1f"))",
                "\"horizontalAccuracy\":\(json(p.horizontalAccuracy >= 0 ? p.horizontalAccuracy : nil, "%.1f"))",
                "\"speed\":\(json(p.speed, "%.2f"))",
                "\"course\":\(json(p.course, "%.1f"))",
                "\"floor\":\(p.floor.map(String.init) ?? "null")",
                "\"activity\":\"\(p.activity.rawValue)\"",
                "\"batteryLevel\":\(json(p.batteryLevel, "%.2f"))",
            ].joined(separator: ",")
            features.append(
                "{\"type\":\"Feature\",\"geometry\":{\"type\":\"Point\",\"coordinates\":\(geometry)},\"properties\":{\(properties)}}")
        }
        return "{\"type\":\"FeatureCollection\",\"features\":[\n" + features.joined(separator: ",\n") + "\n]}\n"
    }

    // MARK: Helpers

    private static let iso = Date.ISO8601FormatStyle()

    static func time(_ date: Date) -> String { iso.format(date) }

    static func json(_ value: Double?, _ format: String) -> String {
        guard let value, value.isFinite else { return "null" }
        return String(format: format, value)
    }

    static func xml(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(character)
            }
        }
        return out
    }

    /// Splits the track where recording stopped for more than two hours.
    static func segments(_ points: [HistoryPoint]) -> [ArraySlice<HistoryPoint>] {
        guard !points.isEmpty else { return [] }
        var result: [ArraySlice<HistoryPoint>] = []
        var start = 0
        for i in 1..<max(points.count, 1) where points[i].timestamp.timeIntervalSince(points[i - 1].timestamp) > 2 * 3600 {
            result.append(points[start..<i])
            start = i
        }
        result.append(points[start...])
        return result
    }

    static func bounds(_ points: [HistoryPoint]) -> (minLat: Double, minLon: Double, maxLat: Double, maxLon: Double)? {
        guard let first = points.first else { return nil }
        return points.reduce((first.latitude, first.longitude, first.latitude, first.longitude)) {
            (min($0.0, $1.latitude), min($0.1, $1.longitude), max($0.2, $1.latitude), max($0.3, $1.longitude))
        }
    }

    static func visits(_ points: [HistoryPoint]) -> [TimelineStay] {
        TimelineBuilder.build(points, now: .distantPast).compactMap(\.stay)
    }

    static func name(for stay: TimelineStay, _ export: HistoryExport) -> String {
        if let place = PlaceRef.match(export.places, stay.latitude, stay.longitude, slack: 25) { return place.name }
        let nearest = export.names
            .filter { Haversine.distance($0.coordinate, stay.coordinate) <= PlaceNamer.matchRadius }
            .min { Haversine.distance($0.coordinate, stay.coordinate) < Haversine.distance($1.coordinate, stay.coordinate) }
        return nearest?.name ?? "Visit"
    }

    static func visitDescription(_ stay: TimelineStay) -> String {
        let minutes = Int(stay.duration / 60)
        return minutes >= 60 ? "Stayed \(minutes / 60) h \(minutes % 60) min" : "Stayed \(minutes) min"
    }
}
