import XCTest

@testable import Intempt

/// One test per public method, plus the gating invariants.
final class IntemptInstanceTests: XCTestCase {

    private var tmp: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var sdk: IntemptInstance!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("inst-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        suite = "intempt-inst-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        sdk = try IntemptInstance.makeForTesting(store: defaults, databaseDirectory: tmp)
    }

    override func tearDownWithError() throws {
        sdk = nil
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tmp)
        IntemptInstance.removeAllInstances()
        try super.tearDownWithError()
    }

    // MARK: - Opt-out across launches

    /// The same store, directory and instance name is what a relaunched app sees.
    private func relaunch(_ name: String) throws -> IntemptInstance {
        try IntemptInstance.makeForTesting(instanceName: name, store: defaults, databaseDirectory: tmp)
    }

    func testOptOutSurvivesRestart() throws {
        try relaunch("p").optOut()

        let second = try relaunch("p")

        XCTAssertTrue(second.hasOptedOut())
        XCTAssertFalse(second.track(eventTitle: "after-restart"))
        XCTAssertEqual(second.queuedEventCount(), 0)
    }

    func testRestartedOptedOutInstanceQueuesNoSessionStart() throws {
        try relaunch("s").optOut()

        let second = try relaunch("s")
        second.automaticEvents = AutomaticEventOptions(sessions: true)

        XCTAssertFalse(second.track(eventTitle: "after-restart"))
        XCTAssertEqual(second.queuedEventCount(), 0)
    }

    func testConsentRejectSurvivesRestart() throws {
        try relaunch("c").consent(action: .reject, validUntil: 0)

        XCTAssertTrue(try relaunch("c").hasOptedOut())
    }

    func testOptInIsRememberedAfterRestart() throws {
        let first = try relaunch("i")
        first.optOut()
        first.optIn()

        XCTAssertFalse(try relaunch("i").hasOptedOut())
    }

    func testLogOutAndResetKeepTheOptOut() throws {
        let first = try relaunch("l")
        first.optOut()
        first.logOut()
        first.reset()

        XCTAssertTrue(try relaunch("l").hasOptedOut())
    }

    func testOptOutIsPerInstance() throws {
        try relaunch("a").optOut()

        XCTAssertFalse(try relaunch("b").hasOptedOut())
    }

    // MARK: - initialize

    /// A second initialize with a different geolocation flag used to return the cached
    /// instance with the old value, no throw and no log — so "initialise at launch,
    /// initialise again after the consent banner" left collection on with no signal at all.
    /// The instance still wins, deliberately, but the mismatch is now recorded and readable.
    func testSecondInitializeKeepsTheFirstGeolocationChoiceAndIsInspectable() throws {
        let first = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq",
            instanceName: "geo-cache", useIPAddressForGeolocation: true)
        XCTAssertTrue(first.useIPAddressForGeolocation)

        let second = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq",
            instanceName: "geo-cache", useIPAddressForGeolocation: false)

        XCTAssertTrue(second === first, "initialize stays idempotent")
        // The value a caller can read back must be the one actually in force, not the one
        // they last asked for. Without the stored property this is unanswerable from outside,
        // which is what made the silent drop invisible.
        XCTAssertTrue(
            second.useIPAddressForGeolocation,
            "the first value stands; a caller can see which one won")
    }

    /// The wiring, not the enum. `?ip=0` appeared in exactly one assertion repo-wide — on the
    /// bare `Endpoint` case — so both forwarding arguments inside `initialize` were untested:
    /// hardcoding either to `true` left all 310 tests green while a customer's `false` was
    /// silently ignored. That is the opt-out failing open, which is the direction that matters.
    func testInitializeForwardsTheGeolocationChoiceToTheInstance() throws {
        let off = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq",
            instanceName: "geo-off", useIPAddressForGeolocation: false)
        let on = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq",
            instanceName: "geo-on", useIPAddressForGeolocation: true)

        XCTAssertFalse(
            off.useIPAddressForGeolocation,
            "a customer asking to decline must reach the instance, not be defaulted back on")
        XCTAssertTrue(on.useIPAddressForGeolocation)
        // Asserting the difference as well, so neither branch can be satisfied by a constant.
        XCTAssertNotEqual(off.useIPAddressForGeolocation, on.useIPAddressForGeolocation)

        // And the WIRE, which is a separate forwarding argument. The property above and the
        // Flush construction are fed independently; an earlier version of this test asserted
        // only the property, so hardcoding the Flush argument left all 311 tests green while
        // every request still carried `?ip=1`. The URL is the thing a customer's opt-out has
        // to reach.
        XCTAssertTrue(
            off.flusher.trackEndpoint.path.contains("ip=0"),
            "declining must reach the request URL, not just the instance property")
        XCTAssertTrue(on.flusher.trackEndpoint.path.contains("ip=1"))
    }

    func testInitializeRejectsAMalformedSourceToken() {
        for bad in ["", "short", "0123456789ABCDEFGHJKMNPQ", "0123456789abcdefghjkmnpu", "0123456789abcdefghjkmnpq1"] {
            XCTAssertThrowsError(
                try IntemptInstance.initialize(
                    token: bad, instanceName: "bad-\(UUID().uuidString)"),
                "token \"\(bad)\" must be rejected"
            ) {
                guard case .malformedSourceToken = $0 as? IntemptError else {
                    return XCTFail("expected malformedSourceToken, got \($0)")
                }
            }
        }
    }

    func testInitializeIsIdempotentPerName() throws {
        let a = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq",
            instanceName: "same")
        let b = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq",
            instanceName: "same")
        XCTAssertTrue(a === b)
    }

    /// Regression for the old SDK's five unsafe check-then-create singletons.
    func testConcurrentInitializeReturnsOneInstance() {
        let name = "race-\(UUID().uuidString)"
        var ids = Set<ObjectIdentifier>()
        let lock = NSLock()
        let group = DispatchGroup()
        for _ in 0..<100 {
            group.enter()
            DispatchQueue.global().async {
                if let i = try? IntemptInstance.initialize(
                    token: "0123456789abcdefghjkmnpq",
                    instanceName: name)
                {
                    lock.lock()
                    ids.insert(ObjectIdentifier(i))
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(ids.count, 1, "concurrent initialize must yield exactly one instance")
    }

    func testMainInstanceAndNamedLookup() throws {
        _ = try IntemptInstance.initialize(
            token: "0123456789abcdefghjkmnpq")
        XCTAssertNotNil(IntemptInstance.mainInstance())
        XCTAssertNotNil(IntemptInstance.instance(named: "default"))
        XCTAssertNil(IntemptInstance.instance(named: "nope"))
    }

    // MARK: - Tracking entry points (one test each)

    func testTrack() {
        XCTAssertTrue(sdk.track(eventTitle: "Checkout", data: ["v": 1]))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    func testIdentify() {
        XCTAssertTrue(sdk.identify(userId: "u1", userAttributes: ["plan": "pro"]))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    func testGroup() {
        XCTAssertTrue(sdk.group(accountId: "acc1", accountAttributes: ["seats": 10]))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    func testRecord() {
        XCTAssertTrue(
            sdk.record(
                eventTitle: "Signup", userId: "u1", accountId: "acc1",
                userAttributes: ["role": "admin"], accountAttributes: ["seats": 5]))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    func testProductAdd() {
        XCTAssertTrue(sdk.productAdd(productId: "sku1", quantity: 2))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    func testProductView() {
        XCTAssertTrue(sdk.productView(productId: "sku1"))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    func testProductOrderedEnqueuesOnePerProduct() {
        XCTAssertTrue(
            sdk.productOrdered(products: [("sku1", 1), ("sku2", 3), ("sku3", 2)]))
        XCTAssertEqual(sdk.queuedEventCount(), 3)
    }

    // MARK: - Identity accessors

    func testProfileIdAndSessionIdAreStable() {
        XCTAssertTrue(sdk.getProfileId().hasPrefix("pr_"))
        XCTAssertEqual(sdk.getProfileId(), sdk.getProfileId())
        XCTAssertEqual(sdk.getSessionId(), sdk.getSessionId())
        XCTAssertFalse(sdk.sdkVersion.isEmpty)
    }

    // MARK: - Opt out / in

    func testOptOutStopsCollection() {
        sdk.optOut()
        XCTAssertTrue(sdk.hasOptedOut())
        XCTAssertFalse(sdk.isOptedIn())
        XCTAssertFalse(sdk.track(eventTitle: "blocked"))
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    /// intemptjs only sets a flag, leaving queued events to upload after the
    /// user has objected. A purge is required.
    func testOptOutPurgesAlreadyQueuedEvents() {
        sdk.track(eventTitle: "a")
        sdk.track(eventTitle: "b")
        sdk.identify(userId: "u1")
        XCTAssertEqual(sdk.queuedEventCount(), 3)

        sdk.optOut()

        XCTAssertEqual(sdk.queuedEventCount(), 0, "opt-out must discard collected data")
    }

    func testOptOutRotatesIdentity() {
        let before = sdk.getProfileId()
        sdk.optOut()
        XCTAssertNotEqual(sdk.getProfileId(), before)
    }

    func testOptInResumesCollection() {
        sdk.optOut()
        sdk.optIn()
        XCTAssertTrue(sdk.isOptedIn())
        XCTAssertTrue(sdk.track(eventTitle: "allowed"))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    /// Every mutating entry point must respect the gate, not just track().
    func testOptOutGatesEverySurface() {
        sdk.optOut()
        XCTAssertFalse(sdk.track(eventTitle: "x"))
        XCTAssertFalse(sdk.identify(userId: "u"))
        XCTAssertFalse(sdk.group(accountId: "a"))
        XCTAssertFalse(sdk.record(eventTitle: "r", userId: "u"))
        XCTAssertFalse(sdk.productAdd(productId: "s", quantity: 1))
        XCTAssertFalse(sdk.productView(productId: "s"))
        XCTAssertFalse(sdk.productOrdered(products: [("s", 1)]))
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    // MARK: - Consent (F-42)

    /// The old SDK recorded the answer and gated nothing.
    func testConsentRejectGatesAndPurges() {
        sdk.track(eventTitle: "before")
        sdk.track(eventTitle: "also-before")
        XCTAssertEqual(sdk.queuedEventCount(), 2)

        XCTAssertTrue(sdk.consent(action: .reject, validUntil: 0))

        XCTAssertTrue(sdk.hasOptedOut(), "reject must gate collection")
        XCTAssertEqual(sdk.queuedEventCount(), 0, "reject must purge queued events")
        XCTAssertFalse(sdk.track(eventTitle: "after"), "further capture must be refused")
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    func testConsentAcceptOptsIn() {
        sdk.optOut()
        XCTAssertTrue(sdk.consent(action: .accept, validUntil: 0))
        XCTAssertTrue(sdk.isOptedIn())
        XCTAssertTrue(sdk.track(eventTitle: "allowed"))
    }

    /// A withdrawal must reach the server even though collection has stopped,
    /// and it goes to its own store, not the /track queue.
    func testConsentIsStoredSeparatelyAndSurvivesOptOut() {
        XCTAssertTrue(sdk.consent(action: .reject, validUntil: 0))
        XCTAssertEqual(sdk.queuedConsentCount(), 1, "the consent record itself must persist")
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    func testConsentCarriesPlatformSource() throws {
        sdk.consent(action: .accept, validUntil: 123, email: "a@b.com", category: "marketing")
        let rows = sdk.db.read(.consents, limit: 1)
        let payload = try XCTUnwrap(
            JSONHandler.deserializeData(rows[0].data) as? [String: Any])
        XCTAssertEqual(payload["source"] as? String, IntemptInstance.platformName)
        XCTAssertNotEqual(payload["source"] as? String, "web")
        XCTAssertEqual(payload["email"] as? String, "a@b.com")
        XCTAssertEqual(payload["category"] as? String, "marketing")
    }

    /// INT-5956: the stored record carries the absolute expiry in epoch ms,
    /// as an integer, not the raw duration.
    func testConsentSendsTheExpiryAsEpochMilliseconds() throws {
        let before = Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
        sdk.consent(action: .accept, validUntil: 31_536_000)
        sdk.consent(action: .reject, validUntil: 0)
        let after = Int64((Date().timeIntervalSince1970 * 1000).rounded(.up))

        let rows = sdk.db.read(.consents, limit: 2)
        XCTAssertEqual(rows.count, 2)

        let accept = try XCTUnwrap(JSONHandler.deserializeData(rows[0].data) as? [String: Any])
        let acceptExpiry = try XCTUnwrap((accept["validUntil"] as? NSNumber)?.int64Value)
        XCTAssertGreaterThanOrEqual(acceptExpiry, before + 31_536_000_000)
        XCTAssertLessThanOrEqual(acceptExpiry, after + 31_536_000_000)

        let reject = try XCTUnwrap(JSONHandler.deserializeData(rows[1].data) as? [String: Any])
        let rejectExpiry = try XCTUnwrap((reject["validUntil"] as? NSNumber)?.int64Value)
        XCTAssertGreaterThanOrEqual(rejectExpiry, before, "a withdrawal expires now, not in 1970")
        XCTAssertLessThanOrEqual(rejectExpiry, after)

        let wire = String(decoding: rows[1].data, as: UTF8.self)
        XCTAssertTrue(
            wire.contains("\"validUntil\":\(rejectExpiry)"),
            "an integer on the wire, not 1.7e12 or a fraction: \(wire)")
    }

    // MARK: - logOut / reset

    func testLogOutRotatesProfileButKeepsQueue() {
        sdk.track(eventTitle: "a")
        let before = sdk.getProfileId()
        sdk.logOut()
        XCTAssertNotEqual(sdk.getProfileId(), before)
        XCTAssertEqual(sdk.queuedEventCount(), 1, "logOut is not a purge")
    }

    func testResetRotatesProfileAndClearsQueue() {
        sdk.track(eventTitle: "a")
        let before = sdk.getProfileId()
        sdk.reset()
        XCTAssertNotEqual(sdk.getProfileId(), before)
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    // MARK: - Validation at the boundary

    func testInvalidPropertyValueIsRejected() {
        XCTAssertFalse(
            sdk.track(eventTitle: "bad", data: ["v": Double.nan]),
            "NaN must be refused at the entry point")
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    func testNestedInvalidPropertyValueIsRejected() {
        let nested: [String: IntemptType] = ["outer": ["inner": Double.nan] as [String: IntemptType]]
        XCTAssertFalse(sdk.track(eventTitle: "bad", data: nested))
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    func testValidDateAndURLAreAccepted() {
        XCTAssertTrue(
            sdk.track(eventTitle: "ok", data: ["at": Date(), "url": URL(string: "https://x.com")!]))
        XCTAssertEqual(sdk.queuedEventCount(), 1)
    }

    // MARK: - Queue ceiling

    func testQueueIsTrimmedToCeiling() {
        // Cheaper than 5000 real events: insert directly, then trim via a track.
        for i in 0..<(QueueConstants.maxQueueSize + 10) {
            sdk.db.insert(.events, data: Data("row-\(i)".utf8))
        }
        sdk.track(eventTitle: "triggers-trim")
        XCTAssertLessThanOrEqual(
            sdk.queuedEventCount(), QueueConstants.maxQueueSize,
            "queue must not grow past the ceiling")
    }

    // MARK: - Persistence

    func testQueuedEventsSurviveInstanceRecreation() throws {
        sdk.track(eventTitle: "persisted")
        let name = sdk.instanceName
        sdk = nil

        let reopened = try IntemptInstance.makeForTesting(
            instanceName: name, store: defaults, databaseDirectory: tmp)
        XCTAssertEqual(reopened.queuedEventCount(), 1)
    }

    // MARK: - Concurrency

    func testConcurrentTrackingLosesNothing() {
        let group = DispatchGroup()
        for i in 0..<300 {
            group.enter()
            DispatchQueue.global().async {
                self.sdk.track(eventTitle: "e-\(i)")
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(sdk.queuedEventCount(), 300)
    }

    func testConcurrentTrackAndOptOutDoesNotCrash() {
        let group = DispatchGroup()
        for i in 0..<200 {
            group.enter()
            DispatchQueue.global().async {
                if i % 20 == 0 { self.sdk.optOut() } else { self.sdk.track(eventTitle: "e") }
                group.leave()
            }
        }
        group.wait()
        XCTAssertTrue(sdk.hasOptedOut())
    }

    // MARK: - Flag context (INT-7453)

    /// A caller-supplied FlagContext used to replace the stored identity wholesale, so a
    /// `{userId}` or empty context reached the server with no profileId: the empty one got a 400
    /// and resolved to the default. Android merges `context.profileId ?: storage.getProfileId()`.
    private func flagSDK() throws -> (IntemptInstance, MockSession) {
        let session = MockSession(replies: [.json(200, #"{"choices":[]}"#)], fallback: .status(500))
        let instance = try IntemptInstance.makeForTesting(
            store: defaults, databaseDirectory: tmp,
            network: Network(session: session, host: "example.invalid"))
        return (instance, session)
    }

    private func identification(_ session: MockSession) -> [String: Any]? {
        session.bodies.compactMap { $0["identification"] as? [String: Any] }.first
    }

    private func variation(_ instance: IntemptInstance, context: FlagContext) {
        let done = expectation(description: "variation")
        instance.variation(key: "k", context: context, defaultValue: .null) { _ in done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testAUserIdContextStillCarriesTheStoredProfileId() throws {
        let (instance, session) = try flagSDK()
        variation(instance, context: FlagContext(userId: "u-1"))
        let id = identification(session)
        XCTAssertEqual(id?["profileId"] as? String, instance.getProfileId())
        XCTAssertEqual(id?["userId"] as? String, "u-1")
    }

    func testAnEmptyContextCarriesTheStoredProfileIdAndNoUserId() throws {
        let (instance, session) = try flagSDK()
        variation(instance, context: FlagContext())
        let id = identification(session)
        XCTAssertEqual(id?["profileId"] as? String, instance.getProfileId())
        XCTAssertNil(id?["userId"])
    }

    func testAnEmptyProfileIdIsTreatedAsMissing() throws {
        let (instance, session) = try flagSDK()
        variation(instance, context: FlagContext(userId: "u-1", profileId: ""))
        XCTAssertEqual(identification(session)?["profileId"] as? String, instance.getProfileId())
    }

    func testAnExplicitProfileIdIsKept() throws {
        let (instance, session) = try flagSDK()
        variation(instance, context: FlagContext(profileId: "p-x"))
        XCTAssertEqual(identification(session)?["profileId"] as? String, "p-x")
    }

    func testAllFlagsWithAUserIdContextCarriesTheStoredProfileId() throws {
        let (instance, session) = try flagSDK()
        let done = expectation(description: "allFlags")
        instance.allFlags(context: FlagContext(userId: "u-1")) { _ in done.fulfill() }
        wait(for: [done], timeout: 2)
        let id = identification(session)
        XCTAssertEqual(id?["profileId"] as? String, instance.getProfileId())
        XCTAssertEqual(id?["userId"] as? String, "u-1")
    }
}
