import XCTest

final class HistoryRetentionTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func item(_ id: Int, minutesAgo: Double) -> HistoryRetention.Item<Int> {
        HistoryRetention.Item(id: id, since: now.addingTimeInterval(-minutesAgo * 60))
    }

    func testNeverKeepsEverythingAndWaitsForNothing() {
        let plan = HistoryRetention.never.plan([item(1, minutesAgo: 100_000)], now: now)
        XCTAssertEqual(plan.expired, [])
        XCTAssertNil(plan.nextExpiry)
    }

    func testOlderThanTheIntervalExpires() {
        let plan = HistoryRetention.tenMinutes.plan(
            [item(1, minutesAgo: 9), item(2, minutesAgo: 11), item(3, minutesAgo: 60)], now: now
        )
        XCTAssertEqual(plan.expired, [2, 3])
    }

    func testExactlyAtTheIntervalExpires() {
        let plan = HistoryRetention.oneHour.plan([item(1, minutesAgo: 60)], now: now)
        XCTAssertEqual(plan.expired, [1])
        XCTAssertNil(plan.nextExpiry)
    }

    func testNextExpiryIsTheEarliestOfTheKeptItems() {
        let plan = HistoryRetention.thirtyMinutes.plan(
            [item(1, minutesAgo: 5), item(2, minutesAgo: 20), item(3, minutesAgo: 45)], now: now
        )
        XCTAssertEqual(plan.expired, [3])
        // Item 2 started 20 min ago, so it expires in 10 min.
        XCTAssertEqual(plan.nextExpiry, now.addingTimeInterval(10 * 60))
    }

    func testFutureDatesAreKept() {
        // A clock change can leave an entry dated in the future.
        let plan = HistoryRetention.tenMinutes.plan([item(1, minutesAgo: -30)], now: now)
        XCTAssertEqual(plan.expired, [])
        XCTAssertEqual(plan.nextExpiry, now.addingTimeInterval(40 * 60))
    }

    func testIntervals() {
        XCTAssertEqual(HistoryRetention.fourHours.interval, 4 * 3600)
        XCTAssertEqual(HistoryRetention.sevenDays.interval, 7 * 86_400)
        XCTAssertEqual(HistoryRetention.thirtyDays.interval, 30 * 86_400)
        XCTAssertNil(HistoryRetention.never.interval)
    }

    func testUnknownStoredValueMeansNever() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: HistoryRetention.defaultsKey)
        defer { defaults.set(previous, forKey: HistoryRetention.defaultsKey) }
        defaults.set("fortnight", forKey: HistoryRetention.defaultsKey)
        XCTAssertEqual(HistoryRetention.current, .never)
    }
}
