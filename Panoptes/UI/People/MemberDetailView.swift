import MapKit
import SwiftUI

struct MemberDetailView: View {
    let memberID: String
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(LocationService.self) private var location
    @State private var address: String?
    @State private var walkingTime: TimeInterval?
    @State private var drivingTime: TimeInterval?
    @State private var compose: Compose?

    enum Compose: String, Identifiable {
        case sendLocation, shareETA, findNearby
        var id: String { rawValue }
    }

    var body: some View {
        if let circles = model.circles, let member = circles.member(id: memberID) {
            let report = circles.locations[memberID]
            List {
                Section {
                    header(member, report)
                        .listRowBackground(Color.clear)
                        .listRowInsets(.init())
                }

                Section {
                    actions(member, report)
                        .listRowBackground(Color.clear)
                        .listRowInsets(.init())
                        .listRowSeparator(.hidden)
                    HoldToTalkButton(recipient: .user(memberID), name: member.name)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(.init(top: 10, leading: 0, bottom: 0, trailing: 0))
                }

                if let eta = model.comms?.eta(from: memberID) {
                    Section("On the Way") {
                        LabeledContent {
                            Text(eta.expectedArrival, format: .dateTime.hour().minute())
                        } label: {
                            Label {
                                Text(eta.destinationName)
                            } icon: {
                                IconTile(symbol: eta.mode.symbol, color: .orange)
                            }
                        }
                        Button("Show Destination", systemImage: "flag.fill") {
                            detent = HomeView.collapsed
                            map.fit([eta.coordinate] + (report.map { [$0.coordinate] } ?? []))
                        }
                    }
                }

                if let report {
                    Section("Location") {
                        if let address {
                            LabeledContent("Near", value: address)
                        }
                        if let me = location.location {
                            let distance = me.distance(from: report.clLocation)
                            LabeledContent("Distance") {
                                HStack(spacing: 6) {
                                    Image(systemName: "location.north.fill")
                                        .rotationEffect(.degrees(me.coordinate.bearing(to: report.coordinate)))
                                        .foregroundStyle(.tint)
                                    Text("\(Format.distance(distance)) \(Format.compass(me.coordinate.bearing(to: report.coordinate)))")
                                }
                            }
                        }
                        if let me = location.location, me.distance(from: report.clLocation) < 2000 {
                            Button("Find Nearby", systemImage: "dot.radiowaves.left.and.right") { compose = .findNearby }
                        }
                        if let walk = walkingTime {
                            LabeledContent("Walking", value: walk.travelTimeText)
                        }
                        if let drive = drivingTime {
                            LabeledContent("Driving", value: drive.travelTimeText)
                        }
                        LabeledContent(
                            "Accuracy",
                            value: report.horizontalAccuracy >= 0
                                ? "±\(Format.distance(report.horizontalAccuracy)) · \(LocationFixStyle(report).label)"
                                : LocationFixStyle(report).label)
                        if let altitude = report.altitude {
                            LabeledContent("Elevation", value: Format.elevation(altitude))
                        }
                        if let floor = report.floor {
                            LabeledContent("Floor", value: "\(floor)")
                        }
                    }
                    Section("Movement") {
                        LabeledContent("Activity") {
                            HStack(spacing: 6) {
                                Image(systemName: report.activity.symbol)
                                Text(report.activity.label)
                            }
                        }
                        if let speed = report.speed, speed > 0.3 {
                            LabeledContent("Speed", value: Format.speed(speed))
                        }
                        if let course = report.course, (report.speed ?? 0) > 0.3 {
                            LabeledContent("Heading", value: "\(Int(course))° \(Format.compass(course))")
                        }
                    }
                    Section("Device") {
                        LabeledContent("Battery") {
                            HStack {
                                if report.batteryState == .charging { Text("Charging") }
                                BatteryView(level: report.batteryLevel, state: report.batteryState)
                            }
                        }
                        LabeledContent("Device", value: report.deviceName)
                        LabeledContent("Last Updated") {
                            Text(report.timestamp, format: .dateTime.hour().minute().second())
                        }
                    }
                }

                // Route Options and Catch the Same Bus (UI/Transit/CatchBusView.swift).
                MemberTransitSection(memberID: memberID)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle(member.name)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: report?.coordinate.latitude) {
                guard let report else { return }
                map.focus(report.coordinate)
                await loadAddress(report)
            }
            .task(id: memberID) {
                guard let report else { return }
                await loadTravelTimes(to: report)
            }
            .onDisappear {
                if map.focusedMemberID == memberID { map.focusedMemberID = nil }
            }
            .sheet(item: $compose) { kind in
                switch kind {
                case .sendLocation:
                    SendLocationSheet(recipient: .user(memberID), recipientName: member.name)
                case .findNearby:
                    FindNearbyView(memberID: memberID, name: member.name)
                case .shareETA:
                    ShareETASheet(
                        recipient: .user(memberID), recipientName: member.name,
                        initialDestination: report.map { PickedPlace(name: member.name, coordinate: $0.coordinate, symbol: "person.fill") })
                }
            }
            .onChange(of: model.comms?.composeETAFor, initial: true) { _, id in
                if id == memberID {
                    compose = .shareETA
                    model.comms?.composeETAFor = nil
                }
            }
        } else {
            ContentUnavailableView("Not Found", systemImage: "person.slash")
        }
    }

    private func header(_ member: Member, _ report: LocationReport?) -> some View {
        VStack(spacing: 8) {
            AvatarView(name: member.name, url: member.avatarURL, size: 72)
            Text(member.name).font(.title2.bold())
            if let report {
                HStack(spacing: 4) {
                    Circle()
                        .fill(FreshnessText.isStale(report.timestamp) ? .orange : .green)
                        .frame(width: 8, height: 8)
                    FreshnessText(date: report.timestamp)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            } else {
                Text("No location yet").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private func actions(_ member: Member, _ report: LocationReport?) -> some View {
        HStack(spacing: 8) {
            ActionButton(title: "Directions", symbol: "arrow.triangle.turn.up.right.diamond.fill") {
                guard let report else { return }
                let item = MKMapItem(location: report.clLocation, address: nil)
                item.name = member.name
                item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDefault])
            }
            .disabled(report == nil)
            ActionButton(title: "Send", symbol: "mappin.and.ellipse") { compose = .sendLocation }
            Menu {
                Button("Where Are You?", systemImage: "location.magnifyingglass") {
                    Task { await model.comms?.ask(.location, memberID) }
                }
                Button("When Will You Arrive?", systemImage: "clock") {
                    Task { await model.comms?.ask(.eta, memberID) }
                }
            } label: {
                ActionLabel(title: "Ask", symbol: "questionmark.bubble.fill")
            }
            .buttonStyle(SquircleActionStyle())
            ActionButton(title: "My ETA", symbol: "clock.badge.checkmark.fill") { compose = .shareETA }
        }
    }

    private func loadAddress(_ report: LocationReport) async {
        guard let request = MKReverseGeocodingRequest(location: report.clLocation),
            let item = try? await request.mapItems.first
        else { return }
        address = item.address?.shortAddress ?? item.name
    }

    private func loadTravelTimes(to report: LocationReport) async {
        guard location.location != nil else { return }
        for type in [MKDirectionsTransportType.walking, .automobile] {
            let request = MKDirections.Request()
            request.source = .forCurrentLocation()
            request.destination = MKMapItem(location: report.clLocation, address: nil)
            request.transportType = type
            if let eta = try? await MKDirections(request: request).calculateETA() {
                if type == .walking { walkingTime = eta.expectedTravelTime } else { drivingTime = eta.expectedTravelTime }
            }
        }
    }
}

struct ActionButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ActionLabel(title: title, symbol: symbol)
        }
        .buttonStyle(SquircleActionStyle())
    }
}

/// Contacts-style action tile: a continuous-corner rounded rectangle with a tinted symbol and label.
/// A custom style also keeps several buttons in one List row from firing together.
struct SquircleActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        configuration.label
            .foregroundStyle(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .background(.fill.tertiary, in: shape)
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct ActionLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 20, weight: .medium)).frame(height: 24)
            Text(title).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 11)
    }
}
