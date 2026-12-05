import Charts
import MapKit
import SwiftData
import SwiftUI

/// Personal analytics, computed on this iPhone from location history.
struct InsightsView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(\.modelContext) private var context
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var period: InsightsPeriod = .month
    @State private var report: InsightsReport?
    @State private var isWorking = false
    @State private var confirmDeleteSamples = false

    private var store: InsightsStore { .shared }
    private var namer: PlaceNamer { .shared }
    private var refs: [PlaceRef] { places.map(PlaceRef.init) }

    private struct LoadKey: Equatable {
        var period: InsightsPeriod
        var generation: Int
    }

    var body: some View {
        List {
            Section {
                Picker("Period", selection: $period) {
                    ForEach(InsightsPeriod.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            if let report, !isWorking {
                if report.isEmpty {
                    ContentUnavailableView(
                        "No History", systemImage: "chart.bar.xaxis",
                        description: Text("Nothing was recorded in this period.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    distanceSection(report)
                    modesSection(report)
                    topPlacesSection(report)
                    heatmapSection(report)
                    citiesSection(report)
                    commuteSection(report)
                    transitSection(report)
                    if !report.flights.isEmpty { flightsSection(report) }
                }
            } else {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }

            #if DEBUG
            sampleHistorySection
            #endif
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Insights")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: LoadKey(period: period, generation: store.generation)) { await load() }
    }

    // MARK: Sections

    private func distanceSection(_ report: InsightsReport) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Total")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(Format.distance(report.totalDistance))
                    .font(.title2.weight(.semibold))
                Chart(report.buckets) { bucket in
                    BarMark(
                        x: .value("Date", bucket.start, unit: report.period.bucket),
                        y: .value("Distance", DistanceUnit.value(bucket.meters))
                    )
                    .foregroundStyle(Color.accentColor.gradient)
                    .cornerRadius(3)
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: report.period.bucket)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: axisFormat(report.period), centered: true)
                    }
                }
                .chartYAxisLabel(DistanceUnit.symbol)
                .frame(height: 150)
                .padding(.top, 8)
                .accessibilityLabel("Distance per \(bucketName(report.period))")
            }
            .padding(.vertical, 4)
            LabeledContent("Daily Average", value: Format.distance(report.totalDistance / Double(max(report.daysWithData, 1))))
            LabeledContent("Days Recorded", value: "\(report.daysWithData)")
        } header: {
            Text("Distance")
        } footer: {
            Text("Distance traveled per \(bucketName(report.period)), from trips between stays.")
        }
    }

    private func modesSection(_ report: InsightsReport) -> some View {
        Section("Getting Around") {
            if report.modes.isEmpty {
                Text("No trips in this period.").foregroundStyle(.secondary)
            } else {
                Chart(report.modes) { total in
                    SectorMark(angle: .value("Time", total.duration), innerRadius: .ratio(0.62), angularInset: 1.5)
                        .cornerRadius(3)
                        .foregroundStyle(total.mode.color)
                        .accessibilityLabel(total.mode.label)
                        .accessibilityValue(InsightsFormat.duration(total.duration))
                }
                .frame(height: 140)
                .padding(.vertical, 6)
                ForEach(report.modes) { total in
                    LabeledContent {
                        Text("\(InsightsFormat.duration(total.duration)) · \(Format.distance(total.distance))")
                    } label: {
                        Label {
                            Text(total.mode.label)
                        } icon: {
                            Image(systemName: total.mode.symbol).foregroundStyle(total.mode.color)
                        }
                    }
                }
            }
        }
    }

    private func topPlacesSection(_ report: InsightsReport) -> some View {
        Section("Top Places") {
            if report.topPlaces.isEmpty {
                Text("No visits in this period.").foregroundStyle(.secondary)
            }
            ForEach(report.topPlaces) { place in
                Button {
                    detent = .medium
                    map.focus(place.coordinate, distance: 900)
                } label: {
                    let label = namer.label(for: place.coordinate, places: refs)
                    HStack(spacing: 12) {
                        Image(systemName: label.symbol)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background((label.isSaved ? Color.accentColor : Color.purple).gradient, in: .circle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(label.name ?? "Unnamed Place").font(.headline).lineLimit(1)
                            Text(place.visits == 1 ? "1 visit" : "\(place.visits) visits")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(InsightsFormat.duration(place.time))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(.rect)
                }
                .tint(.primary)
            }
        }
    }

    private func heatmapSection(_ report: InsightsReport) -> some View {
        Section {
            Map(initialPosition: heatmapPosition(report)) {
                ForEach(report.heatCells) { cell in
                    MapPolygon(coordinates: cell.corners)
                        .foregroundStyle(Color.accentColor.opacity(0.12 + 0.6 * cell.intensity))
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
            .mapControlVisibility(.hidden)
            .frame(height: 260)
            .listRowInsets(EdgeInsets())
            .id(report.period)
        } header: {
            Text("Heatmap")
        } footer: {
            Text("Darker areas are where you were recorded most often.")
        }
    }

    private func citiesSection(_ report: InsightsReport) -> some View {
        Section("Cities") {
            let cities = cityRows(report)
            ForEach(cities, id: \.name) { city in
                LabeledContent(city.name) {
                    Text(city.visits == 1 ? "1 visit" : "\(city.visits) visits")
                }
            }
            if namer.isResolving {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Looking up places…").foregroundStyle(.secondary)
                }
            } else if cities.isEmpty {
                Text("No cities yet.").foregroundStyle(.secondary)
            }
        }
    }

    private func commuteSection(_ report: InsightsReport) -> some View {
        Section {
            if let commute = report.commute {
                let first = name(commute.first.coordinate)
                let second = name(commute.second.coordinate)
                LabeledContent("Between") {
                    Text("\(first) and \(second)").multilineTextAlignment(.trailing)
                }
                LabeledContent("Average", value: InsightsFormat.duration(commute.average))
                LabeledContent("Median", value: InsightsFormat.duration(commute.median))
                if let trend = commute.trend {
                    LabeledContent("Trend") {
                        if abs(trend) < 30 {
                            Text("Steady")
                        } else {
                            Text("\(InsightsFormat.duration(abs(trend))) \(trend < 0 ? "faster" : "slower")")
                                .foregroundStyle(trend < 0 ? .green : .orange)
                        }
                    }
                }
                Chart {
                    ForEach(commute.trips) { trip in
                        PointMark(x: .value("Date", trip.date, unit: .day), y: .value("Minutes", trip.duration / 60))
                            .foregroundStyle(by: .value("Direction", trip.outbound ? "To \(second)" : "To \(first)"))
                            .symbolSize(30)
                    }
                    RuleMark(y: .value("Average", commute.average / 60))
                        .foregroundStyle(.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                .chartYAxisLabel("min")
                .chartLegend(position: .bottom)
                .frame(height: 150)
                .padding(.vertical, 6)
            } else {
                Text("Shows up after a few weekday trips between your two most visited places.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Commute")
        } footer: {
            Text("Door to door on weekdays. Trend compares the second half of this period with the first.")
        }
    }

    private func transitSection(_ report: InsightsReport) -> some View {
        Section {
            if report.transit.trips > 0 {
                LabeledContent("Trips", value: "\(report.transit.trips)")
                LabeledContent("Time", value: InsightsFormat.duration(report.transit.duration))
                LabeledContent("Distance", value: Format.distance(report.transit.distance))
                LabeledContent("Share of Travel Time") {
                    Text(report.transit.share, format: .percent.precision(.fractionLength(0)))
                }
            } else {
                Text("No bus or train trips in this period.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Transit")
        } footer: {
            Text("Trips recognized as transit.")
        }
    }

    private func flightsSection(_ report: InsightsReport) -> some View {
        Section {
            ForEach(report.flights) { flight in
                Button {
                    detent = .medium
                    map.fit(flight.path)
                } label: {
                    TripRow(trip: flight, route: TimelineEntryRow.flightRoute(flight), showsDate: true)
                }
                .tint(.primary)
            }
            LabeledContent("Distance Flown", value: Format.distance(report.flights.reduce(0) { $0 + $1.distance }))
        } header: {
            Text("Flights")
        } footer: {
            Text("Detected from speed, altitude and long jumps in your history.")
        }
    }

    #if DEBUG
    private var sampleHistorySection: some View {
        Section {
            Button("Generate Sample History", systemImage: "wand.and.stars") {
                Task { await generateSampleHistory() }
            }
            .disabled(isWorking)
            Button("Delete Sample History", systemImage: "trash", role: .destructive) { confirmDeleteSamples = true }
                .disabled(isWorking)
                .confirmationDialog("Delete sample history?", isPresented: $confirmDeleteSamples, titleVisibility: .visible) {
                    Button("Delete Sample History", role: .destructive) { deleteSampleHistory() }
                } message: {
                    Text("Only generated samples are removed. Real history stays.")
                }
        } header: {
            Text("Debug")
        } footer: {
            Text("Adds 30 days of made-up history around Blacksburg, including a flight from Roanoke to Washington.")
        }
    }

    private func generateSampleHistory() async {
        isWorking = true
        defer { isWorking = false }
        try? await SampleHistory.generate(in: context)
        store.invalidate()
    }

    private func deleteSampleHistory() {
        try? SampleHistory.deleteAll(in: context)
        store.invalidate()
    }
    #endif

    // MARK: Loading

    private func load() async {
        let analysis = await store.load(model)
        guard !Task.isCancelled else { return }
        let report = await InsightsReport.make(analysis, period: period, now: .now)
        guard !Task.isCancelled else { return }
        self.report = report
        await resolveNames(report)
    }

    /// Looks up names for the places, cities and airports on screen, most important first.
    private func resolveNames(_ report: InsightsReport) async {
        let refs = refs
        var spots = report.topPlaces.map(\.coordinate)
        if let commute = report.commute { spots += [commute.first.coordinate, commute.second.coordinate] }
        spots = spots.filter { PlaceRef.match(refs, $0.latitude, $0.longitude, slack: 25) == nil }
        await namer.resolve(spots, limit: 10)
        await namer.resolve(report.cities.prefix(25).map(\.coordinate), limit: 25)
        for flight in report.flights.prefix(10) where !Task.isCancelled {
            _ = await namer.airport(near: flight.origin)
            _ = await namer.airport(near: flight.destination)
        }
    }

    // MARK: Helpers

    private func name(_ coordinate: CLLocationCoordinate2D) -> String {
        namer.label(for: coordinate, places: refs).name ?? "Unnamed Place"
    }

    private struct CityRow {
        var name: String
        var visits: Int
        var time: TimeInterval
    }

    /// Cities from the geocoded areas, merged by name.
    private func cityRows(_ report: InsightsReport) -> [CityRow] {
        var rows: [String: CityRow] = [:]
        for area in report.cities {
            guard let cached = namer.cached(near: area.coordinate),
                let city = cached.cityWithContext ?? cached.city
            else { continue }
            rows[city, default: CityRow(name: city, visits: 0, time: 0)].visits += area.visits
            rows[city]!.time += area.time
        }
        return rows.values.sorted { $0.time > $1.time }
    }

    private func heatmapPosition(_ report: InsightsReport) -> MapCameraPosition {
        let coordinates = report.heatFocus.isEmpty ? report.heatCells.flatMap(\.corners) : report.heatFocus
        guard !coordinates.isEmpty else { return .region(.blacksburg) }
        let rect = coordinates.reduce(MKMapRect.null) { rect, coordinate in
            rect.union(MKMapRect(origin: MKMapPoint(coordinate), size: MKMapSize(width: 1, height: 1)))
        }
        let padding = max(rect.width, rect.height) * 0.15 + 300
        return .rect(rect.insetBy(dx: -padding, dy: -padding))
    }

    private func axisFormat(_ period: InsightsPeriod) -> Date.FormatStyle {
        switch period {
        case .week: .dateTime.weekday(.narrow)
        case .month: .dateTime.month(.abbreviated).day()
        case .year: .dateTime.month(.narrow)
        case .all: .dateTime.year()
        }
    }

    private func bucketName(_ period: InsightsPeriod) -> String {
        switch period {
        case .week: "day"
        case .month: "week"
        case .year: "month"
        case .all: "year"
        }
    }
}
