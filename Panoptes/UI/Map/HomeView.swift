import SwiftUI

/// Full-screen map with a persistent, draggable sheet (People / Transit / Places / Me). The sheet
/// is opaque at every height (`opaqueSheetBackground`), not Liquid Glass at partial heights.
struct HomeView: View {
    @Binding var pendingInviteCode: String?
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(TransitStore.self) private var transit
    @State private var detent: PresentationDetent = .medium

    static let collapsed = PresentationDetent.height(150)

    var body: some View {
        MainMapView()
            .overlay(alignment: .top) {
                TalkBanner()
                    .padding(.top, 8)
                    .animation(.smooth, value: model.talk?.isBusy)
            }
            .overlay(alignment: .top) {
                if let toast = model.comms?.toast {
                    ToastView(text: toast)
                        .padding(.top, 8)
                        .task(id: toast) {
                            try? await Task.sleep(for: .seconds(2.5))
                            withAnimation { model.comms?.toast = nil }
                        }
                }
            }
            .animation(.smooth, value: model.comms?.toast)
            // Emergency SOS from the Control Center control, Action button or Shortcuts.
            .fullScreenCover(isPresented: Bindable(SOSLauncher.shared).isRequested) {
                SOSView().environment(model)
            }
            .fullScreenCover(
                isPresented: Binding(
                    get: { model.safety?.crashDeadline != nil },
                    set: { if !$0 { model.safety?.cancelCrashCountdown() } }
                )
            ) {
                if let deadline = model.safety?.crashDeadline {
                    CrashCheckView(deadline: deadline).environment(model)
                }
            }
            .sheet(isPresented: .constant(true)) {
                HomeSheet(detent: $detent, pendingInviteCode: $pendingInviteCode)
                    .presentationDetents([Self.collapsed, .medium, .large], selection: $detent)
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationDragIndicator(.visible)
                    .opaqueSheetBackground()
                    .interactiveDismissDisabled()
                    .environment(model)
                    .environment(model.auth)
                    .environment(model.location)
                    .environment(model.device)
                    .environment(model.transit)
                    .environment(model.map)
                    .modelContainer(model.container)
            }
            .onChange(of: map.showsBuses, initial: true) { _, visible in
                if visible {
                    Task { await transit.loadNetwork() }
                    transit.startLiveUpdates()
                } else {
                    transit.stopLiveUpdates()
                }
            }
    }
}

struct HomeSheet: View {
    @Binding var detent: PresentationDetent
    @Binding var pendingInviteCode: String?
    @Environment(MapCoordinator.self) private var map
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var map = map
        @Bindable var weather = model.weather
        @Bindable var campus = model.campus
        TabView(selection: $map.selectedTab) {
            Tab("People", systemImage: "person.2.fill", value: MapCoordinator.Tab.people) {
                PeopleTab(detent: $detent, pendingInviteCode: $pendingInviteCode)
            }
            Tab("Transit", systemImage: "bus.fill", value: MapCoordinator.Tab.transit) {
                TransitTab(detent: $detent)
            }
            Tab("Places", systemImage: "mappin.and.ellipse", value: MapCoordinator.Tab.places) {
                PlacesTab(detent: $detent)
            }
            Tab("Me", systemImage: "person.crop.circle", value: MapCoordinator.Tab.me) {
                MeTab(detent: $detent)
            }
        }
        // Opened from the weather chip on the map; presented from the sheet, which is on top.
        .sheet(isPresented: $weather.isShowingDetails) { WeatherView() }
        // A parking lot's number tapped on the map.
        .sheet(item: $campus.selectedLot) { ParkingLotView(lot: $0) }
    }
}
