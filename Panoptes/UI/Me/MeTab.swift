import CoreLocation
import SwiftData
import SwiftUI

struct MeTab: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(AuthService.self) private var auth
    @Environment(LocationService.self) private var location
    @Environment(DeviceMonitor.self) private var device
    @Environment(MapCoordinator.self) private var map
    @Environment(\.openURL) private var openURL
    @State private var confirmSignOut = false
    @State private var confirmDeleteHistory = false
    @State private var showSOS = false

    var body: some View {
        @Bindable var model = model
        @Bindable var map = map
        @Bindable var weather = model.weather
        @Bindable var campus = model.campus
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        ProfileEditView()
                    } label: {
                        HStack(spacing: 14) {
                            AvatarView(name: auth.user?.displayName ?? "Me", url: auth.user?.picture, size: 56)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(auth.user?.displayName ?? "Me").font(.title3.bold())
                                    .foregroundStyle(Color.primary)
                                Text(auth.isDemo ? "Demo mode" : (auth.user?.email ?? auth.user?.preferredUsername ?? "Aegis account"))
                                    .font(.subheadline)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let safety = model.safety {
                    Section("Safety") {
                        Button {
                            showSOS = true
                        } label: {
                            LabeledContent {
                                if safety.isSOSActive { Text("Active").foregroundStyle(.red).fontWeight(.semibold) }
                            } label: {
                                Label {
                                    Text("Emergency SOS").foregroundStyle(Color.primary)
                                } icon: {
                                    IconTile(symbol: "sos", color: .red)
                                }
                            }
                        }
                        NavigationLink {
                            CheckInView()
                        } label: {
                            LabeledContent {
                                if let checkIn = safety.checkIn {
                                    Text("Due \(checkIn.deadline.formatted(date: .omitted, time: .shortened))")
                                }
                            } label: {
                                Label {
                                    Text("Check-In")
                                } icon: {
                                    IconTile(symbol: "timer", color: .orange)
                                }
                            }
                        }
                        NavigationLink {
                            SafeTripView(detent: $detent)
                        } label: {
                            LabeledContent {
                                if let trip = safety.trip { Text(trip.destinationName) }
                            } label: {
                                Label {
                                    Text("Safe Trip")
                                } icon: {
                                    IconTile(symbol: "figure.walk.motion", color: .green)
                                }
                            }
                        }
                        NavigationLink {
                            SafetySettingsView()
                        } label: {
                            Label {
                                Text("Safety Settings")
                            } icon: {
                                IconTile(symbol: "cross.case.fill", color: .pink)
                            }
                        }
                    }
                }

                Section {
                    if let circles = model.circles {
                        @Bindable var circles = circles
                        Toggle(isOn: $circles.isSharingLocation) {
                            Label {
                                Text("Share My Location")
                            } icon: {
                                IconTile(symbol: "location.fill", color: .blue)
                            }
                        }
                        NavigationLink {
                            CirclesSettingsView()
                        } label: {
                            LabeledContent {
                                Text("\(circles.circles.count)")
                            } label: {
                                Label {
                                    Text("Circles")
                                } icon: {
                                    IconTile(symbol: "person.3.fill", color: .indigo)
                                }
                            }
                        }
                        NavigationLink {
                            TemporarySharesView()
                        } label: {
                            Label {
                                Text("Share Temporarily")
                            } icon: {
                                IconTile(symbol: "link", color: .teal)
                            }
                        }
                        NavigationLink {
                            AccessLogView()
                        } label: {
                            Label {
                                Text("Access Log")
                            } icon: {
                                IconTile(symbol: "eye.fill", color: .gray)
                            }
                        }
                        NavigationLink {
                            EncryptionView()
                        } label: {
                            Label {
                                Text("Encryption")
                            } icon: {
                                IconTile(symbol: "lock.shield.fill", color: .green)
                            }
                        }
                        .badge(model.crypto?.keyChanges.isEmpty == false ? Text("New") : nil)
                    }
                } header: {
                    Text("Sharing")
                } footer: {
                    Text("Turning sharing off stops sending your location to every circle.")
                }

                Section("This iPhone") {
                    NavigationLink {
                        DevicesView()
                    } label: {
                        Label {
                            Text("My Devices")
                        } icon: {
                            IconTile(symbol: "macbook.and.iphone", color: .blue)
                        }
                    }
                    LabeledContent {
                        Text(locationAccessLabel)
                            .foregroundStyle(location.hasAlways ? Color.secondary : Color.orange)
                    } label: {
                        Label {
                            Text("Location Access")
                        } icon: {
                            IconTile(symbol: "location.circle.fill", color: .green)
                        }
                    }
                    if !location.hasAlways {
                        Button("Change in Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                    if !location.isPreciseLocation {
                        Label("Precise Location is off", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    LabeledContent {
                        HStack(spacing: 6) {
                            Image(systemName: device.activity.symbol)
                            Text(device.activity.label)
                        }
                    } label: {
                        Label {
                            Text("Activity")
                        } icon: {
                            IconTile(symbol: "figure.walk", color: .orange)
                        }
                    }
                    LabeledContent {
                        if device.batteryLevel == nil {
                            Text("Unavailable")
                        } else {
                            BatteryView(level: device.batteryLevel, state: device.batteryState)
                        }
                    } label: {
                        Label {
                            Text("Battery")
                        } icon: {
                            IconTile(symbol: "battery.75percent", color: .green)
                        }
                    }
                    if let fix = location.location {
                        LabeledContent {
                            Text("±\(Format.distance(fix.horizontalAccuracy)) · \(FreshnessText.label(for: fix.timestamp))")
                        } label: {
                            Label {
                                Text("GPS")
                            } icon: {
                                IconTile(symbol: "dot.radiowaves.up.forward", color: .teal)
                            }
                        }
                    }
                }

                Section {
                    NavigationLink {
                        HistoryView(detent: $detent)
                    } label: {
                        Label {
                            Text("Location History")
                        } icon: {
                            IconTile(symbol: "clock.arrow.circlepath", color: .purple)
                        }
                    }
                    NavigationLink {
                        InsightsView(detent: $detent)
                    } label: {
                        Label {
                            Text("Insights")
                        } icon: {
                            IconTile(symbol: "chart.bar.fill", color: .pink)
                        }
                    }
                    NavigationLink {
                        SearchHistoryView(detent: $detent)
                    } label: {
                        Label {
                            Text("Search History")
                        } icon: {
                            IconTile(symbol: "magnifyingglass", color: .gray)
                        }
                    }
                    NavigationLink {
                        ExportHistoryView()
                    } label: {
                        Label {
                            Text("Export")
                        } icon: {
                            IconTile(symbol: "square.and.arrow.up", color: .blue)
                        }
                    }
                    Toggle(isOn: $model.isHistoryEnabled) {
                        Label {
                            Text("Save History")
                        } icon: {
                            IconTile(symbol: "record.circle", color: .red)
                        }
                    }
                    LabeledContent {
                        Text(PanoptesStore.isCloudSyncAvailable ? "On" : "Off")
                    } label: {
                        Label {
                            Text("iCloud Sync")
                        } icon: {
                            IconTile(symbol: "icloud.fill", color: .cyan)
                        }
                    }
                    // Dialogs attach to their buttons so the popover points at what was tapped.
                    Button("Delete All History", role: .destructive) { confirmDeleteHistory = true }
                        .confirmationDialog("Delete all location history?", isPresented: $confirmDeleteHistory, titleVisibility: .visible) {
                            Button("Delete History", role: .destructive) {
                                try? model.history.deleteAll()
                                // Cached analysis, place names and hidden suggestions describe it too.
                                InsightsStore.shared.forgetHistory()
                            }
                        } message: {
                            Text("This removes it from this iPhone and iCloud. It can't be undone.")
                        }
                } header: {
                    Text("History")
                } footer: {
                    Text("History is stored on this iPhone and in your private iCloud. It is never sent to the Panoptes server.")
                }

                Section("Map") {
                    Toggle(isOn: $map.showsTraffic) {
                        Label {
                            Text("Traffic")
                        } icon: {
                            IconTile(symbol: "car.rear.road.lane", color: .red)
                        }
                    }
                    Toggle(isOn: $map.showsBusesAlways) {
                        Label {
                            Text("Always Show Buses")
                        } icon: {
                            IconTile(symbol: "bus.fill", color: .orange)
                        }
                    }
                    Toggle(isOn: $weather.showsRadar) {
                        Label {
                            Text("Weather Radar")
                        } icon: {
                            IconTile(symbol: "cloud.rain.fill", color: .cyan)
                        }
                    }
                    Toggle(isOn: $campus.showsParking) {
                        Label {
                            Text("Parking Lots")
                        } icon: {
                            IconTile(symbol: "parkingsign", color: .blue)
                        }
                    }
                }

                Section {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
                    Button(auth.isDemo ? "Exit Demo" : "Sign Out", role: .destructive) { confirmSignOut = true }
                        .confirmationDialog(
                            auth.isDemo ? "Exit the demo?" : "Sign out of Panoptes?",
                            isPresented: $confirmSignOut, titleVisibility: .visible
                        ) {
                            Button(auth.isDemo ? "Exit Demo" : "Sign Out", role: .destructive) { Task { await model.signOut() } }
                        } message: {
                            Text(
                                auth.isDemo
                                    ? "You'll return to the sign-in screen."
                                    : "Your circles stop seeing your location until you sign in again.")
                        }
                } footer: {
                    Text("KyroNET Panoptes")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Me")
            .navigationBarTitleDisplayMode(.inline)
        }
        .fullScreenCover(isPresented: $showSOS) { SOSView() }
    }

    private var locationAccessLabel: String {
        switch location.authorization {
        case .authorizedAlways: "Always"
        case .authorizedWhenInUse: "While Using"
        case .denied: "Denied"
        case .restricted: "Restricted"
        default: "Not Set"
        }
    }
}
