import XCTest

final class ActivityRulesTests: XCTestCase {
    func testStalenessCountsFromWhenTheValuesWereRead() {
        let read = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(ActivityRules.staleDate(live: true, updatedAt: read),
                       Date(timeIntervalSince1970: 1_010))
        XCTAssertNil(ActivityRules.staleDate(live: false, updatedAt: read))
    }

    func testSwipeLastsAsLongAsItsConnection() {
        func dismissal(_ stored: Double?, swiped: Bool = false, start: Double? = nil, session: Double?) -> Double? {
            ActivityRules.dismissal(stored: stored, swiped: swiped, swipedStart: start, session: session)
        }
        XCTAssertNil(dismissal(nil, session: 100))
        XCTAssertEqual(dismissal(nil, swiped: true, start: 100, session: 100), 100)
        XCTAssertEqual(dismissal(100, session: 100.000001), 100.000001)
        XCTAssertEqual(dismissal(100, session: nil), 100)
        XCTAssertNil(dismissal(100, session: 200))
        // A new swipe replaces what was remembered.
        XCTAssertEqual(dismissal(100, swiped: true, start: 200, session: 200), 200)
    }

    func testSwipeOfAnOldConnectionDoesNotHideTheNewOne() {
        XCTAssertNil(ActivityRules.dismissal(stored: nil, swiped: true, swipedStart: 100, session: 200))
    }

    func testSwipeWhileConnectingAppliesToThatConnection() {
        let waiting = ActivityRules.dismissal(stored: nil, swiped: true, swipedStart: nil, session: nil)
        XCTAssertEqual(waiting, 0)
        XCTAssertEqual(ActivityRules.dismissal(stored: waiting, swiped: false, swipedStart: nil, session: 100), 100)
    }

    private func sample(at connectedAt: Double = 0, received: UInt64, sent: UInt64) -> TunnelSnapshot {
        TunnelSnapshot(address: "10.0.0.2", connectedAt: Date(timeIntervalSince1970: connectedAt),
                       received: received, sent: sent)
    }

    func testRates() throws {
        let first = sample(received: 100, sent: 50)
        let next = sample(received: 600, sent: 150)
        let rates = try XCTUnwrap(ActivityRules.rates(from: first, to: next, after: 0.5))
        XCTAssertEqual(rates.received, 8_000)
        XCTAssertEqual(rates.sent, 1_600)
        let atLimit = try XCTUnwrap(ActivityRules.rates(from: first, to: next, after: 5))
        XCTAssertEqual(atLimit.received, 800)
        let resumed = try XCTUnwrap(ActivityRules.rates(from: first, to: next, after: 60))
        XCTAssertEqual(resumed.received, 0)
        XCTAssertEqual(resumed.sent, 0)
        XCTAssertNil(ActivityRules.rates(from: first, to: sample(at: 9, received: 600, sent: 150), after: 1))
        XCTAssertNil(ActivityRules.rates(from: next, to: first, after: 1))
    }

    @MainActor
    func testFlushWaitsForWorkAddedWhileWaiting() async {
        let work = SerialWork()
        let done = Log()
        work.enqueue {
            try? await Task.sleep(for: .milliseconds(100))
            await done.add(1)
        }
        let later = Task { @MainActor in
            work.enqueue {
                try? await Task.sleep(for: .milliseconds(100))
                await done.add(2)
            }
        }
        await work.flush()
        await later.value
        let entries = await done.entries
        XCTAssertEqual(entries, [1, 2])
    }

    private actor Log {
        var entries: [Int] = []
        func add(_ entry: Int) { entries.append(entry) }
    }
}
