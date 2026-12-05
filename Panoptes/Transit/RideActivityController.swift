import ActivityKit
import Foundation

/// Keeps the ride Live Activity in step with the get-off reminder and the ride's progress.
/// `TransitStore.syncRideActivity()` calls `sync` whenever either changes.
///
/// iOS only lets an app start a Live Activity while it's open, so it starts when the reminder is
/// set (the user is in the app then) and shows "Waiting for your bus" until the ride is detected.
/// If starting fails in the background, the next sync while the app is open retries. Updates work
/// from the background, where location updates keep the app running during a ride.
final class RideActivityController {
    typealias State = RideActivityAttributes.ContentState

    private var activity: Activity<RideActivityAttributes>?
    private var lastState: State?
    /// The user swiped the activity away for this stop: don't bring it back.
    private var dismissedStopID: String?

    func sync(stopID: String?, stopName: String?, state: State) {
        if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
            if activity.activityState == .dismissed { dismissedStopID = activity.attributes.stopID }
            self.activity = nil
        }
        guard let stopID, let stopName, dismissedStopID != stopID else {
            if stopID == nil { dismissedStopID = nil }
            if activity != nil || !Activity<RideActivityAttributes>.activities.isEmpty { end() }
            return
        }
        if let activity, activity.attributes.stopID != stopID { end() }
        if activity == nil {
            // After a relaunch, take over the activity the previous process started for this stop
            // (the list isn't ready at launch, so look here), and end any others.
            let running = Activity<RideActivityAttributes>.activities.filter { $0.activityState == .active }
            activity = running.first { $0.attributes.stopID == stopID }
            lastState = nil
            let strays = running.filter { $0.id != activity?.id }.map(\.id)
            if !strays.isEmpty { Task { await Self.end(ids: strays) } }
        }

        let content = ActivityContent(state: state, staleDate: state.arrival.map { $0.addingTimeInterval(180) })
        if let activity {
            guard state != lastState else { return }
            lastState = state
            let id = activity.id
            Task { await Self.update(id: id, content) }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            activity = try Activity.request(
                attributes: RideActivityAttributes(stopID: stopID, stopName: stopName), content: content)
            lastState = state
        } catch {
            // Not open right now (or Live Activities are off): retried at the next sync.
        }
    }

    /// Ends the activities running now. Ones started after this call (a new stop) are kept:
    /// the ending runs later, in a task.
    func end() {
        let ids = Activity<RideActivityAttributes>.activities.map(\.id)
        activity = nil
        lastState = nil
        Task { await Self.end(ids: ids) }
    }

    // Activities aren't Sendable: look them up inside the task instead of capturing them.
    private nonisolated static func update(id: String, _ content: ActivityContent<State>) async {
        await Activity<RideActivityAttributes>.activities.first { $0.id == id }?.update(content)
    }

    private nonisolated static func end(ids: [String]) async {
        for activity in Activity<RideActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
