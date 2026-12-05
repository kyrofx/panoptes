import MapKit
import SwiftUI

/// Time-limited links that show my live location on a web page, for people without the app.
struct TemporarySharesView: View {
    @Environment(AppModel.self) private var model
    @State private var duration: TimeInterval = 3600
    @State private var isCreating = false
    @State private var confirmRevoke: TemporaryShare?

    static let durations: [(String, TimeInterval)] = [
        ("15 Minutes", 900), ("1 Hour", 3600), ("8 Hours", 8 * 3600), ("Until Tomorrow", 24 * 3600),
    ]

    var body: some View {
        if let account = model.account {
            List {
                Section {
                    Picker("Duration", selection: $duration) {
                        ForEach(Self.durations, id: \.1) { Text($0.0).tag($0.1) }
                    }
                    Button {
                        Task {
                            isCreating = true
                            _ = await account.createShare(lasting: duration)
                            isCreating = false
                        }
                    } label: {
                        HStack {
                            Label("Create Link", systemImage: "link.badge.plus")
                            if isCreating {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isCreating)
                } footer: {
                    Text(
                        "Anyone with the link sees your live location in a browser until it expires or you stop it. Opens are listed in the Access Log."
                    )
                }

                if !account.shares.isEmpty {
                    Section("Active Links") {
                        ForEach(account.shares) { share in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(share.url.absoluteString)
                                    .font(.footnote.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                HStack {
                                    Text("Expires \(share.expiresAt.formatted(.relative(presentation: .named)))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    ShareLink(
                                        item: share.url,
                                        message: Text(
                                            "Follow my location until \(share.expiresAt.formatted(date: .omitted, time: .shortened))")
                                    ) {
                                        Image(systemName: "square.and.arrow.up")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            .swipeActions {
                                Button("Stop", role: .destructive) { confirmRevoke = share }
                            }
                        }
                    }
                }
                if let error = account.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Share Temporarily")
            .navigationBarTitleDisplayMode(.inline)
            .task { await account.loadShares() }
            .confirmationDialog(
                "Stop sharing with this link?",
                isPresented: Binding(
                    get: { confirmRevoke != nil }, set: { if !$0 { confirmRevoke = nil } }
                ), titleVisibility: .visible, presenting: confirmRevoke
            ) { share in
                Button("Stop Sharing", role: .destructive) { Task { await account.revoke(share) } }
            }
        }
    }
}

/// Who looked at my location, opened my links, or asked where I am.
struct AccessLogView: View {
    @Environment(AppModel.self) private var model

    /// "Today", "Yesterday", a weekday within the last week, otherwise the date.
    static func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return String(localized: "Today") }
        if calendar.isDateInYesterday(day) { return String(localized: "Yesterday") }
        if let days = calendar.dateComponents([.day], from: day, to: .now).day, days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        return day.formatted(.dateTime.month(.wide).day())
    }

    var body: some View {
        if let account = model.account {
            List {
                if account.accessLog.isEmpty && !account.isLoading {
                    ContentUnavailableView(
                        "No Activity", systemImage: "eye.slash",
                        description: Text("When someone views your location, it shows up here.")
                    )
                    .listRowBackground(Color.clear)
                }
                ForEach(groupedByDay(account.accessLog), id: \.0) { day, entries in
                    Section(Self.dayTitle(day)) {
                        ForEach(entries) { entry in
                            HStack(spacing: 12) {
                                if entry.viewerId == nil {
                                    IconTile(symbol: "link", color: .gray)
                                } else {
                                    AvatarView(name: entry.viewerName, size: 30)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.viewerName)
                                    Text(label(entry)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(entry.timestamp, format: .dateTime.hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Access Log")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await account.loadAccessLog() }
            .task { await account.loadAccessLog() }
            .overlay { if account.isLoading && account.accessLog.isEmpty { ProgressView() } }
        }
    }

    private func label(_ entry: AccessLogEntry) -> String {
        let circle = entry.circleId.flatMap { id in model.circles?.circles.first { $0.id == id }?.name }
        switch entry.kind {
        case .viewed: return circle.map { "Viewed your location in \($0)" } ?? "Viewed your location"
        case .linkOpened: return "Opened a temporary link"
        case .requested: return "Asked where you are"
        }
    }

    private func groupedByDay(_ entries: [AccessLogEntry]) -> [(Date, [AccessLogEntry])] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.timestamp) }
        return groups.keys.sorted(by: >).map { ($0, groups[$0] ?? []) }
    }
}

/// My other devices on this account, with Find.
struct DevicesView: View {
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @State private var found: String?

    var body: some View {
        if let account = model.account {
            List {
                Section {
                    LabeledContent {
                        Text("This iPhone")
                    } label: {
                        Label {
                            Text(UIDevice.current.name)
                        } icon: {
                            IconTile(symbol: "iphone", color: .blue)
                        }
                    }
                }
                Section {
                    if account.devices.isEmpty {
                        Text("Sign in to Panoptes on another iPhone or iPad with the same account to see it here.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(account.devices) { device in
                        VStack(alignment: .leading, spacing: 8) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name)
                                    if let seen = device.location?.timestamp ?? device.lastSeen {
                                        Text("\(device.model) · \(FreshnessText.label(for: seen))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } icon: {
                                IconTile(symbol: device.model.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone", color: .gray)
                            }
                            HStack {
                                Button("Play Sound", systemImage: "speaker.wave.2.fill") {
                                    Task {
                                        await account.find(device)
                                        if account.lastError == nil { found = device.id }
                                    }
                                }
                                if let location = device.location {
                                    Button("Show", systemImage: "map") { map.focus(location.coordinate, distance: 800) }
                                }
                                Spacer()
                                if found == device.id {
                                    Text("Sent").font(.caption).foregroundStyle(.green)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Other Devices")
                } footer: {
                    Text("Play Sound asks the device to alert and send its current location.")
                }
                if let error = account.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("My Devices")
            .navigationBarTitleDisplayMode(.inline)
            .task { await account.loadDevices() }
            .refreshable { await account.loadDevices() }
        }
    }
}
