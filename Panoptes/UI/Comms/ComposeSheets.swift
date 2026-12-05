import MapKit
import SwiftUI

/// Send someone (or a whole circle) a location: where I am, a meeting point, or any place.
struct SendLocationSheet: View {
    let recipient: Recipient
    let recipientName: String
    /// When set, the sheet is a meeting-point picker and suggests the midpoint of these people.
    var meetingPointOf: [CLLocationCoordinate2D]?

    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location
    @Environment(\.dismiss) private var dismiss
    @State private var place: PickedPlace?
    @State private var message = ""
    @State private var camera: MapCameraPosition = .automatic
    @State private var isSending = false
    @State private var error: String?
    @State private var midpointSuggestions: [PickedPlace] = []

    private var isMeetingPoint: Bool { meetingPointOf != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Map(position: $camera, interactionModes: []) {
                        if let place {
                            Marker(place.name, systemImage: place.symbol, coordinate: place.coordinate).tint(.orange)
                        }
                    }
                    .frame(height: 170)
                    .listRowInsets(.init())

                    NavigationLink {
                        PlacePickerView(
                            title: isMeetingPoint ? "Meeting Point" : "Location",
                            includeMyLocation: true, suggestions: midpointSuggestions
                        ) { picked in
                            select(picked)
                        }
                    } label: {
                        LabeledContent(isMeetingPoint ? "Meet At" : "Location", value: place?.name ?? "Choose")
                    }
                    TextField(isMeetingPoint ? "Message, e.g. Dinner at 7?" : "Message (optional)", text: $message, axis: .vertical)
                        .lineLimit(1...3)
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("\(recipientName) sees it on their map for an hour.")
                    }
                }
            }
            .navigationTitle(isMeetingPoint ? "Meeting Point" : "Send Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending {
                        ProgressView()
                    } else {
                        Button("Send", systemImage: "paperplane.fill") { Task { await send() } }
                            .disabled(place == nil)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .opaqueSheetBackground()
        .task { await setDefault() }
    }

    private func select(_ picked: PickedPlace) {
        place = picked
        camera = .region(MKCoordinateRegion(center: picked.coordinate, latitudinalMeters: 700, longitudinalMeters: 700))
    }

    private func setDefault() async {
        guard place == nil else { return }
        if let points = meetingPointOf, !points.isEmpty {
            let mid = CLLocationCoordinate2D(
                latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                longitude: points.map(\.longitude).reduce(0, +) / Double(points.count)
            )
            let midpoint = PickedPlace(name: "Midpoint", coordinate: mid, symbol: "point.3.connected.trianglepath.dotted")
            select(midpoint)
            midpointSuggestions = [midpoint]
            // Nearby places to eat or study, near the middle of the group.
            let request = MKLocalPointsOfInterestRequest(center: mid, radius: 800)
            request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.cafe, .restaurant, .library, .park])
            if let items = try? await MKLocalSearch(request: request).start().mapItems {
                midpointSuggestions += items.prefix(5).map {
                    PickedPlace(name: $0.name ?? "Place", coordinate: $0.location.coordinate, symbol: "fork.knife")
                }
            }
        } else if let here = location.location {
            select(PickedPlace(name: "My Location", coordinate: here.coordinate, symbol: "location.fill"))
        }
    }

    private func send() async {
        guard let place, let comms = model.comms else { return }
        isSending = true
        defer { isSending = false }
        do {
            try await comms.ping(
                recipient, coordinate: place.coordinate,
                label: place.name == "My Location" ? nil : place.name, message: message)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Share a live arrival time. The app keeps it current until arrival.
struct ShareETASheet: View {
    let recipient: Recipient
    let recipientName: String
    var initialDestination: PickedPlace?

    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location
    @Environment(DeviceMonitor.self) private var device
    @Environment(\.dismiss) private var dismiss
    @State private var destination: PickedPlace?
    @State private var mode: TravelMode = .walking
    @State private var travelTime: TimeInterval?
    @State private var isEstimating = false
    @State private var isSharing = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if let current = model.comms?.myETA {
                    Section {
                        LabeledContent("Sharing", value: current.destinationName)
                        LabeledContent("Arrives", value: current.expectedArrival.formatted(date: .omitted, time: .shortened))
                        Button("Stop Sharing ETA", role: .destructive) {
                            Task { await model.comms?.endETA() }
                        }
                    } header: {
                        Text("Current")
                    } footer: {
                        Text("Sharing a new ETA replaces this one.")
                    }
                }

                Section {
                    NavigationLink {
                        PlacePickerView(title: "Destination", suggestions: initialDestination.map { [$0] } ?? []) { picked in
                            destination = picked
                        }
                    } label: {
                        LabeledContent("Destination", value: destination?.name ?? "Choose")
                    }
                    Picker("Travel By", selection: $mode) {
                        ForEach(TravelMode.allCases, id: \.self) { mode in
                            Label(mode.label, systemImage: mode.symbol).tag(mode)
                        }
                    }
                    LabeledContent("Arrives") {
                        if isEstimating {
                            ProgressView()
                        } else if let travelTime {
                            Text(
                                "\(Date.now.addingTimeInterval(travelTime).formatted(date: .omitted, time: .shortened)) · \(travelTime.travelTimeText)"
                            )
                        } else {
                            Text(destination == nil ? "–" : "Unavailable").foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("\(recipientName) sees your arrival time update as you go. Sharing stops when you arrive.")
                    }
                }
            }
            .navigationTitle("Share ETA")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSharing {
                        ProgressView()
                    } else {
                        Button("Share", systemImage: "checkmark") { Task { await share() } }
                            .disabled(destination == nil || travelTime == nil)
                    }
                }
            }
            .task(id: "\(destination?.id ?? "")|\(mode.rawValue)") { await estimate() }
        }
        .presentationDetents([.medium, .large])
        .opaqueSheetBackground()
        .onAppear {
            if destination == nil { destination = initialDestination }
            mode = TravelMode(activity: device.activity)
        }
    }

    private func estimate() async {
        guard let destination else {
            travelTime = nil
            return
        }
        isEstimating = true
        defer { isEstimating = false }
        travelTime = await CommsStore.travelTime(from: location.location, to: destination.coordinate, mode: mode)
    }

    private func share() async {
        guard let destination, let travelTime, let comms = model.comms else { return }
        isSharing = true
        defer { isSharing = false }
        do {
            try await comms.shareETA(
                to: recipient, destination: destination.coordinate, name: destination.name,
                mode: mode, expectedArrival: .now.addingTimeInterval(travelTime))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A brief glass capsule at the top of the screen confirming an action.
struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}
