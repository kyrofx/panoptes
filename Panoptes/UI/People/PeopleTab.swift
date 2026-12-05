import CoreLocation
import SwiftUI

struct PeopleTab: View {
    @Binding var detent: PresentationDetent
    @Binding var pendingInviteCode: String?
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(LocationService.self) private var location
    @State private var sheet: SheetKind?
    @State private var fittedKey: String?

    enum SheetKind: Identifiable {
        case create
        case join(String?)
        case invite(String)
        case sendLocation(String)
        case meetingPoint(String)
        var id: String {
            switch self {
            case .create: "create"
            case .join: "join"
            case .invite(let id): "invite-\(id)"
            case .sendLocation(let id): "send-\(id)"
            case .meetingPoint(let id): "meet-\(id)"
            }
        }
    }

    var body: some View {
        @Bindable var map = map
        NavigationStack {
            Group {
                if let circles = model.circles {
                    content(circles)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(model.circles?.selectedCircle?.name ?? "People")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleMenu { circleMenu }
            .toolbar {
                if let circle = model.circles?.selectedCircle {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Invite", systemImage: "person.badge.plus") { sheet = .invite(circle.id) }
                    }
                }
            }
            .navigationDestination(item: $map.focusedMemberID) { id in
                MemberDetailView(memberID: id, detent: $detent)
            }
        }
        .sheet(item: $sheet) { kind in
            switch kind {
            case .create: NewCircleSheet()
            case .join(let code): JoinCircleSheet(initialCode: code ?? "")
            case .invite(let id): InviteSheet(circleID: id)
            case .sendLocation(let id):
                SendLocationSheet(recipient: .circle(id), recipientName: circleName(id))
            case .meetingPoint(let id):
                SendLocationSheet(recipient: .circle(id), recipientName: circleName(id), meetingPointOf: meetingPoints(id))
            }
        }
        .onChange(of: pendingInviteCode, initial: true) { _, code in
            if let code {
                sheet = .join(code)
                pendingInviteCode = nil
            }
        }
    }

    @ViewBuilder
    private func content(_ circles: CircleStore) -> some View {
        if circles.circles.isEmpty && !circles.isLoading {
            ContentUnavailableView {
                Label("No Circles Yet", systemImage: "person.3")
            } description: {
                Text("Create a circle and invite people, or join one with a code.")
            } actions: {
                Button("Create Circle") { sheet = .create }
                    .buttonStyle(.glassProminent)
                Button("Join with Code") { sheet = .join(nil) }
            }
        } else {
            List {
                if let error = circles.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let alerts = model.safety?.activeSOSAlerts, !alerts.isEmpty {
                    Section {
                        ForEach(alerts) { alert in
                            Button {
                                map.focusedMemberID = alert.userId
                            } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(circles.name(of: alert.userId)) needs help").font(.headline)
                                        Text("SOS · \(FreshnessText.label(for: alert.timestamp))").font(.subheadline)
                                    }
                                } icon: {
                                    IconTile(symbol: "sos", color: .red)
                                }
                                .foregroundStyle(.red)
                            }
                        }
                    }
                }
                Section {
                    MeRow(isSharing: circles.isSharingLocation && (circles.selectedCircle?.isSharing ?? false))
                    ForEach(circles.visibleMembers) { member in
                        Button {
                            map.focusedMemberID = member.id
                        } label: {
                            MemberRow(member: member, report: circles.locations[member.id], me: location.location)
                        }
                        .tint(.primary)
                    }
                } footer: {
                    if circles.visibleMembers.isEmpty, let circle = circles.selectedCircle {
                        Button("Invite people to \(circle.name)") { sheet = .invite(circle.id) }
                            .font(.footnote)
                    }
                }
                if let circle = circles.selectedCircle, !circles.visibleMembers.isEmpty {
                    Section {
                        Button {
                            sheet = .sendLocation(circle.id)
                        } label: {
                            Label {
                                Text("Send a Location")
                            } icon: {
                                IconTile(symbol: "mappin.and.ellipse", color: .orange)
                            }
                        }
                        Button {
                            sheet = .meetingPoint(circle.id)
                        } label: {
                            Label {
                                Text("Pick a Meeting Point")
                            } icon: {
                                IconTile(symbol: "point.3.connected.trianglepath.dotted", color: .purple)
                            }
                        }
                        HoldToTalkButton(recipient: .circle(circle.id), name: circle.name)
                            .listRowBackground(Color.clear)
                            .listRowInsets(.init(top: 8, leading: 0, bottom: 8, trailing: 0))
                    } footer: {
                        Text("Locations show on everyone's map in \(circle.name). Hold to talk sends your voice to everyone online.")
                    }
                    .tint(.primary)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .refreshable { await circles.refresh() }
            .onChange(of: circles.selectedCircleID) { fittedKey = nil }
            .onChange(of: fitKey(circles), initial: true) { _, key in
                // Refit when the circle changes or more members get a location, not on every move.
                guard key != fittedKey else { return }
                fittedKey = key
                fitMembers(circles)
            }
        }
    }

    @ViewBuilder
    private var circleMenu: some View {
        if let circles = model.circles {
            ForEach(circles.circles) { circle in
                Button {
                    circles.selectedCircleID = circle.id
                } label: {
                    if circle.id == circles.selectedCircle?.id {
                        Label(circle.name, systemImage: "checkmark")
                    } else {
                        Text(circle.name)
                    }
                }
            }
            Divider()
            Button("New Circle", systemImage: "plus") { sheet = .create }
            Button("Join with Code", systemImage: "number") { sheet = .join(nil) }
        }
    }

    private func circleName(_ id: String) -> String {
        model.circles?.circles.first { $0.id == id }?.name ?? "the circle"
    }

    /// Everyone in the circle with a location, plus me, for a midpoint suggestion.
    private func meetingPoints(_ id: String) -> [CLLocationCoordinate2D] {
        guard let circles = model.circles, let circle = circles.circles.first(where: { $0.id == id }) else { return [] }
        var points = circle.members.compactMap { circles.locations[$0.id]?.coordinate }
        if let me = location.location?.coordinate { points.append(me) }
        return points
    }

    private func fitKey(_ circles: CircleStore) -> String {
        let located = circles.visibleMembers.filter { circles.locations[$0.id] != nil }.count
        return "\(circles.selectedCircle?.id ?? "")-\(located)"
    }

    private func fitMembers(_ circles: CircleStore) {
        var coordinates = circles.visibleMembers.compactMap { circles.locations[$0.id]?.coordinate }
        if let me = location.location?.coordinate { coordinates.append(me) }
        map.fit(coordinates)
    }
}

private struct MeRow: View {
    let isSharing: Bool
    @Environment(AuthService.self) private var auth
    @Environment(DeviceMonitor.self) private var device

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: auth.user?.displayName ?? "Me", url: auth.user?.picture, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Me").font(.headline)
                HStack(spacing: 4) {
                    Image(systemName: isSharing ? "location.fill" : "location.slash.fill")
                    Text(isSharing ? "Sharing location" : "Not sharing")
                }
                .font(.subheadline)
                .foregroundStyle(isSharing ? Color.secondary : Color.orange)
            }
            Spacer()
            BatteryView(level: device.batteryLevel, state: device.batteryState)
        }
        .padding(.vertical, 2)
    }
}

struct MemberRow: View {
    let member: Member
    let report: LocationReport?
    let me: CLLocation?

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: member.name, url: member.avatarURL, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.name).font(.headline)
                if let report {
                    HStack(spacing: 4) {
                        Image(systemName: report.activity.symbol)
                        if let me {
                            Text(Format.distance(me.distance(from: report.clLocation)))
                            Text("·")
                        }
                        FreshnessText(date: report.timestamp)
                    }
                    .font(.subheadline)
                    .foregroundStyle(FreshnessText.isStale(report.timestamp) ? .orange : .secondary)
                } else {
                    Text(member.isSharing ? "Location unavailable" : "Not sharing")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let report {
                BatteryView(level: report.batteryLevel, state: report.batteryState)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
    }
}
