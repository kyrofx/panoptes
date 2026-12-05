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
}
