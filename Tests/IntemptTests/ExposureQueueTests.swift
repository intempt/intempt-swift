import XCTest

@testable import Intempt

final class ExposureQueueTests: XCTestCase {

    private final class Harness {
        var bodies: [[String: Any]] = []
        var timers: [() -> Void] = []
        var reply: FlagReply = .answered(nil)
        lazy var queue = ExposureQueue(
            deps: ExposureQueue.Deps(
                post: { [unowned self] body, done in
                    self.bodies.append(body)
                    done(self.reply)
                },
                schedule: { [unowned self] _, work in self.timers.append(work) }))
        func exposures(_ i: Int) -> [[String: Any]] { bodies[i]["exposures"] as! [[String: Any]] }
    }

    private let who = ExposureQueue.Who(userId: "u1", profileId: "p1", sessionId: "s1")

    func testNothingIsSentUntilTheTimerFires() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        XCTAssertTrue(h.bodies.isEmpty)
        XCTAssertEqual(h.timers.count, 1)
        h.timers[0]()
        XCTAssertEqual(h.bodies.count, 1)
    }

    func testTheBodyIsIdentificationSessionAndExposures() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.add(who, .experience(experienceId: 7, variantId: 9, variantKey: "blue"))
        h.queue.flush()
        let body = h.bodies[0]
        XCTAssertEqual(body["identification"] as? [String: String], ["userId": "u1", "profileId": "p1"])
        XCTAssertEqual(body["sessionId"] as? String, "s1")
        XCTAssertNil(body["sourceId"])
        let items = h.exposures(0)
        XCTAssertEqual(items[0]["key"] as? String, "a")
        XCTAssertEqual(items[0]["variationId"] as? Int, 1)
        XCTAssertEqual(items[1]["experienceId"] as? Int, 7)
        XCTAssertEqual(items[1]["variantId"] as? Int, 9)
        XCTAssertEqual(items[1]["variantKey"] as? String, "blue")
    }

    func testNothingIsRecordedWhileNotPermitted() {
        let h = Harness()
        h.queue.isPermitted = { false }
        h.queue.add(who, .flag(key: "a", variationId: 1))
        XCTAssertTrue(h.timers.isEmpty)

        h.queue.isPermitted = { true }
        h.queue.flush()
        XCTAssertTrue(h.bodies.isEmpty)
    }

    func testAQueuedExposureIsNotSentOnceNotPermitted() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.isPermitted = { false }
        h.queue.flush()
        XCTAssertTrue(h.bodies.isEmpty)
    }

    func testClearDropsTheQueueAndTheDedupe() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.clear()
        h.queue.flush()
        XCTAssertTrue(h.bodies.isEmpty)

        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.flush()
        XCTAssertEqual(h.bodies.count, 1)
    }

    func testAnEmptyFlushSendsNothing() {
        let h = Harness()
        h.queue.flush()
        XCTAssertTrue(h.bodies.isEmpty)
    }

    func testOneHundredItemsGoOutAtOnceAndTheRestWaitForTheTimer() {
        let h = Harness()
        for i in 1...101 { h.queue.add(who, .flag(key: "k\(i)", variationId: i)) }
        XCTAssertEqual(h.bodies.count, 1)
        XCTAssertEqual(h.exposures(0).count, 100)
        h.queue.flush()
        XCTAssertEqual(h.bodies.count, 2)
        XCTAssertEqual(h.exposures(1).count, 1)
    }

    func testOnlyOneTimerIsArmedAtATime() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.add(who, .flag(key: "b", variationId: 1))
        XCTAssertEqual(h.timers.count, 1)
        h.timers[0]()
        h.queue.add(who, .flag(key: "c", variationId: 1))
        XCTAssertEqual(h.timers.count, 2)
    }

    func testTheSameVariationIsReportedOncePerSession() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.flush()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.flush()
        XCTAssertEqual(h.bodies.count, 1)
        XCTAssertEqual(h.exposures(0).count, 1)
    }

    func testAChangedVariationOrANewSessionIsReportedAgain() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.add(who, .flag(key: "a", variationId: 2))
        h.queue.add(
            ExposureQueue.Who(userId: "u1", profileId: "p1", sessionId: "s2"),
            .flag(key: "a", variationId: 1))
        h.queue.flush()
        XCTAssertEqual(h.bodies.count, 2, "one body per identity and session")
        XCTAssertEqual(h.exposures(0).count + h.exposures(1).count, 3)
    }

    func testAFailureNeverThrowsAndIsLoggedOnce() {
        let h = Harness()
        h.reply = .failed(.server, status: 503)
        final class Sink: IntemptLogging {
            var lines: [String] = []
            func log(level: IntemptLogLevel, message: String) { lines.append(message) }
        }
        let sink = Sink()
        IntemptLogger.shared.addLogging(sink)
        IntemptLogger.shared.enableAllLevels()
        defer {
            IntemptLogger.shared.removeAllLogging()
            IntemptLogger.shared.disableAllLevels()
        }
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.flush()
        h.queue.add(who, .flag(key: "b", variationId: 1))
        h.queue.flush()
        XCTAssertEqual(h.bodies.count, 2)
        XCTAssertEqual(sink.lines.filter { $0.contains("exposures were not recorded") }.count, 1)
    }

    func testNothingIsQueuedAfterClose() {
        let h = Harness()
        h.queue.add(who, .flag(key: "a", variationId: 1))
        h.queue.close()
        XCTAssertEqual(h.bodies.count, 1, "close flushes what is queued")
        h.queue.add(who, .flag(key: "b", variationId: 1))
        h.queue.flush()
        XCTAssertEqual(h.bodies.count, 1)
    }
}
