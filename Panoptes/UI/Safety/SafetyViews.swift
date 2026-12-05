import MapKit
import SwiftUI

/// "Check in by" timer: contacts are alerted if it runs out.
struct CheckInView: View {
    @Environment(AppModel.self) private var model
    @State private var minutes = 30
    @State private var isWorking = false

    static let choices = [15, 30, 60, 120, 240]

    var body: some View {
        if let safety = model.safety {
            List {
                if let checkIn = safety.checkIn {
                    Section {
                        VStack(spacing: 6) {
                            Text(timerInterval: Date.now...max(checkIn.deadline, .now), countsDown: true)
                                .font(.system(size: 48, weight: .bold, design: .rounded).monospacedDigit())
                            Text("Check in by \(checkIn.deadline.formatted(date: .omitted, time: .shortened))")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .listRowBackground(Color.clear)
                    }
                    Section {
                        Button("Check In Now", systemImage: "checkmark.circle.fill") {
                            Task { await safety.confirmCheckIn() }
                        }
                        Menu {
                            ForEach([15, 30, 60], id: \.self) { value in
                                Button("\(Self.label(value)) from Now") { Task { await safety.extendCheckIn(minutes: value) } }
                            }
                        } label: {
                            Label("Extend", systemImage: "clock.arrow.circlepath")
                        }
                    } footer: {
                        Text("If you don't check in, \(Self.recipientText(safety)) will be alerted with your last location.")
                    }
                } else {
                    Section {
                        Picker("Check In Within", selection: $minutes) {
                            ForEach(Self.choices, id: \.self) { Text(Self.label($0)).tag($0) }
                        }
                        Button {
                            Task {
                                isWorking = true
                                _ = await NotificationService.requestAuthorization()
                                await safety.startCheckIn(minutes: minutes)
                                isWorking = false
                            }
                        } label: {
                            HStack {
                                Label("Start Timer", systemImage: "timer")
                                if isWorking {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isWorking)
                    } footer: {
                        Text(
                            "You'll be reminded before it runs out. If you don't check in, \(Self.recipientText(safety)) will be alerted with your last location."
                        )
                    }
                }
                if let error = safety.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Check-In")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    static func label(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    static func recipientText(_ safety: SafetyStore) -> String {
        let count = safety.recipients.count
        return count == 1 ? "1 contact" : "\(count) contacts"
    }
}

/// Monitored trip: watchers are told about route changes, long stops, lateness and arrival.
struct SafeTripView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(DeviceMonitor.self) private var device
    @State private var destination: PickedPlace?
    @State private var mode: TravelMode = .walking
    @State private var isStarting = false
    @State private var confirmEnd = false

    var body: some View {
        if let safety = model.safety {
            List {
                if let trip = safety.trip {
                    Section {
                        LabeledContent("Destination", value: trip.destinationName)
                        LabeledContent("Expected", value: trip.expectedArrival.formatted(date: .omitted, time: .shortened))
                        LabeledContent("Status") {
                            Text(safety.tripStatus ?? "On track")
                                .foregroundStyle(safety.tripStatus == "On track" ? Color.green : Color.orange)
                        }
                        Button("Show on Map", systemImage: "map") {
                            detent = HomeView.collapsed
                            map.fit(safety.tripRoute.isEmpty ? [trip.destination] : safety.tripRoute)
                        }
                    } footer: {
                        Text("\(CheckInView.recipientText(safety)) can follow this trip.")
                    }
                    Section {
                        Button("I've Arrived", systemImage: "flag.checkered") { Task { await safety.endTrip(arrived: true) } }
                        Button("End Trip", role: .destructive) { confirmEnd = true }
                            .confirmationDialog("End this trip?", isPresented: $confirmEnd, titleVisibility: .visible) {
                                Button("End Trip", role: .destructive) { Task { await safety.endTrip() } }
                            } message: {
                                Text("Your watchers are told the trip ended before you arrived.")
                            }
                    }
                } else {
                    Section {
                        NavigationLink {
                            PlacePickerView(title: "Destination") { destination = $0 }
                        } label: {
                            LabeledContent("Destination", value: destination?.name ?? "Choose")
                        }
                        Picker("Travel By", selection: $mode) {
                            ForEach([TravelMode.walking, .driving, .cycling], id: \.self) { mode in
                                Label(mode.label, systemImage: mode.symbol).tag(mode)
                            }
                        }
                        Button {
                            guard let destination else { return }
                            Task {
                                isStarting = true
                                await safety.startTrip(to: destination, mode: mode)
                                isStarting = false
                            }
                        } label: {
                            HStack {
                                Label("Start Trip", systemImage: "figure.walk.motion")
                                if isStarting {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(destination == nil || isStarting)
                    } footer: {
                        Text(
                            "\(CheckInView.recipientText(safety)) \(safety.recipients.count == 1 ? "is" : "are") told when you start, if you leave the route, stop for 10 minutes or run late, and when you arrive."
                        )
                    }
                }
                if let error = safety.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Safe Trip")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { mode = TravelMode(activity: device.activity) == .transit ? .walking : TravelMode(activity: device.activity) }
        }
    }
}

/// Who gets alerts, emergency info, and which automatic alerts are on.
struct SafetySettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let safety = model.safety, let circles = model.circles {
            @Bindable var safety = safety
            List {
                Section {
                    ForEach(circles.everyone) { member in
                        Button {
                            toggle(member.id, in: safety, everyone: circles.everyone.map(\.id))
                        } label: {
                            HStack(spacing: 12) {
                                AvatarView(name: member.name, url: member.avatarURL, size: 32)
                                Text(member.name).foregroundStyle(Color.primary)
                                Spacer()
                                if safety.recipients.contains(member.id) {
                                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Panoptes Contacts")
                } footer: {
                    Text(
                        safety.contactIDs.isEmpty
                            ? "Everyone in your circles gets SOS, check-in, trip and battery alerts. Tap people to choose instead."
                            : "Only the people checked get SOS, check-in, trip and battery alerts.")
                }

                Section {
                    ForEach(safety.phoneContacts) { contact in
                        LabeledContent(contact.name, value: contact.number)
                    }
                    .onDelete { safety.phoneContacts.remove(atOffsets: $0) }
                    Button("Add Phone Contact", systemImage: "plus") {
                        ContactPicker.pickPhoneNumber { contact in
                            if !safety.phoneContacts.contains(contact) { safety.phoneContacts.append(contact) }
                        }
                    }
                } header: {
                    Text("Phone Contacts")
                } footer: {
                    Text("During an SOS, Messages opens with a text to these people, including your location. They don't need Panoptes.")
                }

                Section {
                    NavigationLink {
                        EmergencyInfoView()
                    } label: {
                        LabeledContent(
                            "Emergency Info",
                            value: safety.emergencyInfo.isEmpty ? "Not Set" : safety.emergencyInfo.fullName.nonEmpty ?? "Set")
                    }
                    Toggle("Include with SOS", isOn: $safety.shareEmergencyInfo)
                } footer: {
                    Text("Stored only on this iPhone, in the Keychain. Sent to your contacts only when you trigger an SOS.")
                }

                Section {
                    Toggle("Low Battery Alert", isOn: $safety.lowBatteryAlerts)
                    Toggle("Connection Lost Alert", isOn: $safety.connectivityAlerts)
                } header: {
                    Text("Automatic Alerts")
                } footer: {
                    Text("Tell your contacts when your battery drops to 10%, or when your phone stops reporting for a while.")
                }

                Section {
                    Toggle(isOn: $safety.crashDetection) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Crash Detection")
                            Text("Experimental").font(.caption).foregroundStyle(.orange)
                        }
                    }
                } footer: {
                    Text(
                        "While you're driving, a hard impact followed by a stop starts a 30-second countdown before your contacts are alerted. It can miss crashes and can trigger by mistake; it doesn't replace Crash Detection in iOS."
                    )
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Safety Settings")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func toggle(_ id: String, in safety: SafetyStore, everyone: [String]) {
        var chosen = safety.contactIDs.isEmpty ? everyone : safety.contactIDs
        if let index = chosen.firstIndex(of: id) { chosen.remove(at: index) } else { chosen.append(id) }
        // Everyone checked is the same as the default.
        safety.contactIDs = Set(chosen) == Set(everyone) ? [] : chosen
    }
}

struct EmergencyInfoView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let safety = model.safety {
            @Bindable var safety = safety
            Form {
                Section {
                    TextField("Full Name", text: $safety.emergencyInfo.fullName)
                        .textContentType(.name)
                    TextField("Date of Birth", text: $safety.emergencyInfo.dateOfBirth)
                    TextField("Blood Type", text: $safety.emergencyInfo.bloodType)
                }
                Section("Medical") {
                    TextField("Allergies", text: $safety.emergencyInfo.allergies, axis: .vertical)
                    TextField("Medications", text: $safety.emergencyInfo.medications, axis: .vertical)
                    TextField("Conditions", text: $safety.emergencyInfo.conditions, axis: .vertical)
                }
                Section {
                    TextField("Notes", text: $safety.emergencyInfo.notes, axis: .vertical)
                } footer: {
                    Text("For first responders, also fill in Medical ID in the Health app; it shows on the Lock Screen.")
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Emergency Info")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
