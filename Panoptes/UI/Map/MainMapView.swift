import MapKit
import SwiftData
import SwiftUI

struct MainMapView: View {
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(TransitStore.self) private var transit
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @Namespace private var mapScope
    @State private var mapSize: CGSize = .zero
    @State private var lastRegion: MKCoordinateRegion?

    var body: some View {
        @Bindable var map = map
        // Radar is drawn flat over the map, so rotating and tilting are off while it shows.
        Map(position: $map.position, interactionModes: model.weather.showsRadar ? [.pan, .zoom] : .all, scope: mapScope) {
            UserAnnotation()

            ForEach(places) { place in
                // Map shapes don't inherit the app tint; name the brand color so geofences
                // can't be mistaken for the blue location-accuracy circles.
                MapCircle(center: place.coordinate, radius: place.radius)
                    .foregroundStyle(Color("AccentColor").opacity(0.1))
                    .stroke(Color("AccentColor").opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                Annotation(place.name, coordinate: place.coordinate, anchor: .center) {
                    Image(systemName: place.symbol)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(.tint, in: .circle)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                }
            }

            if map.showsBuses {
                if let routeID = transit.highlightedRouteID {
                    let color = transit.routes[routeID]?.color ?? .accentColor
                    ForEach(Array(transit.shapes(for: routeID).enumerated()), id: \.offset) { _, shape in
                        MapPolyline(coordinates: shape)
                            .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    }
                    ForEach(transit.stops(on: routeID)) { stop in
                        Annotation(stop.name, coordinate: stop.coordinate, anchor: .center) {
                            Circle().fill(.white).stroke(color, lineWidth: 3).frame(width: 11, height: 11)
                        }
                        .annotationTitles(.hidden)
                    }
                }
                if let stopID = map.focusedStopID, let stop = transit.stops[stopID] {
                    Marker(stop.name, systemImage: "bus", coordinate: stop.coordinate)
                        .tint(.orange)
                }
                ForEach(visibleBuses) { bus in
                    Annotation("Bus \(bus.id)", coordinate: bus.coordinate, anchor: .center) {
                        BusPin(bus: bus, route: transit.routes[bus.routeID], isRiding: bus.id == transit.currentRide?.busID)
                    }
                    .annotationTitles(.hidden)
                }
            }

            // Parking lots and the building picked in Places → Virginia Tech.
            CampusMapContent(campus: model.campus)

            // Route Options / Catch the Bus preview, the parked car, and the bus you're riding.
            TransitMapContent(
                preview: map.routePreview, parkedCar: transit.parking.car,
                rideBus: map.showsBuses ? nil : transit.rideBus, routes: transit.routes)

            if let circles = model.circles {
                ForEach(circles.visibleMembers) { member in
                    if let report = circles.locations[member.id] {
                        MemberLocationContent(
                            member: member, report: report,
                            isFocused: map.focusedMemberID == member.id
                        ) {
                            map.selectedTab = .people
                            map.focusedMemberID = member.id
                        }
                    }
                }
            }

            // My monitored trip, and people with an active SOS.
            if let safety = model.safety {
                if safety.trip != nil, safety.tripRoute.count > 1 {
                    MapPolyline(coordinates: safety.tripRoute)
                        .stroke(.green.opacity(0.8), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round, dash: [1, 9]))
                }
                if let trip = safety.trip {
                    Marker(trip.destinationName, systemImage: "flag.checkered", coordinate: trip.destination).tint(.green)
                }
                ForEach(safety.activeSOSAlerts) { alert in
                    if let coordinate = model.circles?.locations[alert.userId]?.coordinate ?? alert.coordinate {
                        Marker("SOS", systemImage: "sos", coordinate: coordinate).tint(.red)
                    }
                }
            }

            // Locations people sent me, and where people sharing an ETA are headed.
            if let comms = model.comms, let circles = model.circles {
                ForEach(comms.activePings) { ping in
                    Marker(ping.label ?? circles.name(of: ping.fromUserId), systemImage: "mappin", coordinate: ping.coordinate)
                        .tint(.orange)
                }
                ForEach(Array(comms.incomingETAs.values)) { eta in
                    if comms.eta(from: eta.userId) != nil {
                        Marker(
                            "\(circles.name(of: eta.userId)) · \(eta.expectedArrival.formatted(date: .omitted, time: .shortened))",
                            systemImage: "flag.checkered", coordinate: eta.coordinate
                        )
                        .tint(.teal)
                    }
                }
            }

            if !map.playbackPath.isEmpty {
                MapPolyline(coordinates: map.playbackPath)
                    .stroke(.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                if let marker = map.playbackMarker {
                    Annotation("", coordinate: marker, anchor: .center) {
                        Circle().fill(.blue).stroke(.white, lineWidth: 3).frame(width: 18, height: 18).shadow(radius: 3)
                    }
                }
            }
        }
        .mapStyle(
            map.isSatellite
                ? .hybrid(elevation: .realistic, showsTraffic: map.showsTraffic)
                : .standard(elevation: .realistic, pointsOfInterest: .excludingAll, showsTraffic: map.showsTraffic)
        )
        .mapControlVisibility(.hidden)
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: {
            mapSize = $0
        }
        .onMapCameraChange(frequency: .continuous) { model.weather.mapMoving() }
        .onMapCameraChange(frequency: .onEnd) { context in
            lastRegion = context.region
            model.weather.mapSettled(rect: context.rect, size: mapSize)
        }
        .onChange(of: model.weather.showsRadar) { _, on in
            if on, let lastRegion { withAnimation { map.position = .region(lastRegion) } }
        }
        .overlay { RadarOverlay() }
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) {
            MapButtons(scope: mapScope)
                .padding(.trailing, 12)
                .padding(.top, 4)
        }
        .mapScope(mapScope)
    }

    private var visibleBuses: [BTBus] {
        guard let routeID = transit.highlightedRouteID else { return transit.buses }
        return transit.buses(on: routeID)
    }
}

private struct MapButtons: View {
    let scope: Namespace.ID
    @Environment(MapCoordinator.self) private var map
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var map = map
        @Bindable var weather = model.weather
        @Bindable var campus = model.campus
        VStack(spacing: 10) {
            GlassEffectContainer {
                VStack(spacing: 0) {
                    Menu {
                        Picker("Map", selection: $map.isSatellite) {
                            Label("Explore", systemImage: "map").tag(false)
                            Label("Satellite", systemImage: "globe.americas").tag(true)
                        }
                        Section {
                            Toggle("Traffic", systemImage: "car.rear.road.lane", isOn: $map.showsTraffic)
                            Toggle("Buses", systemImage: "bus", isOn: $map.showsBusesAlways)
                            Toggle("Weather Radar", systemImage: "cloud.rain", isOn: $weather.showsRadar)
                            Toggle("Parking Lots", systemImage: "parkingsign", isOn: $campus.showsParking)
                        }
                    } label: {
                        Image(systemName: "square.2.layers.3d")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Map Layers")
                    Divider().frame(width: 28)
                    MapUserLocationButton(scope: scope)
                        .buttonBorderShape(.circle)
                        .tint(.primary)
                        .frame(width: 44, height: 44)
                }
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.primary)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            MapCompass(scope: scope)
            WeatherChip()
        }
    }
}

struct MemberPin: View {
    let member: Member
    let report: LocationReport
    var isFocused = false
    var style: LocationFixStyle? = nil

    private var fix: LocationFixStyle { style ?? LocationFixStyle(report) }
    private var bubble: CGFloat { (isFocused ? 46 : 38) + 6 }
    private static let pointer: CGFloat = 8
    private static let gap: CGFloat = 1

    /// Where the map coordinate sits in this view: the dot's center, or the bubble's center
    /// when the location is approximate and there's no dot.
    var anchor: UnitPoint {
        guard fix.showsDot else { return .center }
        let height = bubble + Self.pointer + Self.gap + LocationDot.size
        return UnitPoint(x: 0.5, y: (height - LocationDot.size / 2) / height)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let course = report.course, (report.speed ?? 0) > 0.5, !fix.isStale {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(AvatarView.color(for: member.name))
                        .offset(y: -30)
                        .rotationEffect(.degrees(course))
                }
                AvatarView(name: member.name, url: member.avatarURL, size: bubble - 6)
                    .padding(3)
                    .background(.white, in: .circle)
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    .opacity(fix.isStale ? 0.6 : 1)
                    .saturation(fix.isStale ? 0.3 : 1)
            }
            .frame(width: bubble, height: bubble)
            if fix.showsDot {
                Image(systemName: "triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(180))
                    .frame(height: Self.pointer)
                    .offset(y: -2)
                Spacer().frame(height: Self.gap)
                LocationDot(color: fix.color)
            }
        }
        .animation(.smooth, value: isFocused)
        .accessibilityElement()
        .accessibilityLabel("\(member.name), \(fix.label.lowercased()) location, updated \(FreshnessText.label(for: report.timestamp))")
        .accessibilityAddTraits(.isButton)
    }
}

struct BusPin: View {
    let bus: BTBus
    let route: BTRoute?
    /// The bus you're riding: drawn larger with a ring.
    var isRiding = false

    var body: some View {
        ZStack {
            if isRiding {
                Circle().fill(.tint.opacity(0.25)).frame(width: 44, height: 44)
                Circle().stroke(.tint, lineWidth: 3).frame(width: 34, height: 34)
            }
            if let heading = bus.heading, !bus.isAtStop {
                Image(systemName: "arrowtriangle.up.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(route?.color ?? .gray)
                    .offset(y: -17)
                    .rotationEffect(.degrees(heading))
            }
            Text(bus.routeID)
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .minimumScaleFactor(0.6)
                .foregroundStyle(route?.textColor ?? .white)
                .frame(width: 26, height: 26)
                .background(route?.color ?? .gray, in: .circle)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        }
        .animation(.smooth(duration: 1), value: bus.coordinate.latitude)
        .accessibilityLabel("\(route?.name ?? bus.routeID) bus \(bus.id)")
    }
}
