import SwiftData
import SwiftUI

/// Export history for a date range as GPX, KML, CSV or GeoJSON through the share sheet.
struct ExportHistoryView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var start = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: .now))!
    @State private var end = Calendar.current.startOfDay(for: .now)
    @State private var format: ExportFormat = .gpx
    @State private var points: [HistoryPoint] = []
    @State private var isLoading = true

    var body: some View {
        List {
            Section("Dates") {
                DatePicker("From", selection: $start, in: ...end, displayedComponents: .date)
                DatePicker("To", selection: $end, in: start...Date.now, displayedComponents: .date)
            }

            Section("Format") {
                Picker("Format", selection: $format) {
                    ForEach(ExportFormat.allCases) { format in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(format.label)
                            Text(format.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .tag(format)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Section {
                LabeledContent("Points") {
                    if isLoading {
                        ProgressView()
                    } else {
                        Text(points.count, format: .number)
                    }
                }
                ShareLink(item: export, preview: SharePreview(export.filename, image: Image(systemName: "doc.text"))) {
                    Label("Export \(format.label)", systemImage: "square.and.arrow.up")
                }
                .disabled(isLoading || points.isEmpty)
            } footer: {
                Text("The file is made on this iPhone and only goes where you send it. Nothing is sent to the Panoptes server.")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Export History")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: [start, end]) { await load() }
    }

    private var interval: DateInterval {
        let calendar = Calendar.current
        let from = calendar.startOfDay(for: start)
        let to = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end))!
        return DateInterval(start: from, end: max(to, from))
    }

    private var export: HistoryExport {
        HistoryExport(
            format: format, points: points, interval: interval,
            places: places.map(PlaceRef.init), names: PlaceNamer.shared.names)
    }

    private func load() async {
        isLoading = true
        model.history.flush()
        let interval = interval
        let loaded = await HistoryLoader.points(in: ModelContext(model.container), from: interval.start, to: interval.end)
        guard !Task.isCancelled else { return }
        points = loaded
        isLoading = false
    }
}
