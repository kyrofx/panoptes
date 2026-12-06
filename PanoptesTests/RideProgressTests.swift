import Foundation
import Testing

@testable import Panoptes

struct RideProgressTests {
    private let codes = ["A", "B", "C", "D", "A"]

    @Test func countsStopsIncludingTheDestination() {
        #expect(RideProgress.stopsLeft(to: "D", upcoming: [1, 2, 3, 4], stopCodes: codes) == 3)
        #expect(RideProgress.stopsLeft(to: "B", upcoming: [1, 2, 3, 4], stopCodes: codes) == 1)
    }

    @Test func loopsUseTheFirstUpcomingMatch() {
        // "A" is both the first and last stop of a loop; only the one still ahead counts.
        #expect(RideProgress.stopsLeft(to: "A", upcoming: [2, 3, 4], stopCodes: codes) == 3)
        #expect(RideProgress.stopsLeft(to: "A", upcoming: [0, 1, 2, 3, 4], stopCodes: codes) == 1)
    }

    @Test func nilWhenTheStopIsNotAhead() {
        #expect(RideProgress.stopsLeft(to: "B", upcoming: [2, 3], stopCodes: codes) == nil)
        #expect(RideProgress.stopsLeft(to: "Z", upcoming: [0, 1, 2], stopCodes: codes) == nil)
        #expect(RideProgress.stopsLeft(to: "A", upcoming: [9], stopCodes: codes) == nil)
    }

    @Test func headlineAndTimeLeft() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var progress = RideProgress(stopID: "D", stopName: "Squires", stopsLeft: 3, arrival: now.addingTimeInterval(250))
        #expect(progress.headline == "3 stops left")
        #expect(progress.timeLeftText(now: now) == "5 min")
        progress.stopsLeft = 1
        #expect(progress.headline == "Your stop is next")
        #expect(progress.isNext)
        progress.arrival = now.addingTimeInterval(-10)
        #expect(progress.timeLeftText(now: now) == "<1 min")
        progress.stopsLeft = 0
        #expect(progress.headline == "You're at your stop")
        #expect(progress.timeLeftText(now: now) == nil)
    }

    @Test func remindersStoredBeforeNotifiedAtStillDecode() throws {
        let json = #"{"stopID":"D","stopName":"Squires","createdAt":0,"isArmed":true}"#
        let reminder = try JSONDecoder().decode(GetOffReminder.self, from: Data(json.utf8))
        #expect(reminder.stopID == "D")
        #expect(reminder.notifiedAt == nil)
    }

    private func notified(approached: Bool?, at date: Date) -> GetOffReminder {
        GetOffReminder(
            stopID: "D", stopName: "Squires", routeID: "HDG", previousStopID: "C", createdAt: date,
            isArmed: true, notifiedAt: date, approachedAfterNotifying: approached)
    }

    @Test func aLongLastStretchKeepsTheReminder() {
        // Notified at the stop before, still 900 m out: not past it yet.
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(!TransitReminders.isDone(notified(approached: nil, at: now), distance: 900, now: now))
    }

    @Test func ridingPastTheStopClearsIt() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(TransitReminders.isDone(notified(approached: true, at: now), distance: 600, now: now))
        #expect(!TransitReminders.isDone(notified(approached: true, at: now), distance: 200, now: now))
    }

    @Test func notifiedRemindersExpire() {
        let then = Date(timeIntervalSince1970: 1_000_000)
        let later = then.addingTimeInterval(31 * 60)
        #expect(TransitReminders.isDone(notified(approached: nil, at: then), distance: 900, now: later))
    }

    @Test func remindersThatNeverFireExpireAfterNinetyMinutes() {
        let then = Date(timeIntervalSince1970: 1_000_000)
        let waiting = GetOffReminder(
            stopID: "D", stopName: "Squires", routeID: "HDG", previousStopID: "C", createdAt: then, isArmed: true)
        #expect(!TransitReminders.isExpired(waiting, now: then.addingTimeInterval(89 * 60)))
        #expect(TransitReminders.isExpired(waiting, now: then.addingTimeInterval(91 * 60)))
        // Once it has notified, the ride's own end (or isDone) clears it instead.
        #expect(!TransitReminders.isExpired(notified(approached: nil, at: then), now: then.addingTimeInterval(91 * 60)))
    }
}
