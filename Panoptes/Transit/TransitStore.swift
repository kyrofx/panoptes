import CoreLocation
import Observation
import UIKit

/// Blacksburg Transit state: routes, stops and shapes (cached on disk), live buses, departures,
/// and the user's own transit: the bus they're riding, reminders and the parked car.
///
/// Buses are polled every 5 s while they're on screen, and every 10 s, foreground or
/// background, while the user moves at vehicle speed near a route (bus detection).
@Observable
final class TransitStore {
    private(set) var routes: [String: BTRoute] = [:]
    private(set) var stops: [String: BTStop] = [:]
    private(set) var patterns: [String: BTPattern] = [:]
    private(set) var buses: [BTBus] = []
    private(set) var departures: [String: [BTDeparture]] = [:]
    private(set) var isLoadingNetwork = false
    private(set) var lastError: String?
    private(set) var busesUpdatedAt: Date?
    /// The network came from an out-of-date disk cache because ridebt.org couldn't be reached.
    private(set) var isUsingSavedNetwork = false
    private(set) var networkSavedAt: Date?

    /// The bus the user is riding, if bus detection found one.
    private(set) var currentRide: BusRide?
    private(set) var lastRideEndedAt: Date?
    /// Stops left and arrival at the get-off reminder's stop, while riding. Read it through
    /// `activeRideProgress`, which drops it as soon as the ride or the reminder goes away.
    private(set) var rideProgress: RideProgress?

    let reminders = TransitReminders()
    let parking = ParkingMemory()

    /// Route highlighted on the map (from the route detail screen).
    var highlightedRouteID: String?

    /// A screen the Transit tab should open (set from another tab, e.g. a friend's Route Options).
    var pendingScreen: TransitRoute?

    #if DEBUG
    /// Debug only: circle members pretended to be riding a bus (member ID to bus ID). The demo's
    /// people never ride buses.
    var debugMemberBuses: [String: String] = [:]
    #endif

    var favoriteRouteIDs: [String] = UserDefaults.standard.stringArray(forKey: "transit.favorites") ?? [] {
        didSet { UserDefaults.standard.set(favoriteRouteIDs, forKey: "transit.favorites") }
    }

    @ObservationIgnored private let provider: TransitProvider
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var departureFetchedAt: [String: (date: Date, count: Int)] = [:]
    @ObservationIgnored private var detector = BusRideDetector()
    @ObservationIgnored private var isFetchingBuses = false
    @ObservationIgnored private var detectionUntil: Date = .distantPast
    @ObservationIgnored private var nearRouteCheck: (date: Date, coordinate: CLLocationCoordinate2D, isNear: Bool)?
    @ObservationIgnored private var stopIndexCache: [String: [Int]] = [:]
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private(set) var lastFix: CLLocation?
    @ObservationIgnored private let rideActivity = RideActivityController()
    @ObservationIgnored private var arrivalPredictedAt: Date = .distantPast
    @ObservationIgnored private var isPredictingArrival = false

    init(provider: TransitProvider = RideBTClient()) {
        self.provider = provider
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A Live Activity that couldn't start in the background can start now.
                self.syncRideActivity()
                Task { await self.recheckDepartureReminders() }
            }
        }
        reminders.onGetOffChange = { [weak self] in self?.syncRideActivity() }
        syncRideActivity()
    }

    var sortedRoutes: [BTRoute] {
        routes.values.sorted {
            let a = favoriteRouteIDs.contains($0.id)
            let b = favoriteRouteIDs.contains($1.id)
            return a != b ? a : $0.id < $1.id
        }
    }

    func nearbyStops(to location: CLLocation?, limit: Int = 6) -> [(stop: BTStop, distance: CLLocationDistance)] {
        guard let location else { return [] }
        return stops.values
            .map { ($0, $0.location.distance(from: location)) }
            .sorted { $0.1 < $1.1 }
            .prefix(limit)
            .map { (stop: $0.0, distance: $0.1) }
    }

    func stops(on routeID: String) -> [BTStop] {
        var seen = Set<String>()
        return patterns.values
            .filter { $0.routeID == routeID }
            .flatMap(\.stopCodes)
            .filter { seen.insert($0).inserted }
            .compactMap { stops[$0] }
    }

    func shapes(for routeID: String) -> [[CLLocationCoordinate2D]] {
        patterns.values.filter { $0.routeID == routeID }.map { $0.shape.map(\.coordinate) }
    }

    func buses(on routeID: String) -> [BTBus] { buses.filter { $0.routeID == routeID } }

    func toggleFavorite(_ routeID: String) {
        if let index = favoriteRouteIDs.firstIndex(of: routeID) {
            favoriteRouteIDs.remove(at: index)
        } else {
            favoriteRouteIDs.append(routeID)
        }
    }

    // MARK: Patterns

    /// The pattern a bus is running. Falls back to a pattern of its route that serves its stop.
    func pattern(for bus: BTBus) -> BTPattern? {
        if let pattern = patterns[bus.patternName] { return pattern }
        let candidates = patterns.values.filter { $0.routeID == bus.routeID }
        return candidates.first { pattern in bus.stopCode.map(pattern.stopCodes.contains) ?? false }
            ?? candidates.first { $0.name == bus.routeID }
            ?? candidates.first
    }

    /// The main pattern of a route that serves `stopID`.
    func pattern(routeID: String, serving stopID: String) -> BTPattern? {
        let candidates = patterns.values.filter { $0.routeID == routeID && $0.stopCodes.contains(stopID) }
        return candidates.first { $0.name == routeID } ?? candidates.min { $0.name < $1.name }
    }

    /// Shape index of each stop in `pattern.stopCodes` (cached per pattern).
    func stopShapeIndices(for pattern: BTPattern) -> [Int] {
        if let cached = stopIndexCache[pattern.name], cached.count == pattern.stopCodes.count { return cached }
        let indices = pattern.stopShapeIndices(stops: stops)
        stopIndexCache[pattern.name] = indices
        return indices
    }

    /// Positions in `pattern.stopCodes` of the stops a bus hasn't reached yet, in order.
    func upcomingStopPositions(of bus: BTBus, on pattern: BTPattern) -> [Int] {
        let indices = stopShapeIndices(for: pattern)
        guard let progress = pattern.progress(of: bus.coordinate, heading: bus.isAtStop ? nil : bus.heading),
            progress.distance <= 150
        else {
            // Off its pattern's line (a detour, or a stale pattern name): trust the feed's stop.
            guard let code = bus.stopCode, let start = pattern.stopCodes.firstIndex(of: code) else { return [] }
            return Array(pattern.stopCodes.indices[start...])
        }
        return pattern.stopCodes.indices.filter { indices[$0] > progress.index }
    }

    /// The next few stops of a bus.
    func upcomingStops(of bus: BTBus, limit: Int = 6) -> [BTStop] {
        guard let pattern = pattern(for: bus) else { return [] }
        return upcomingStopPositions(of: bus, on: pattern).prefix(limit).compactMap { stops[pattern.stopCodes[$0]] }
    }

    /// The stop before `stopID` on a pattern of `routeID` (or on the ride's pattern).
    func previousStop(before stopID: String, routeID: String?) -> BTStop? {
        let pattern: BTPattern?
        if let ride = currentRide, routeID == nil || routeID == ride.routeID,
            let ridePattern = patterns[ride.patternName], ridePattern.stopCodes.contains(stopID)
        {
            pattern = ridePattern
        } else if let routeID {
            pattern = self.pattern(routeID: routeID, serving: stopID)
        } else {
            pattern = nil
        }
        guard let pattern, let index = pattern.stopCodes.lastIndex(of: stopID), index > 0 else { return nil }
        let code = pattern.stopCodes[index - 1]
        return code == stopID ? nil : stops[code]
    }

    // MARK: Loading

    /// Routes, patterns, shapes and stops. Served from a one-day disk cache when possible, and from
    /// an older cache when ridebt.org can't be reached (offline).
    func loadNetwork() async {
        guard routes.isEmpty || isUsingSavedNetwork, !isLoadingNetwork else { return }
        isLoadingNetwork = true
        defer { isLoadingNetwork = false }

        let cache = TransitCache.load()
        if routes.isEmpty, let cache, cache.isFresh, let cachedRoutes = cache.routes, !cachedRoutes.isEmpty {
            apply(cache, routes: cachedRoutes, saved: false)
            return
        }
        do {
            let fetchedRoutes = try await provider.routes()
            let routeMap = Dictionary(uniqueKeysWithValues: fetchedRoutes.map { ($0.id, $0) })

            if let cache, cache.isFresh {
                routes = routeMap
                patterns = cache.patterns
                stops = cache.stops
                stopIndexCache.removeAll()
                isUsingSavedNetwork = false
                TransitCache(savedAt: cache.savedAt, patterns: cache.patterns, stops: cache.stops, routes: fetchedRoutes).save()
                lastError = nil
                return
            }

            let list = try await provider.patterns()
            var loadedPatterns: [String: BTPattern] = [:]
            var loadedStops: [String: BTStop] = [:]
            // A few at a time to stay polite to ridebt.org.
            let provider = self.provider
            for chunk in list.chunked(into: 6) {
                try await withThrowingTaskGroup(of: BTPatternResult.self) { group in
                    for item in chunk {
                        group.addTask { try await provider.pattern(named: item.name, routeID: item.routeID) }
                    }
                    for try await result in group {
                        let pattern = result.pattern
                        let patternStops = result.stops
                        loadedPatterns[pattern.name] = pattern
                        for stop in patternStops {
                            if var existing = loadedStops[stop.id] {
                                if !existing.routeIDs.contains(pattern.routeID) { existing.routeIDs.append(pattern.routeID) }
                                loadedStops[stop.id] = existing
                            } else {
                                loadedStops[stop.id] = stop
                            }
                        }
                    }
                }
            }
            routes = routeMap
            patterns = loadedPatterns
            stops = loadedStops
            stopIndexCache.removeAll()
            isUsingSavedNetwork = false
            networkSavedAt = .now
            TransitCache(savedAt: .now, patterns: loadedPatterns, stops: loadedStops, routes: fetchedRoutes).save()
            lastError = nil
        } catch {
            // Offline: an old network beats an empty screen. Routes and stops rarely change.
            if routes.isEmpty, let cache, !cache.patterns.isEmpty {
                // Caches from before routes were saved: name routes by their short names.
                let cachedRoutes =
                    cache.routes
                    ?? Set(cache.patterns.values.map(\.routeID)).sorted().map {
                        BTRoute(id: $0, name: $0, colorHex: "8B1F41", textColorHex: "FFFFFF", scheduleURL: nil)
                    }
                apply(cache, routes: cachedRoutes, saved: true)
            } else if routes.isEmpty {
                lastError = error.localizedDescription
            }
        }
    }

    private func apply(_ cache: TransitCache, routes cachedRoutes: [BTRoute], saved: Bool) {
        routes = Dictionary(cachedRoutes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        patterns = cache.patterns
        stops = cache.stops
        stopIndexCache.removeAll()
        networkSavedAt = cache.savedAt
        isUsingSavedNetwork = saved
        lastError = nil
    }

    /// Polls live bus positions every few seconds until `stopLiveUpdates()`.
    func startLiveUpdates(interval: Duration = .seconds(5)) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshBuses()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stopLiveUpdates() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refreshBuses() async {
        guard !isFetchingBuses else { return }
        isFetchingBuses = true
        defer { isFetchingBuses = false }
        do {
            buses = try await provider.buses()
            busesUpdatedAt = .now
            if !isUsingSavedNetwork { lastError = nil }
            evaluateRide()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Refreshes buses unless they were fetched within `maxAge` seconds.
    func refreshBusesIfStale(maxAge: TimeInterval = 10) async {
        if let updated = busesUpdatedAt, updated.timeIntervalSinceNow > -maxAge { return }
        await refreshBuses()
    }

    /// Departures for a stop, fetched at most every 30 s unless forced. Planning asks for more
    /// trips than the list screens (busy stops serve many routes).
    func loadDepartures(for stopCode: String, force: Bool = false, count: Int = 6) async {
        if !force, let fetched = departureFetchedAt[stopCode], fetched.date.timeIntervalSinceNow > -30,
            fetched.count >= count
        {
            return
        }
        let requested = max(count, 6)
        departureFetchedAt[stopCode] = (.now, requested)
        if let result = try? await provider.departures(stopCode: stopCode, count: requested) {
            departures[stopCode] = result.filter { $0.time.timeIntervalSinceNow > -60 }
        }
    }

    // MARK: Your location

    /// Called by AppModel for every location fix with CoreMotion's activity: bus detection,
    /// get-off reminders and parking memory. Runs in the background too.
    func handle(_ fix: CLLocation, activity: MotionActivity) {
        lastFix = fix
        detector.add(fix)

        let isVehicleLike = activity == .automotive || detector.currentSpeed >= 4
        if isVehicleLike || currentRide != nil {
            if routes.isEmpty { Task { await loadNetwork() } }
            if currentRide != nil || isNearRoute(fix.coordinate) {
                detectionUntil = fix.timestamp.addingTimeInterval(60)
            }
        }
        if currentRide != nil || detectionUntil > .now {
            Task { await refreshBusesIfStale(maxAge: 10) }
        }

        reminders.checkGetOff(fix, stops: stops)
        let recentlyOffBus = lastRideEndedAt.map { $0.timeIntervalSinceNow > -300 } ?? false
        parking.handle(fix, activity: activity, isBusRide: currentRide != nil || recentlyOffBus)
    }

    /// Within 80 m of any route. Checked at most every 15 s or 150 m.
    private func isNearRoute(_ coordinate: CLLocationCoordinate2D) -> Bool {
        if let check = nearRouteCheck, check.date.timeIntervalSinceNow > -15,
            Geo.distance(check.coordinate, coordinate) < 150
        {
            return check.isNear
        }
        let isNear = patterns.values.contains { $0.distance(to: coordinate) <= 80 }
        nearRouteCheck = (.now, coordinate, isNear)
        return isNear
    }

    private func evaluateRide() {
        switch detector.evaluate(buses, isVehicleLike: detectionUntil > .now) {
        case .started(let ride):
            currentRide = ride
        case .ended:
            rideEnded()
        case nil:
            if currentRide != detector.ride { currentRide = detector.ride }
        }
        updateRideProgress()
    }

    private func rideEnded() {
        currentRide = nil
        rideProgress = nil
        lastRideEndedAt = .now
        reminders.rideEnded()
        syncRideActivity()
    }

    // MARK: Ride progress

    /// `rideProgress`, only while riding toward the current get-off reminder's stop.
    var activeRideProgress: RideProgress? {
        guard currentRide != nil, let progress = rideProgress, progress.stopID == reminders.getOff?.stopID else { return nil }
        return progress
    }

    /// Recomputes stops left from the ridden bus's position (every bus refresh) and the arrival
    /// (at most every 30 s, or when the count changes). Keeps the last value while the bus is
    /// briefly missing from the feed. Sends "Your stop is next" when the count drops to 1.
    func updateRideProgress() {
        defer { syncRideActivity() }
        guard currentRide != nil, let reminder = reminders.getOff else {
            rideProgress = nil
            return
        }
        guard let bus = rideBus, let pattern = pattern(for: bus) else { return }
        let previous = rideProgress?.stopID == reminder.stopID ? rideProgress : nil
        let upcoming = upcomingStopPositions(of: bus, on: pattern)
        let stopsLeft: Int
        if bus.isAtStop, bus.stopCode == reminder.stopID {
            stopsLeft = 0
        } else if let left = RideProgress.stopsLeft(to: reminder.stopID, upcoming: upcoming, stopCodes: pattern.stopCodes) {
            stopsLeft = left
        } else if let previous, previous.stopsLeft <= 1 {
            // It was next and isn't ahead any more: the bus is at the stop or just past it.
            stopsLeft = 0
        } else {
            // Not on this bus's way (wrong direction, or another route's stop).
            rideProgress = nil
            return
        }

        var progress = previous ?? RideProgress(stopID: reminder.stopID, stopName: reminder.stopName, stopsLeft: stopsLeft)
        let countChanged = previous?.stopsLeft != stopsLeft
        progress.stopsLeft = stopsLeft
        if stopsLeft == 0 { progress.arrival = nil }
        rideProgress = progress

        if stopsLeft == 1, let before = previous?.stopsLeft, before > 1 { reminders.notifyGetOff() }
        // Marks it notified, so it's forgotten once the user is past the stop (`checkGetOff`).
        if stopsLeft == 0 { reminders.notifyGetOff(atStop: true) }

        guard stopsLeft > 0, countChanged || arrivalPredictedAt.timeIntervalSinceNow < -30, !isPredictingArrival else { return }
        let destination = upcoming[stopsLeft - 1]
        let positions = stopsLeft == 1 ? [destination] : [upcoming[0], destination]
        isPredictingArrival = true
        arrivalPredictedAt = .now
        Task {
            defer { isPredictingArrival = false }
            let predicted = await predictArrivals(of: bus, on: pattern, at: positions)
            guard let arrival = predicted.last(where: { $0.position == destination }),
                rideProgress?.stopID == reminder.stopID, (rideProgress?.stopsLeft ?? 0) > 0
            else { return }
            rideProgress?.arrival = arrival.time
            rideProgress?.isLiveArrival = arrival.isLive
            syncRideActivity()
        }
    }

    /// Brings the ride Live Activity up to date: started for the get-off reminder, "Waiting for
    /// your bus" until riding toward it, then stops left and minutes; ended without a reminder.
    func syncRideActivity() {
        let reminder = reminders.getOff
        let progress = activeRideProgress
        let routeID = currentRide?.routeID ?? reminder?.routeID
        let route = routeID.flatMap { routes[$0] }
        let state = RideActivityAttributes.ContentState(
            routeID: routeID, routeColorHex: route?.colorHex, routeTextColorHex: route?.textColorHex,
            stopsLeft: progress?.stopsLeft, minutesLeft: progress?.minutesLeft(), arrival: progress?.arrival,
            isLiveArrival: progress?.isLiveArrival ?? false)
        rideActivity.sync(stopID: reminder?.stopID, stopName: reminder?.stopName, state: state)
    }

    /// The live bus being ridden, if it's in the latest bus list.
    var rideBus: BTBus? {
        guard let ride = currentRide else { return nil }
        return buses.first { $0.id == ride.busID }
    }

    #if DEBUG
    /// Debug only: pretend to ride the live bus nearest to `location`.
    func debugStartRide(near location: CLLocation?) async {
        await refreshBuses()
        guard let location,
            let bus = buses.min(by: { Geo.distance($0.coordinate, location.coordinate) < Geo.distance($1.coordinate, location.coordinate) })
        else { return }
        let ride = BusRide(busID: bus.id, routeID: bus.routeID, patternName: bus.patternName, startedAt: .now, lastMatchedAt: .now)
        detector.start(ride, report: bus.updatedAt)
        currentRide = ride
        updateRideProgress()
    }

    func debugEndRide() {
        detector.end()
        rideEnded()
    }
    #endif

    // MARK: Reminders

    /// Sets the get-off reminder for `stop`, using the stop before it on the route (or the ride).
    func remindToGetOff(at stop: BTStop, routeID: String?) async {
        let route = routeID ?? currentRide?.routeID
        await reminders.setGetOff(
            at: stop, previousStop: previousStop(before: stop.id, routeID: route),
            routeID: route, from: lastFix)
        updateRideProgress()
    }

    /// Re-checks departure reminders against fresh predictions and the current walk to the stop.
    func recheckDepartureReminders() async {
        guard !reminders.departures.isEmpty else { return }
        await loadNetwork()
        for reminder in reminders.departures {
            guard reminder.departure.timeIntervalSinceNow > -60, let stop = stops[reminder.stopID] else {
                if reminder.departure.timeIntervalSinceNow <= -60 { reminders.removeDeparture(id: reminder.id) }
                continue
            }
            await loadDepartures(for: reminder.stopID, force: true)
            let match = (departures[reminder.stopID] ?? [])
                .filter { $0.routeID == reminder.routeID && $0.patternName == reminder.patternName }
                .min { abs($0.time.timeIntervalSince(reminder.departure)) < abs($1.time.timeIntervalSince(reminder.departure)) }
            let time =
                match.flatMap { abs($0.time.timeIntervalSince(reminder.departure)) < 15 * 60 ? $0.time : nil }
                ?? reminder.departure
            let walk = await Directions.walkingTime(from: lastFix, to: stop.coordinate) ?? reminder.walkTime
            reminders.update(reminder.id, departure: time, walkTime: walk)
        }
    }
}

/// Disk cache for the static parts of the network. `routes` is optional so caches written
/// before it existed still decode.
private nonisolated struct TransitCache: Codable {
    let savedAt: Date
    let patterns: [String: BTPattern]
    let stops: [String: BTStop]
    var routes: [BTRoute]?

    var isFresh: Bool { savedAt.timeIntervalSinceNow > -86_400 }

    private static var url: URL {
        URL.cachesDirectory.appending(path: "bt-network.json")
    }

    static func load() -> TransitCache? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TransitCache.self, from: data)
    }

    func save() {
        try? JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
    }
}

nonisolated extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
