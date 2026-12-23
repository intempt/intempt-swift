import XCTest

@testable import Intempt

/// The public flag and choose surface on a real `IntemptInstance`, over `MockSession`: which route
/// each call reaches, the default substitution and the transport settings. The evaluator's own
/// rules are in FlagsTests.swift, against closures.
final class FlagSurfaceTests: IntemptTestCase {

    private func instance(
        _ replies: [MockSession.Reply], fallback: MockSession.Reply = .status(500)
    ) throws -> (IntemptInstance, MockSession) {
        let session = MockSession(replies: replies, fallback: fallback)
        let sdk = try IntemptInstance.makeForTesting(
            store: defaults, databaseDirectory: tempDir,
            network: Network(session: session))
        return (sdk, session)
    }

    private func paths(_ session: MockSession) -> [String] {
        session.requests.compactMap { $0.url?.path }
    }

    private func detail(
        _ sdk: IntemptInstance, _ key: String = "k", default defaultValue: JSONValue = .string("fallback"),
        disableExposure: Bool = false
    ) -> FlagDetail? {
        let done = expectation(description: "variationDetail")
        var out: FlagDetail?
        sdk.variationDetail(key: key, defaultValue: defaultValue, disableExposure: disableExposure) {
            out = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        return out
    }

    func testAFlagReadIsOneChooseCallWithoutExposure() throws {
        let (sdk, session) = try instance([
            .json(200, #"{"flags":{"k":{"value":"B","variationId":4,"valueType":"string","reason":"targeted"}}}"#)
        ])
        let result = detail(sdk)
        XCTAssertEqual(paths(session), ["/v1/choose"])
        XCTAssertEqual(result?.value, .string("B"))
        XCTAssertEqual(result?.reason, .targeted)
        XCTAssertEqual(result?.variationId, 4)
        XCTAssertEqual(session.bodies.first?["names"] as? [String], ["k"])
        XCTAssertEqual(session.bodies.first?["exposure"] as? Bool, false)
        XCTAssertEqual(session.bodies.first?["sessionId"] as? String, sdk.getSessionId())
        XCTAssertEqual(
            session.requests.first?.value(forHTTPHeaderField: "Authorization"),
            "Source 0123456789abcdefghjkmnpq")
    }

    func testFlagAndChooseReadsTimeOutAfter2s() throws {
        let (sdk, session) = try instance([])
        _ = detail(sdk)
        let done = expectation(description: "choose")
        sdk.choose(names: ["hero"]) { _ in done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(session.requests.map(\.timeoutInterval), [2, 2])
    }

    func testAFailureReturnsTheDefaultWithTheErrorAndFiresTheHook() throws {
        let (sdk, _) = try instance([.status(401)])
        let calls = HookCalls()
        sdk.onFlagError = { calls.append($0) }
        let result = detail(sdk)
        XCTAssertEqual(result?.value, .string("fallback"))
        XCTAssertEqual(result?.reason, .error)
        XCTAssertEqual(result?.errorCode, .general)
        XCTAssertEqual(result?.error, FlagError(key: "k", kind: .auth, status: 401))
        XCTAssertEqual(calls.errors, [FlagError(key: "k", kind: .auth, status: 401)])
    }

    func testA404OnChooseIsAGeneralErrorNotAMissingFlag() throws {
        let (sdk, _) = try instance([.status(404)])
        let result = detail(sdk)
        XCTAssertEqual(result?.errorCode, .general)
        XCTAssertEqual(result?.error, FlagError(key: "k", kind: .badRequest, status: 404))
    }

    func testAKeyTheAnswerLeavesOutIsFlagNotFound() throws {
        let (sdk, _) = try instance([.json(200, #"{"flags":{}}"#)])
        XCTAssertEqual(detail(sdk)?.errorCode, .flagNotFound)
    }

    private static let served = MockSession.Reply.json(200, #"{"flags":{"k":{"value":true,"variationId":2}}}"#)

    /// Longer than the exposure queue's 1 s send interval.
    private func passTheSendInterval() {
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
    }

    func testAnOptedOutReadSendsNoExposure() throws {
        let (sdk, session) = try instance([Self.served], fallback: .status(202))
        sdk.optOut()

        XCTAssertEqual(detail(sdk, default: .bool(false))?.value, .bool(true))
        passTheSendInterval()

        XCTAssertEqual(paths(session), ["/v1/choose"])
    }

    func testOptOutDropsAnExposureStillQueued() throws {
        let (sdk, session) = try instance([Self.served], fallback: .status(202))
        _ = detail(sdk, default: .bool(false))

        sdk.optOut()
        sdk.optIn()
        passTheSendInterval()

        XCTAssertEqual(paths(session), ["/v1/choose"])
    }

    func testDisableExposureReadsThroughChooseAndSendsNoExposure() throws {
        let (sdk, session) = try instance(
            [.json(200, #"{"flags":{"k":{"value":true,"variationId":2}}}"#)], fallback: .status(202))
        let done = expectation(description: "boolVariation")
        var value: Bool?
        sdk.boolVariation(key: "k", defaultValue: false, disableExposure: true) {
            value = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(value, true)
        XCTAssertEqual(paths(session), ["/v1/choose"])
        XCTAssertEqual(session.bodies.first?["names"] as? [String], ["k"])
    }

    func testTypedReadsNeverCoerce() throws {
        let (sdk, _) = try instance([.json(200, #"{"flags":{"k":{"value":"true"}}}"#)])
        let done = expectation(description: "boolVariation")
        sdk.boolVariation(key: "k", defaultValue: false) {
            XCTAssertFalse($0)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testJsonVariationAcceptsAnArray() throws {
        let (sdk, _) = try instance([.json(200, #"{"flags":{"k":{"value":[1],"valueType":"json"}}}"#)])
        let done = expectation(description: "jsonVariation")
        sdk.jsonVariation(key: "k", defaultValue: .object([:])) {
            XCTAssertEqual($0, .array([.number(1)]))
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testAllFlagsAsksChooseWithoutNamesAndReadsTheMap() throws {
        let (sdk, session) = try instance(
            [.json(200, #"{"flags":{"a":{"value":true,"variationId":5}}}"#)], fallback: .status(202))
        let done = expectation(description: "allFlags")
        var values: FlagValues?
        sdk.allFlags {
            values = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(paths(session), ["/v1/choose"])
        XCTAssertNil(session.bodies.first?["names"])
        XCTAssertEqual(values?["a"], .bool(true))
    }

    func testChooseReadsChooseApiWithNames() throws {
        let (sdk, session) = try instance([
            .json(200, #"{"choices":[{"name":"hero","group":"home","body":{"t":1},"variantId":3}]}"#)
        ])
        let done = expectation(description: "choose")
        var choices: [Choice] = []
        sdk.choose(names: ["hero"]) {
            choices = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(paths(session), ["/v1/choose"])
        XCTAssertEqual(session.bodies.first?["names"] as? [String], ["hero"])
        XCTAssertEqual(
            (session.bodies.first?["identification"] as? [String: Any])?["profileId"] as? String,
            sdk.getProfileId())
        XCTAssertEqual(
            choices, [Choice(name: "hero", group: "home", body: .object(["t": .number(1)]), variantId: 3)])
    }
}

/// The URLSession reply mapped onto the flag reply kinds: the same table as intempt-node.
final class FlagTransportTests: XCTestCase {

    func testStatusesMapToTheirKinds() {
        let cases: [(HTTPOutcome, FlagError.Kind, Int?)] = [
            (.terminal(status: 400, body: nil), .badRequest, 400),
            (.terminal(status: 404, body: nil), .badRequest, 404),
            (.terminal(status: 401, body: nil), .auth, 401),
            (.terminal(status: 403, body: nil), .auth, 403),
            (.retryable(status: 408, retryAfter: nil), .timeout, 408),
            (.retryable(status: 429, retryAfter: nil), .server, 429),
            (.terminal(status: 501, body: nil), .server, 501),
            (.retryable(status: 503, retryAfter: nil), .server, 503),
            (.unanswered("timed out"), .timeout, nil),
            (.transport("offline"), .network, nil),
        ]
        for (outcome, kind, status) in cases {
            XCTAssertEqual(FlagTransport.reply(for: outcome), .failed(kind, status: status), "\(outcome)")
        }
        XCTAssertEqual(FlagTransport.reply(for: .success(nil)), .answered(nil))
    }
}
