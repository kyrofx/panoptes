import CoreLocation
import SwiftData
import SwiftUI

/// Pick a day and a time range, see the route on the map, scrub or play it back, and read
/// it as a timeline of stays and trips.
struct HistoryView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Environment(MapCoordinator.self) private var map
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var day = Calendar.current.startOfDay(for: .now)
    @State private var from = Calendar.current.startOfDay(for: .now)
    @State private var to = Self.endOfDay(Calendar.current.startOfDay(for: .now))
    @State private var summary = HistoryRangeSummary.empty
    @State private var hasLoaded = false
    @State private var progress: Double = 1
    @State private var isPlaying = false

    private var samples: [HistoryPoint] { summary.points }

    var body: some View {
        List {
            Section {
                DatePicker("Day", selection: $day, in: ...Date.now, displayedComponents: .date)
                DatePicker("From", selection: $from, displayedComponents: .hourAndMinute)
                DatePicker("To", selection: $to, displayedComponents: .hourAndMinute)
            } footer: {
                if to < from { Text("Ends the next day.") }
            }

            if samples.isEmpty {
                if hasLoaded {
                    ContentUnavailableView(
                        "No History", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                        description: Text("Nothing was recorded in this time range.")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section("Playback") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(current.timestamp, format: .dateTime.hour().minute())
                                .font(.title2.weight(.semibold))
                                .monospacedDigit()
                            Spacer()
                            Label(current.activity.label, systemImage: current.activity.symbol)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $progress, in: 0...1)
                        HStack {
                            Text(samples.first!.timestamp, format: .dateTime.hour().minute())
                            Spacer()
                            Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill") {
                                if !isPlaying && progress >= 1 { progress = 0 }
                                isPlaying.toggle()
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.glass)
                            Spacer()
                            Text(samples.last!.timestamp, format: .dateTime.hour().minute())
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                if !summary.timeline.isEmpty {
                    Section("Timeline") {
                        let refs = places.map(PlaceRef.init)
                        ForEach(summary.timeline) { entry in
                            Button {
                                select(entry)
                            } label: {
                                TimelineEntryRow(entry: entry, places: refs)
                            }
                            .tint(.primary)
                        }
                    }
                }

                Section("Summary") {
                    LabeledContent("Distance", value: Format.distance(summary.distance))
                    LabeledContent("Points", value: "\(samples.count)")
                    ForEach(summary.activities) { item in
                        LabeledContent {
                            Text(item.share, format: .percent.precision(.fractionLength(0)))
                        } label: {
                            Label(item.activity.label, systemImage: item.activity.symbol)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: [rangeStart, rangeEnd]) { await load() }
        .task(id: isPlaying) {
            guard isPlaying else { return }
            while isPlaying && progress < 1 {
                try? await Task.sleep(for: .milliseconds(50))
                progress = min(1, progress + 0.004)
            }
            isPlaying = false
        }
        .onChange(of: day) {
            from = day
            to = Self.endOfDay(day)
        }
        .onChange(of: progress) { updateMarker() }
        .onAppear { detent = .medium }
        .onDisappear {
            map.playbackPath = []
            map.playbackMarker = nil
        }
    }

    // MARK: Range

    /// 11:59 PM (calendar math, so daylight-saving days are right).
    static func endOfDay(_ day: Date) -> Date {
        (Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)).addingTimeInterval(-60)
    }

    private var rangeStart: Date { Self.minute(from) }

    /// The "To" minute is included. A "To" earlier than "From" means the next day.
    private var rangeEnd: Date {
        let end = Self.minute(to).addingTimeInterval(60)
        return to < from ? (Calendar.current.date(byAdding: .day, value: 1, to: end) ?? end) : end
    }

    private static func minute(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }

    // MARK: Playback

    private var current: HistoryPoint {
        let index = Int((Double(samples.count - 1) * progress).rounded())
        return samples[min(max(index, 0), samples.count - 1)]
    }

    private func load() async {
        model.history.flush()
        let range = rangeStart..<rangeEnd
        // Pad the fetch so stays that cross the range's edges are measured whole.
        let padded = await HistoryLoader.points(
            in: context, from: range.lowerBound.addingTimeInterval(-12 * 3600),
            to: range.upperBound.addingTimeInterval(12 * 3600))
        guard !Task.isCancelled else { return }
        let result = await HistoryRangeSummary.make(padded, range: range, now: .now)
        guard !Task.isCancelled else { return }
        isPlaying = false
        summary = result
        hasLoaded = true
        progress = 1
        map.playbackPath = samples.map(\.coordinate)
        updateMarker()
        map.fit(map.playbackPath)
        await resolveNames()
    }

    /// Names stays outside saved places, and the airports at each end of a flight.
    private func resolveNames() async {
        let refs = places.map(PlaceRef.init)
        let unnamed = summary.timeline.compactMap(\.stay)
            .filter { PlaceRef.match(refs, $0.latitude, $0.longitude, slack: 25) == nil }
            .map(\.coordinate)
        await PlaceNamer.shared.resolve(unnamed, limit: 30)
        for trip in summary.timeline.compactMap(\.trip) where trip.isFlight && !Task.isCancelled {
            _ = await PlaceNamer.shared.airport(near: trip.origin)
            _ = await PlaceNamer.shared.airport(near: trip.destination)
        }
    }

    /// Shows a timeline entry on the map and moves playback to its start.
    private func select(_ entry: TimelineEntry) {
        isPlaying = false
        switch entry {
        case .stay(let stay): map.focus(stay.coordinate, distance: 900)
        case .trip(let trip): map.fit(trip.path)
        }
        if samples.count > 1, let index = samples.firstIndex(where: { $0.timestamp >= entry.start }) {
            progress = Double(index) / Double(samples.count - 1)
        }
    }

    private func updateMarker() {
        map.playbackMarker = samples.isEmpty ? nil : current.coordinate
    }
}
