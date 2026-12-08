import XCTest

@testable import Intempt

/// The cross-SDK flag surface, per `docs/SDK-API-CONTRACT.md` and intempt-node's flag evaluator.
///
/// The assertions that matter are the failure ones. A flag SDK is judged on what it returns when
/// the service is unreachable, not on the happy path.
final class FlagsTests: XCTestCase {

    // These strings are the WIRE vocabulary of audience-service `FlagValue.reason`; a raw value
    // edited to match the Swift case name would silently stop matching the server.
    func testReasonWireValues() {
        XCTAssertEqual(FlagReason.targeted.rawValue, "targeted")
        XCTAssertEqual(FlagReason.off.rawValue, "off")
        XCTAssertEqual(FlagReason.killed.rawValue, "killed")
        XCTAssertEqual(FlagReason.notTargeted.rawValue, "not_targeted")
        XCTAssertEqual(FlagReason.notInRollout.rawValue, "not_in_rollout")
        XCTAssertEqual(FlagReason.notClientSide.rawValue, "not_client_side")
        XCTAssertEqual(FlagErrorCode.flagNotFound.rawValue, "FLAG_NOT_FOUND")
        XCTAssertEqual(FlagErrorCode.typeMismatch.rawValue, "TYPE_MISMATCH")
        XCTAssertEqual(FlagErrorCode.targetingKeyMissing.rawValue, "TARGETING_KEY_MISSING")
        XCTAssertEqual(FlagErrorCode.general.rawValue, "GENERAL")
    }

    func testUnansweredIsNotOff() {
        // EXP-SERVE-001: a caller must be able to tell a deliberate off state from a request the
        // service did not answer.
        XCTAssertNotEqual(FlagReason.unanswered, FlagReason.off)
        XCTAssertNotEqual(FlagReason.unanswered, FlagReason.notTargeted)
    }

    func testAKeyTheServerWouldRefuseIsRejectedBeforeTheRoundTrip() {
        XCTAssertFalse(Flags.isValidKey("checkout.new"), "a dot is outside ^[a-zA-Z0-9_-]*$")
        XCTAssertFalse(Flags.isValidKey("new checkout"), "a space is outside it")
        XCTAssertFalse(Flags.isValidKey("pricing:cta"), "a colon is outside it")
        XCTAssertFalse(Flags.isValidKey("flag/one"), "a slash is outside it")
        XCTAssertFalse(Flags.isValidKey("café"), "the pattern is ASCII; é is not in it")
        XCTAssertFalse(Flags.isValidKey(""), "stricter than the server on purpose — * admits empty")
    }

    func testTheKeysIntegratorsActuallyWriteAreAccepted() {
        XCTAssertTrue(Flags.isValidKey("new_checkout"))
        XCTAssertTrue(Flags.isValidKey("pricing-cta"))
        XCTAssertTrue(Flags.isValidKey("Flag2"))
        XCTAssertTrue(Flags.isValidKey("_leading"))
        XCTAssertTrue(Flags.isValidKey("-leading"))
        XCTAssertTrue(Flags.isValidKey("a"))
    }
}

/// A scripted `/v1/choose` transport, exposure sink and clock. Every reply is delivered
/// synchronously unless `hold` is set, so a read's result is available when `detail` returns.
final class FakeFlagRemote {

    struct Call {
        let body: [String: Any]
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _exposed: [(who: ExposureQueue.Who, item: ExposureQueue.Item)] = []
    var replies: [FlagReply] = []
    var fallback: FlagReply = .failed(.server, status: 500)
    var hold = false
    private var held: [() -> Void] = []
    var now = Date(timeIntervalSince1970: 1_000_000)

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    var exposed: [(who: ExposureQueue.Who, item: ExposureQueue.Item)] {
        lock.lock()
        defer { lock.unlock() }
        return _exposed
    }

    func reply(_ replies: FlagReply...) {
        self.replies.append(contentsOf: replies)
    }

    /// A `/v1/choose` answer. A single entry (`{"key":"k",...}`) or `{"flags":[{"key":..},..]}` is
    /// rewritten to the answer's `flags` map keyed by flag; anything else is delivered as written,
    /// so the malformed-body tests stay malformed.
    static func ok(_ json: String) -> FlagReply {
        let raw = FlagReply.answered(Data(json.utf8))
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return raw }
        var entries: [[String: Any]]
        if let list = object["flags"] as? [[String: Any]] {
            entries = list
        } else if object["key"] is String {
            entries = [object]
        } else {
            return raw
        }
        var map: [String: Any] = [:]
        for var entry in entries {
            guard let key = entry.removeValue(forKey: "key") as? String else { continue }
            map[key] = entry
        }
        return .answered(try! JSONSerialization.data(withJSONObject: ["flags": map]))
    }

    func post(_ body: [String: Any], _ done: @escaping (FlagReply) -> Void) {
        lock.lock()
        _calls.append(Call(body: body))
        let reply = replies.isEmpty ? fallback : replies.removeFirst()
        let fire = { done(reply) }
        if hold { held.append(fire) }
        lock.unlock()
        if !hold { fire() }
    }

    func release() {
        lock.lock()
        let pending = held
        held = []
        hold = false
        lock.unlock()
        pending.forEach { $0() }
    }

    func deps(cacheMax: Int = Flags.cacheMax) -> Flags.Deps {
        Flags.Deps(
            device: "mobile",
            keyPrefix: "examplePrefix123",
            post: { [unowned self] body, done in self.post(body, done) },
            expose: { [unowned self] who, item in
                self.lock.lock()
                self._exposed.append((who, item))
                self.lock.unlock()
            },
            now: { [unowned self] in self.now },
            cacheMax: cacheMax)
    }
}

/// Written from the network callback's thread, read from the test thread.
final class HookCalls {
    private let lock = NSLock()
    private var _errors: [FlagError] = []

    var errors: [FlagError] {
        lock.lock()
        defer { lock.unlock() }
        return _errors
    }

    func append(_ error: FlagError) {
        lock.lock()
        _errors.append(error)
        lock.unlock()
    }
}

final class FlagLogSink: IntemptLogging {
    private let lock = NSLock()
    private var _lines: [(IntemptLogLevel, String)] = []
    var lines: [(IntemptLogLevel, String)] {
        lock.lock()
        defer { lock.unlock() }
        return _lines
    }
    func log(level: IntemptLogLevel, message: String) {
        lock.lock()
        _lines.append((level, message))
        lock.unlock()
    }
}

class FlagEvaluatorTestCase: XCTestCase {

    var remote: FakeFlagRemote!
    var hooks: HookCalls!
    var sink: FlagLogSink!

    override func setUp() {
        super.setUp()
        remote = FakeFlagRemote()
        hooks = HookCalls()
        sink = FlagLogSink()
        IntemptLogger.shared.addLogging(sink)
        IntemptLogger.shared.enable(.debug)
        IntemptLogger.shared.enable(.warning)
        IntemptLogger.shared.enable(.error)
    }

    override func tearDown() {
        IntemptLogger.shared.removeAllLogging()
        IntemptLogger.shared.disableAllLevels()
        super.tearDown()
    }

    func makeFlags(cacheMax: Int = Flags.cacheMax) -> Flags {
        let flags = Flags(deps: remote.deps(cacheMax: cacheMax))
        let hooks = self.hooks!
        flags.onFlagError = { hooks.append($0) }
        return flags
    }

    func detail(
        _ flags: Flags,
        _ key: String = "k",
        context: FlagContext = FlagContext(userId: "u-1"),
        sessionId: String? = "se-1",
        default defaultValue: JSONValue = .string("fallback"),
        disableExposure: Bool = false
    ) -> FlagDetail? {
        var out: FlagDetail?
        flags.detail(
            key: key, context: context, sessionId: sessionId, defaultValue: defaultValue,
            disableExposure: disableExposure
        ) { out = $0 }
        return out
    }

    func all(
        _ flags: Flags, context: FlagContext = FlagContext(userId: "u-1"), sessionId: String? = "se-1"
    ) -> FlagValues? {
        var out: FlagValues?
        flags.all(context: context, sessionId: sessionId) { out = $0 }
        return out
    }

    func warnings(containing text: String) -> Int {
        sink.lines.filter { $0.0 == .warning && $0.1.contains(text) }.count
    }
}

// MARK: - Single read (/v1/choose with one name)

final class FlagEvaluateTests: FlagEvaluatorTestCase {

    func testAReadIsOneChooseCallNamingThatKey() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"key":"k","value":true}"#))
        _ = detail(flags, context: FlagContext(userId: "u-1", profileId: "p-1"))

        XCTAssertEqual(remote.calls.count, 1)
        let body = remote.calls[0].body
        XCTAssertEqual(body["names"] as? [String], ["k"])
        XCTAssertEqual(body["sessionId"] as? String, "se-1")
        XCTAssertEqual(body["device"] as? String, "mobile")
        let identification = body["identification"] as? [String: Any]
        XCTAssertEqual(identification?["userId"] as? String, "u-1")
        XCTAssertEqual(identification?["profileId"] as? String, "p-1")
        XCTAssertNil(identification?["sourceId"], "the source is the token, not a body field")
        XCTAssertEqual(body["exposure"] as? Bool, false, "exposure goes to /v1/expose on read")
    }

    func testABlankSessionIdIsOmittedRatherThanSentEmpty() {
        let flags = makeFlags()
        _ = detail(flags, sessionId: "")
        XCTAssertNil(remote.calls.first?.body["sessionId"])
    }

    func testTheDefaultContextDerivesOnProfileIdNotUserId() {
        // EXP-ASSIGN-005: a context carrying only profileId must not smuggle a userId onto the
        // wire; the server buckets on USER when userId is present, so the person would re-bucket.
        let flags = makeFlags()
        _ = detail(flags, context: FlagContext(profileId: "p-1"))
        let identification = remote.calls.first?.body["identification"] as? [String: Any]
        XCTAssertEqual(identification?["profileId"] as? String, "p-1")
        XCTAssertNil(identification?["userId"])
    }

    func testAServedValueCarriesTheAnswerFields() {
        let flags = makeFlags()
        remote.reply(
            FakeFlagRemote.ok(
                #"{"key":"k","value":"B","variationId":42,"valueType":"string","reason":"targeted","rule":2,"variant":"blue"}"#
            )
        )
        let result = detail(flags)
        XCTAssertEqual(
            result,
            FlagDetail(
                value: .string("B"), reason: .targeted, variationId: 42, valueType: "string",
                rule: 2, variant: "blue"))
        XCTAssertTrue(hooks.errors.isEmpty)
    }

    func testAKilledFlagReturnsTheDefaultWithTheServersReason() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"key":"k","value":null,"valueType":"string","reason":"killed"}"#))
        let result = detail(flags)
        XCTAssertEqual(result?.value, .string("fallback"))
        XCTAssertEqual(result?.reason, .killed)
        XCTAssertNil(result?.errorCode, "an answered off state is not an error")
    }

    func testEveryServerReasonPassesThrough() {
        for reason in ["targeted", "not_targeted", "not_in_rollout", "off", "killed", "not_client_side"] {
            let flags = makeFlags()
            remote.reply(FakeFlagRemote.ok(#"{"key":"k","reason":"\#(reason)"}"#))
            XCTAssertEqual(detail(flags)?.reason.rawValue, reason)
        }
    }

    func testAMissingOrUnknownReasonReadsUnansweredNeverOff() {
        // F6 #4: an older server sends no reason and the SDK behaves as it did. SDK-local reasons
        // arriving on the wire are not trusted either.
        for body in [
            #"{"key":"k","value":true}"#, #"{"key":"k","value":true,"reason":"invented_later"}"#,
            #"{"key":"k","value":true,"reason":"cached"}"#, #"{"key":"k","value":true,"reason":"error"}"#,
            #"{"key":"k","value":true,"reason":7}"#,
        ] {
            let flags = makeFlags()
            remote.reply(FakeFlagRemote.ok(body))
            XCTAssertEqual(detail(flags, default: .bool(false))?.reason, .unanswered, body)
        }
    }

    func testAFieldOfTheWrongTypeIsDroppedNotTrusted() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"key":"k","value":1,"variationId":"42","rule":1.5,"variant":3}"#))
        let result = detail(flags, default: .number(0))
        XCTAssertEqual(result?.value, .number(1))
        XCTAssertNil(result?.variationId)
        XCTAssertNil(result?.rule)
        XCTAssertNil(result?.variant)
    }

    func testA404OnChooseIsAGeneralErrorNotAMissingFlag() {
        let flags = makeFlags()
        remote.reply(.failed(.badRequest, status: 404))
        let result = detail(flags)
        XCTAssertEqual(result?.value, .string("fallback"))
        XCTAssertEqual(result?.reason, .error)
        XCTAssertEqual(result?.errorCode, .general)
        XCTAssertEqual(result?.error, FlagError(key: "k", kind: .badRequest, status: 404))
        XCTAssertEqual(hooks.errors, [FlagError(key: "k", kind: .badRequest, status: 404)])
    }

    func testA500IsGeneralWithTheDefault() {
        let flags = makeFlags()
        remote.reply(.failed(.server, status: 500))
        let result = detail(flags)
        XCTAssertEqual(result?.value, .string("fallback"))
        XCTAssertEqual(result?.errorCode, .general)
        XCTAssertEqual(result?.error, FlagError(key: "k", kind: .server, status: 500))
    }

    func testAnUnreachableServiceIsANetworkError() {
        let flags = makeFlags()
        remote.reply(.failed(.network, status: nil))
        XCTAssertEqual(detail(flags)?.error, FlagError(key: "k", kind: .network, status: nil))
    }

    func testABodyThatIsNotAFlagValueIsAParseError() {
        for body in ["not json at all", "[1,2]", "\"k\"", ""] {
            let flags = makeFlags()
            remote.reply(FakeFlagRemote.ok(body))
            let result = detail(flags)
            XCTAssertEqual(result?.value, .string("fallback"), body)
            XCTAssertEqual(result?.error, FlagError(key: "k", kind: .parse, status: nil), body)
        }
    }

    /// S11: a key the platform's pattern refuses returns the default, never traps, never reaches
    /// the server, and warns once per key however often it is read.
    func testAnInvalidKeyIsFlagNotFoundWithoutARequestAndWarnsOnce() {
        let flags = makeFlags()
        for key in ["checkout.new", "checkout.new", "", "  "] {
            let result = detail(flags, key)
            XCTAssertEqual(result?.value, .string("fallback"))
            XCTAssertEqual(result?.reason, .error)
            XCTAssertEqual(result?.errorCode, .flagNotFound)
        }
        XCTAssertTrue(remote.calls.isEmpty)
        XCTAssertEqual(warnings(containing: "checkout.new"), 1)
        XCTAssertTrue(hooks.errors.isEmpty, "a caller mistake is not a failed request")
    }

    func testAContextNamingNoVisitorIsTargetingKeyMissing() {
        let cases: [FlagContext] = [FlagContext(), FlagContext(userId: " ")]
        for context in cases {
            let flags = makeFlags()
            let result = detail(flags, context: context)
            XCTAssertEqual(result?.errorCode, .targetingKeyMissing, "\(context)")
            XCTAssertEqual(result?.value, .string("fallback"))
        }
        XCTAssertTrue(remote.calls.isEmpty)
    }

    func testARejectedKeyLogsAnErrorOnceNamingThePrefixNeverTheSecret() {
        let flags = makeFlags()
        remote.reply(.failed(.auth, status: 401), .failed(.auth, status: 403))
        XCTAssertEqual(detail(flags)?.error, FlagError(key: "k", kind: .auth, status: 401))
        XCTAssertEqual(detail(flags)?.error, FlagError(key: "k", kind: .auth, status: 403))
        XCTAssertEqual(hooks.errors.map(\.kind), [.auth, .auth])
        let errors = sink.lines.filter { $0.0 == .error && $0.1.contains("examplePrefix123") }
        XCTAssertEqual(errors.count, 1, "\(sink.lines)")
    }
}

// MARK: - Typed reads (F30)

final class FlagTypeTests: FlagEvaluatorTestCase {

    private func read(_ body: String, default defaultValue: JSONValue) -> FlagDetail? {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(body))
        return detail(flags, default: defaultValue)
    }

    func testAValueOfAnotherTypeIsTheDefaultWithTypeMismatch() {
        let result = read(#"{"key":"k","value":"true","variationId":1}"#, default: .bool(false))
        XCTAssertEqual(result?.value, .bool(false), "never coerced: \"true\" is not true")
        XCTAssertEqual(result?.reason, .error)
        XCTAssertEqual(result?.errorCode, .typeMismatch)
        XCTAssertEqual(result?.variationId, 1)
    }

    func testTheDeclaredValueTypeDecidesWhenSent() {
        let result = read(#"{"key":"k","value":true,"valueType":"string"}"#, default: .bool(false))
        XCTAssertEqual(result?.errorCode, .typeMismatch)
        XCTAssertEqual(
            read(#"{"key":"k","value":true,"valueType":"boolean"}"#, default: .bool(false))?.value,
            .bool(true))
    }

    func testEachTypeAcceptsItsOwnValue() {
        XCTAssertEqual(read(#"{"key":"k","value":"x"}"#, default: .string(""))?.value, .string("x"))
        XCTAssertEqual(read(#"{"key":"k","value":2.5}"#, default: .number(0))?.value, .number(2.5))
        XCTAssertEqual(read(#"{"key":"k","value":true}"#, default: .bool(false))?.value, .bool(true))
        XCTAssertEqual(read(#"{"key":"k","value":1}"#, default: .bool(false))?.errorCode, .typeMismatch)
        XCTAssertEqual(read(#"{"key":"k","value":"1"}"#, default: .number(0))?.errorCode, .typeMismatch)
    }

    func testAnyJSONValueIsAJsonValueArraysIncluded() {
        XCTAssertEqual(
            read(#"{"key":"k","value":[1,2],"valueType":"json"}"#, default: .object([:]))?.value,
            .array([.number(1), .number(2)]))
        XCTAssertEqual(
            read(#"{"key":"k","value":"s"}"#, default: .array([]))?.value, .string("s"))
    }

    func testANullDefaultAcceptsAnyServedValue() {
        XCTAssertEqual(
            read(#"{"key":"k","value":"x","valueType":"string"}"#, default: .null)?.value, .string("x"))
    }
}

// MARK: - Deallocated mid-request

final class FlagDeallocationTests: FlagEvaluatorTestCase {

    private func released(
        _ read: (Flags, @escaping (FlagDetail) -> Void) -> Void
    ) -> FlagDetail? {
        var flags: Flags? = makeFlags()
        weak var weakFlags = flags
        var out: FlagDetail?
        remote.hold = true
        read(flags!) { out = $0 }
        flags = nil
        XCTAssertNil(weakFlags, "the test must actually deallocate Flags")
        remote.release()
        return out
    }

    private func read(_ flags: Flags, disableExposure: Bool, _ done: @escaping (FlagDetail) -> Void) {
        flags.detail(
            key: "k", context: FlagContext(userId: "u-1"), sessionId: "se-1",
            defaultValue: .string("fallback"), disableExposure: disableExposure, completion: done)
    }

    func testAReadStillCompletesWithAGeneralErrorWhenFlagsIsGone() {
        let result = released { read($0, disableExposure: false, $1) }
        XCTAssertEqual(result?.reason, .error)
        XCTAssertEqual(result?.errorCode, .general)
        XCTAssertEqual(result?.value, .string("fallback"))
    }

    func testAnUnexposedReadStillCompletesWithAGeneralErrorWhenFlagsIsGone() {
        let result = released { read($0, disableExposure: true, $1) }
        XCTAssertEqual(result?.reason, .error)
        XCTAssertEqual(result?.errorCode, .general)
    }

    func testAPrefetchStillCompletesWhenFlagsIsGone() {
        var flags: Flags? = makeFlags()
        var out: FlagValues?
        remote.hold = true
        flags!.all(context: FlagContext(userId: "u-1"), sessionId: "se-1") { out = $0 }
        flags = nil
        remote.release()
        XCTAssertNotNil(out, "the caller's completion must fire")
        XCTAssertEqual(out?.count, 0)
    }
}

// MARK: - disableExposure

final class FlagUnexposedReadTests: FlagEvaluatorTestCase {

    func testDisableExposureReadsTheValueAndQueuesNoExposure() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"flags":[{"key":"k","value":"B","variationId":3}]}"#))
        let result = detail(flags, disableExposure: true)

        XCTAssertEqual(remote.calls.count, 1)
        XCTAssertEqual(remote.calls[0].body["names"] as? [String], ["k"])
        XCTAssertEqual(result?.value, .string("B"))
        XCTAssertEqual(result?.variationId, 3)
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testAKeyTheAnswerLeavesOutIsFlagNotFound() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"flags":[{"key":"other","value":true}]}"#))
        let result = detail(flags, disableExposure: true)
        XCTAssertEqual(result?.errorCode, .flagNotFound)
        XCTAssertEqual(result?.value, .string("fallback"))
        XCTAssertNil(result?.error)
    }

    func testAFailedUnexposedReadNamesItsKey() {
        let flags = makeFlags()
        remote.reply(.failed(.server, status: 503))
        XCTAssertEqual(
            detail(flags, disableExposure: true)?.error, FlagError(key: "k", kind: .server, status: 503))
    }
}

// MARK: - Exposure on read

final class FlagExposureTests: FlagEvaluatorTestCase {

    private let served = FakeFlagRemote.ok(#"{"key":"k","value":"B","variationId":1,"reason":"targeted"}"#)

    func testAServedReadQueuesOneExposureForTheVisitorAndSession() {
        let flags = makeFlags()
        remote.reply(served)
        _ = detail(flags, context: FlagContext(userId: "u-1", profileId: "p-1"))
        XCTAssertEqual(remote.exposed.count, 1)
        XCTAssertEqual(remote.exposed[0].item, .flag(key: "k", variationId: 1))
        XCTAssertEqual(remote.exposed[0].who.userId, "u-1")
        XCTAssertEqual(remote.exposed[0].who.profileId, "p-1")
        XCTAssertEqual(remote.exposed[0].who.sessionId, "se-1")
    }

    func testAnAnswerWithoutAVariationIsNeverExposed() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"key":"k","value":"B"}"#))
        _ = detail(flags)
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testAnOffAnswerIsNeverExposed() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"key":"k","value":null,"variationId":1,"reason":"off"}"#))
        _ = detail(flags)
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testAMistypedReadIsNotExposedBecauseTheCallerNeverShowedTheVariation() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"key":"k","value":"true","variationId":1}"#))
        XCTAssertEqual(detail(flags, default: .bool(false))?.errorCode, .typeMismatch)
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testACachedFallbackQueuesNoSecondExposure() {
        let flags = makeFlags()
        remote.reply(served, .failed(.server, status: 500))
        _ = detail(flags)
        let before = remote.exposed.count
        XCTAssertEqual(detail(flags)?.reason, .cached)
        XCTAssertEqual(remote.exposed.count, before, "a cached fallback is not a fresh read")
    }
}

// MARK: - Last-known answers (F15)

final class FlagCacheTests: FlagEvaluatorTestCase {

    private let served = FakeFlagRemote.ok(#"{"key":"k","value":"B","variationId":1,"reason":"targeted"}"#)

    func testEveryReadAsksTheServer() {
        let flags = makeFlags()
        remote.reply(served, served)
        _ = detail(flags)
        _ = detail(flags)
        XCTAssertEqual(remote.calls.count, 2, "there is no downloaded store to answer from")
    }

    func testTheCacheIsPerPerson() {
        let flags = makeFlags()
        remote.reply(served, .failed(.server, status: 500), .failed(.server, status: 500))
        _ = detail(flags, context: FlagContext(profileId: "p-1"))
        XCTAssertEqual(detail(flags, context: FlagContext(profileId: "p-1"))?.reason, .cached)
        XCTAssertEqual(
            detail(flags, context: FlagContext(profileId: "p-2"))?.value, .string("fallback"),
            "another person's last answer is never served")
    }

    func testARecoverableFailureServesTheLastKnownValueAsCached() {
        for failure: FlagReply in [
            .failed(.server, status: 500), .failed(.timeout, status: nil), .failed(.network, status: nil),
            FakeFlagRemote.ok("garbage"),
        ] {
            let flags = makeFlags()
            remote.reply(served, failure)
            _ = detail(flags)
            let result = detail(flags)
            XCTAssertEqual(result?.value, .string("B"), "\(failure)")
            XCTAssertEqual(result?.reason, .cached, "\(failure)")
            XCTAssertEqual(result?.variationId, 1)
        }
    }

    func testAnAuthFailureIsNotServedFromTheCache() {
        let flags = makeFlags()
        remote.reply(served, .failed(.auth, status: 401))
        _ = detail(flags)
        XCTAssertEqual(detail(flags)?.value, .string("fallback"))
    }

    func testADeletedFlagNeverComesBackFromTheCache() {
        let flags = makeFlags()
        remote.reply(
            served, FakeFlagRemote.ok(#"{"flags":[{"key":"other","value":1}]}"#), .failed(.server, status: 500)
        )
        _ = detail(flags)
        XCTAssertEqual(detail(flags)?.errorCode, .flagNotFound)
        XCTAssertEqual(detail(flags)?.value, .string("fallback"), "the answer without it forgot it")
    }

    func testAnOffAnswerIsForgotten() {
        let flags = makeFlags()
        remote.reply(
            served, FakeFlagRemote.ok(#"{"key":"k","value":null,"reason":"off"}"#),
            .failed(.server, status: 500))
        _ = detail(flags)
        _ = detail(flags)
        XCTAssertEqual(detail(flags)?.value, .string("fallback"))
    }

    func testTheLastKnownValueExpiresAfter24h() {
        let flags = makeFlags()
        remote.reply(served, .failed(.server, status: 500))
        _ = detail(flags)
        remote.now += Flags.cacheTTL + 1
        XCTAssertEqual(detail(flags)?.value, .string("fallback"))
    }

    func testTheCacheDropsItsOldestEntryWhenFull() {
        let flags = makeFlags(cacheMax: 2)
        for key in ["a", "b", "c"] {
            remote.reply(FakeFlagRemote.ok(#"{"key":"\#(key)","value":"\#(key)"}"#))
            _ = detail(flags, key)
            remote.now += 1
        }
        XCTAssertEqual(flags.cacheCount, 2)
        XCTAssertEqual(detail(flags, "a")?.value, .string("fallback"), "a was the oldest")
        XCTAssertEqual(detail(flags, "c")?.value, .string("c"))
    }
}

// MARK: - Prefetch (/v1/choose without names; exposure on read)

final class FlagPrefetchTests: FlagEvaluatorTestCase {

    private let twoServed = FakeFlagRemote.ok(
        #"{"flags":[{"key":"a","value":true,"variationId":11},{"key":"b","value":"x","variationId":12},{"key":"off","value":null,"reason":"off"},{"key":"bare","value":1}]}"#
    )

    func testAllFlagsIsOneChooseCallThatNamesNoKeyAndRecordsNothing() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)

        XCTAssertEqual(remote.calls.count, 1)
        let body = remote.calls[0].body
        XCTAssertNil(body["names"], "absent returns every served flag; [] would filter to none")
        XCTAssertEqual(body["exposure"] as? Bool, false)
        XCTAssertEqual((body["identification"] as? [String: Any])?["userId"] as? String, "u-1")
        XCTAssertEqual(Set(values?.keys ?? []), ["a", "b", "bare"], "nothing served is not a value")
        XCTAssertEqual(values?.count, 3)
        XCTAssertTrue(remote.exposed.isEmpty, "listing keys reads no value")
    }

    func testTheFirstReadOfAServedKeyExposesItOnce() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)

        XCTAssertEqual(values?["a"], .bool(true))
        XCTAssertEqual(values?["a"], .bool(true))
        let exposes = remote.exposed
        XCTAssertEqual(exposes.count, 1)
        XCTAssertEqual(exposes[0].item, .flag(key: "a", variationId: 11))
        XCTAssertEqual(exposes[0].who.sessionId, "se-1")
        XCTAssertEqual(exposes[0].who.userId, "u-1")
    }

    func testAKeyWithoutAVariationOrValueIsNeverExposed() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)
        XCTAssertEqual(values?["bare"], .number(1))
        XCTAssertNil(values?["off"])
        XCTAssertNil(values?["missing"])
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testEachMapExposesItsOwnFirstRead() {
        let flags = makeFlags()
        remote.reply(twoServed, twoServed)
        _ = all(flags)?["a"]
        _ = all(flags)?["a"]
        XCTAssertEqual(remote.exposed.count, 2)
    }

    func testDictionaryExposesEveryServedKey() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)
        XCTAssertEqual(values?.dictionary.count, 3)
        XCTAssertEqual(
            Set(
                remote.exposed.compactMap { e -> String? in
                    if case .flag(let key, _) = e.item { return key }
                    return nil
                }), ["a", "b"])
        _ = values?["b"]
        XCTAssertEqual(remote.exposed.count, 2)
    }

    // A bridge (React Native) cannot hand JS a map that notices being read, so it copies the
    // values without exposing and calls expose(_:) for each key JS actually reads (PLAN §7 item 5).

    func testPeekAndSnapshotReadValuesWithoutExposing() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)

        XCTAssertEqual(values?.peek("a"), .bool(true))
        XCTAssertEqual(values?.peek("bare"), .number(1))
        XCTAssertNil(values?.peek("off"))
        XCTAssertNil(values?.peek("missing"))
        XCTAssertEqual(values?.snapshot(), ["a": .bool(true), "b": .string("x"), "bare": .number(1)])
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testAPeekLeavesTheFirstReadToExpose() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)
        _ = values?.peek("a")
        _ = values?.snapshot()
        _ = values?["a"]
        XCTAssertEqual(remote.exposed.map(\.item), [.flag(key: "a", variationId: 11)])
    }

    func testExposeSendsTheServedVariationOnceAndSharesTheReadsDedup() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)

        values?.expose("b")
        values?.expose("b")
        XCTAssertEqual(remote.exposed.count, 1, "expose alone records, with no read")
        _ = values?["b"]
        _ = values?.dictionary
        let exposes = remote.exposed
        XCTAssertEqual(
            exposes.map(\.item), [.flag(key: "b", variationId: 12), .flag(key: "a", variationId: 11)])
        XCTAssertEqual(exposes.first?.who.sessionId, "se-1")
    }

    func testExposeAfterAReadSendsNothingMore() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)
        _ = values?["a"]
        values?.expose("a")
        XCTAssertEqual(remote.exposed.count, 1)
    }

    func testExposeOfAKeyNotServedWithAVariationSendsNothing() {
        let flags = makeFlags()
        remote.reply(twoServed)
        let values = all(flags)
        values?.expose("missing")
        values?.expose("off")
        values?.expose("bare")
        values?.expose("")
        XCTAssertTrue(remote.exposed.isEmpty)
    }

    func testAFailureIsAnEmptyMapReportedWithNoKey() {
        let flags = makeFlags()
        remote.reply(.failed(.server, status: 500))
        XCTAssertEqual(all(flags)?.isEmpty, true)
        XCTAssertEqual(hooks.errors, [FlagError(key: nil, kind: .server, status: 500)])
    }

    func testAReplyWithoutAFlagsMapIsAParseError() {
        let flags = makeFlags()
        remote.reply(FakeFlagRemote.ok(#"{"choices":[]}"#))
        XCTAssertEqual(all(flags)?.isEmpty, true)
        XCTAssertEqual(hooks.errors, [FlagError(key: nil, kind: .parse, status: nil)])
    }

    func testAContextNamingNoVisitorAsksNothing() {
        let flags = makeFlags()
        XCTAssertEqual(all(flags, context: FlagContext())?.isEmpty, true)
        XCTAssertTrue(remote.calls.isEmpty)
    }
}
