import MapKit
import SwiftUI

/// The radar image laid over the whole map. The map can't rotate or tilt while radar is
/// on, so the image lines up with the visible rect; it hides while the map moves.
struct RadarOverlay: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let radar = model.weather.radar, model.weather.showsRadar {
            Image(uiImage: radar.image)
                .resizable()
                .interpolation(.high)
                .opacity(model.weather.isMapMoving ? 0 : 0.55)
                .animation(.easeOut(duration: 0.2), value: model.weather.isMapMoving)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Current temperature under the map buttons; opens the weather sheet.
struct WeatherChip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let current = model.weather.current {
            Button {
                model.weather.isShowingDetails = true
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: current.symbol)
                        .symbolRenderingMode(.multicolor)
                        .font(.system(size: 17))
                    Text(
                        current.temperature.formatted(
                            .measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0))))
                    )
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    if !model.weather.alerts.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(width: 44)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityLabel("Weather, \(current.temperature.formatted()), \(current.summary)")
        }
    }
}

struct WeatherView: View {
    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        @Bindable var weather = model.weather
        NavigationStack {
            List {
                if let current = weather.current {
                    Section {
                        HStack(spacing: 16) {
                            Image(systemName: current.symbol)
                                .symbolRenderingMode(.multicolor)
                                .font(.system(size: 44))
                            VStack(alignment: .leading) {
                                Text(
                                    current.temperature.formatted(
                                        .measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0))))
                                )
                                .font(.system(size: 40, weight: .semibold, design: .rounded))
                                Text(current.summary).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !weather.alerts.isEmpty {
                    Section("Alerts") {
                        ForEach(weather.alerts) { alert in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(alert.title, systemImage: "exclamationmark.triangle.fill")
                                    .font(.headline)
                                    .foregroundStyle(.orange)
                                if !alert.summary.isEmpty { Text(alert.summary).font(.subheadline) }
                                HStack {
                                    Text(alert.source)
                                    if let ends = alert.ends { Text("· until \(ends.formatted(date: .omitted, time: .shortened))") }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                if let url = alert.detailsURL {
                                    Link("Details", destination: url).font(.caption)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if !weather.hourly.isEmpty {
                    Section("Next 12 Hours") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 18) {
                                ForEach(weather.hourly) { hour in
                                    VStack(spacing: 6) {
                                        Text(hour.date, format: .dateTime.hour())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Image(systemName: hour.symbol)
                                            .symbolRenderingMode(.multicolor)
                                            .frame(height: 22)
                                        if let chance = hour.precipitationChance, chance >= 0.2 {
                                            Text(chance, format: .percent.precision(.fractionLength(0)))
                                                .font(.caption2)
                                                .foregroundStyle(.cyan)
                                        }
                                        Text(
                                            hour.temperature.formatted(
                                                .measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0))))
                                        )
                                        .font(.subheadline.weight(.medium))
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section {
                    Toggle(isOn: $weather.showsRadar) {
                        Label {
                            Text("Radar on Map")
                        } icon: {
                            IconTile(symbol: "cloud.rain.fill", color: .cyan)
                        }
                    }
                    if weather.showsRadar, let valid = weather.radarValidAt {
                        LabeledContent("Radar Time", value: valid.formatted(date: .omitted, time: .shortened))
                    }
                } footer: {
                    Text("Radar: NOAA NEXRAD via the Iowa Environmental Mesonet. The map stays flat and north-up while radar is on.")
                }

                Section {
                    attribution
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Weather")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .refreshable { await weather.refresh(at: location.location, force: true) }
            .overlay {
                if weather.current == nil && weather.alerts.isEmpty {
                    ContentUnavailableView(
                        "Weather Unavailable", systemImage: "cloud.slash",
                        description: Text("Couldn't load the weather. Pull to try again."))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .opaqueSheetBackground()
    }

    /// Apple requires its Weather mark and a legal link; NWS data is credited by name.
    @ViewBuilder
    private var attribution: some View {
        switch model.weather.source {
        case .apple:
            if let marks = model.weather.appleAttribution {
                VStack(alignment: .leading, spacing: 6) {
                    AsyncImage(url: colorScheme == .dark ? marks.dark : marks.light) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        Text(" Weather").font(.footnote.weight(.semibold))
                    }
                    .frame(height: 14)
                    Link("Other data sources", destination: marks.legal).font(.caption)
                }
            }
        case .nws:
            Text("Forecast and alerts: National Weather Service (NOAA).")
                .font(.caption)
                .foregroundStyle(.secondary)
        case nil:
            EmptyView()
        }
    }
}
