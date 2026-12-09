import Foundation

/// Feature flags read from the `flags` map of `POST /v1/choose` (plan.md Decisions 6 Dec item 30),
/// the client half of intempt-node's flag evaluator (`src/flag-evaluator.ts`). The request always
/// carries `exposure: false`; the exposure is queued here when app code reads the value.
///
/// F33: this file and `FlagValues.swift` import Foundation only. The transport is injected
/// (`Flags.Deps`), so nothing here reaches tracking, the queue or URLSession.
///
/// Rules carried over from `docs/SDK-API-CONTRACT.md`: `defaultValue` is required and is what the
/// caller receives on any failure; no flag call throws or traps (S11); evaluation is remote, and the
/// only local state is the in-memory last-known answer (F15), not a downloaded flag store.

/// Why an evaluation returned the value it did.
///
/// The wire reasons are the server's `FlagValue.reason`, passed through (F6). `cached`,
/// `unanswered` and `error` are SDK-local. `unanswered` is an answer without a reason this SDK
/// knows; Node maps that to `off`, this SDK keeps it distinct because aliasing it onto `.off` is
/// the collapse `EXP-SERVE-001` forbids (F6 #4: an older server behaves as before).
public enum FlagReason: String, Sendable, Equatable {
    case targeted
    case holdout
    case notTargeted = "not_targeted"
    case notInRollout = "not_in_rollout"
    case off
    case killed
    case notClientSide = "not_client_side"
    /// The read failed and the last-known value (at most 24 h old, from this process) was served instead (F15).
    case cached
    case unanswered
    case error

    /// SDK-local reasons arriving on the wire are not trusted as answers.
    static func wire(_ raw: String?) -> FlagReason {
        guard let raw, let reason = FlagReason(rawValue: raw) else { return .unanswered }
        switch reason {
        case .cached, .unanswered, .error: return .unanswered
        default: return reason
        }
    }
}

/// OpenFeature error codes, set with `reason == .error` when the default came back for a known
/// cause (S11, F30).
public enum FlagErrorCode: String, Sendable, Equatable {
    case flagNotFound = "FLAG_NOT_FOUND"
    case typeMismatch = "TYPE_MISMATCH"
    case targetingKeyMissing = "TARGETING_KEY_MISSING"
    case general = "GENERAL"
}

/// Why a flag request failed (INT-7454). The caller still receives its default value.
public struct FlagError: Error, Sendable, Equatable {

    public enum Kind: String, Sendable, Equatable {
        /// 401 or 403: the source token is wrong.
        case auth
        /// Any other 4xx except 408 and 429, or a request the SDK could not build.
        case badRequest = "bad_request"
        /// 5xx, or 429: the service's capacity, not the caller's request.
        case server
        /// 408, or a request sent and never answered.
        case timeout
        /// The request never reached the service.
        case network
        /// A 2xx whose body is not the evaluation response.
        case parse
    }

    /// Nil for `allFlags`, which names no key.
    public let key: String?
    public let kind: Kind
    public let status: Int?
}

/// Who is being evaluated.
///
/// `profileId` is the device identifier the SDK already holds. It is present before and after a
/// person signs in, which is what keeps their assignment stable across the transition — deriving
/// on the user id instead re-buckets them mid-session.
public struct FlagContext: Sendable, Equatable {
    public let userId: String?
    public let profileId: String?

    public init(userId: String? = nil, profileId: String? = nil) {
        self.userId = userId
        self.profileId = profileId
    }
}

/// What `variationDetail` returns: the value the caller should use (their default when nothing
/// was served), why, and the served variation's details when the server sent them.
public struct FlagDetail: Sendable, Equatable {
    public let value: JSONValue
    public let reason: FlagReason
    /// Set only with `reason == .error`.
    public let errorCode: FlagErrorCode?
    /// Set only when a request failed.
    public let error: FlagError?
    public let variationId: Int?
    /// The flag's declared type: `boolean`, `string`, `number` or `json`.
    public let valueType: String?
    /// The matched rule's 1-based position; 0 when a shipped flag served everyone.
    public let rule: Int?
    /// The served variant's name.
    public let variant: String?

    init(
        value: JSONValue,
        reason: FlagReason,
        errorCode: FlagErrorCode? = nil,
        error: FlagError? = nil,
        variationId: Int? = nil,
        valueType: String? = nil,
        rule: Int? = nil,
        variant: String? = nil
    ) {
        self.value = value
        self.reason = reason
        self.errorCode = errorCode
        self.error = error
        self.variationId = variationId
        self.valueType = valueType
        self.rule = rule
        self.variant = variant
    }
}

/// What the injected transport hands back: a 2xx body, or the failure already classified.
enum FlagReply: Equatable {
    case answered(Data?)
    case failed(FlagError.Kind, status: Int?)
}

/// audience-service `FlagValue`. Every field optional: an older or partial answer must not trap,
/// and a field of the wrong type is dropped rather than trusted.
struct FlagAnswer: Equatable, Sendable {
    let key: String?
    /// Nil when absent or JSON null: nothing was served, so the caller's default applies.
    let value: JSONValue?
    let variationId: Int?
    let valueType: String?
    let reason: String?
    let rule: Int?
    let variant: String?

    init(
        key: String? = nil, value: JSONValue? = nil, variationId: Int? = nil,
        valueType: String? = nil, reason: String? = nil, rule: Int? = nil, variant: String? = nil
    ) {
        self.key = key
        self.value = value
        self.variationId = variationId
        self.valueType = valueType
        self.reason = reason
        self.rule = rule
        self.variant = variant
    }

    /// - Parameter key: the entry's name in the `flags` map; an entry does not repeat it.
    init?(_ raw: Any, key: String? = nil) {
        guard case .object(let o) = JSONValue.from(raw) else { return nil }
        self.init(
            key: key ?? o["key"]?.stringIfString,
            value: o["value"].flatMap { $0 == .null ? nil : $0 },
            variationId: o["variationId"]?.integer,
            valueType: o["valueType"]?.stringIfString,
            reason: o["reason"]?.stringIfString,
            rule: o["rule"]?.integer,
            variant: o["variant"]?.stringIfString)
    }
}

extension JSONValue {
    /// `stringValue` renders numbers and booleans; a wire field typed as a string must BE one.
    fileprivate var stringIfString: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    fileprivate var integer: Int? {
        if case .number(let n) = self { return Int(exactly: n) }
        return nil
    }
}

/// The type a read expects, taken from its default (F30 #2). A `.null` default expects nothing in
/// particular, so any served value is returned.
enum FlagValueType: String {
    case boolean, string, number, json

    init?(expectedBy defaultValue: JSONValue) {
        switch defaultValue {
        case .bool: self = .boolean
        case .string: self = .string
        case .number: self = .number
        case .object, .array: self = .json
        case .null: return nil
        }
    }

    /// The server's declared `valueType` decides when sent (F30 #3); the JSON type is checked as
    /// well, so a malformed answer cannot pass as its declared type. Any JSON value is `json` (F30 #4).
    func accepts(_ value: JSONValue, declared: String?) -> Bool {
        if let declared, declared != rawValue { return false }
        switch (self, value) {
        case (.json, _): return true
        case (.boolean, .bool), (.string, .string): return true
        case (.number, .number(let n)): return n.isFinite
        default: return false
        }
    }
}

// MARK: - Evaluator

final class Flags {

    /// F15: the last-known value is served when a read fails, for up to 24 h.
    static let cacheTTL: TimeInterval = 24 * 60 * 60
    static let cacheMax = 10_000
    static let warnedMax = 1_000

    struct Deps {
        var device: String
        /// Names the credential in the 401/403 log; the token itself never reaches this class.
        var keyPrefix: String
        /// `POST /v1/choose` with the body already identified; always sent with `exposure: false`.
        var post: ([String: Any], @escaping (FlagReply) -> Void) -> Void
        var expose: (ExposureQueue.Who, ExposureQueue.Item) -> Void
        var now: () -> Date
        var cacheMax: Int = Flags.cacheMax
    }

    /// The identity the answer was read for: profile when present, else the user.
    struct CacheID: Hashable {
        let key: String
        let profile: Bool
        let id: String?
    }

    private struct Entry {
        let answer: FlagAnswer
        let at: Date
    }

    /// Failures the service may recover from. Not a 400/404 (the request or the flag is wrong, and
    /// a deleted flag must stop serving) and not a 401/403 (a misconfigured token is not an outage).
    private static let fallbackKinds: Set<FlagError.Kind> = [.timeout, .network, .server, .parse]

    private let deps: Deps
    private let lock = NSLock()
    private var cache: [CacheID: Entry] = [:]
    private var warned = Set<String>()
    private var authFailureLogged = false
    private var _onFlagError: ((FlagError) -> Void)?

    /// See `IntemptInstance.onFlagError`.
    var onFlagError: ((FlagError) -> Void)? {
        get { locked { _onFlagError } }
        set { locked { _onFlagError = newValue } }
    }

    init(deps: Deps) {
        self.deps = deps
    }

    /// The characters the server accepts in a flag key: `FlagEvaluateRequest.key` is
    /// `@Pattern(regexp = "^[a-zA-Z0-9_-]*$")`, tightened here to reject the empty string.
    static let allowedKeyCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")

    static func isValidKey(_ key: String) -> Bool {
        !key.isEmpty && key.unicodeScalars.allSatisfy(allowedKeyCharacters.contains)
    }

    // MARK: Single read

    /// - Parameter disableExposure: the value is read ahead of showing it, so no exposure is
    ///   queued. Otherwise the exposure is queued once the answer carries a variation.
    func detail(
        key: String,
        context: FlagContext,
        sessionId: String?,
        defaultValue: JSONValue,
        disableExposure: Bool = false,
        completion: @escaping (FlagDetail) -> Void
    ) {
        // S11: a caller mistake returns the default and never traps; one warning per key keeps a
        // typo visible without one line per call.
        guard Flags.isValidKey(key) else {
            warnOnce(
                "key:\(key)",
                "flag key \"\(key)\" is empty or does not match ^[a-zA-Z0-9_-]+$ (the platform's "
                    + "own pattern); returning the default")
            return completion(
                FlagDetail(value: defaultValue, reason: .error, errorCode: .flagNotFound))
        }
        guard answerable(context, key: key) else {
            return completion(
                FlagDetail(value: defaultValue, reason: .error, errorCode: .targetingKeyMissing))
        }

        let id = cacheID(key, context)
        request(context, names: [key], sessionId: sessionId, errorKey: key) { [weak self] flags, error in
            guard let self else {
                return completion(
                    FlagDetail(value: defaultValue, reason: .error, errorCode: .general))
            }
            completion(
                self.settle(
                    id: id, key: key, answer: flags?[key], error: error, defaultValue: defaultValue,
                    context: context, sessionId: sessionId, exposing: !disableExposure))
        }
    }

    private func settle(
        id: CacheID, key: String, answer: FlagAnswer?, error: FlagError?,
        defaultValue: JSONValue, context: FlagContext, sessionId: String?, exposing: Bool
    ) -> FlagDetail {
        if let error {
            if Flags.fallbackKinds.contains(error.kind), let cached = recall(id) {
                return Flags.typed(cached, defaultValue, reason: .cached)
            }
            return FlagDetail(
                value: defaultValue, reason: .error, errorCode: .general, error: error)
        }
        guard let answer else {
            // A deleted flag must not come back from the cache during a later outage.
            forget(id)
            return FlagDetail(value: defaultValue, reason: .error, errorCode: .flagNotFound)
        }
        guard answer.value != nil else {
            // Off, killed or not targeted: forgotten, so an outage cannot serve the old value.
            forget(id)
            return Flags.typed(answer, defaultValue)
        }
        remember(id, answer: answer)
        let detail = Flags.typed(answer, defaultValue)
        // A mistyped read returned the default, so the caller never showed the served variation.
        if exposing, detail.errorCode != .typeMismatch, let variationId = answer.variationId {
            deps.expose(who(context, sessionId), .flag(key: key, variationId: variationId))
        }
        return detail
    }

    /// The detail for an answered (or cached) flag, with the F30 type check against the default.
    static func typed(
        _ answer: FlagAnswer, _ defaultValue: JSONValue, reason: FlagReason? = nil
    ) -> FlagDetail {
        let resolved = reason ?? FlagReason.wire(answer.reason)
        let make = { (value: JSONValue, reason: FlagReason, code: FlagErrorCode?) in
            FlagDetail(
                value: value, reason: reason, errorCode: code, variationId: answer.variationId,
                valueType: answer.valueType, rule: answer.rule, variant: answer.variant)
        }
        guard let value = answer.value else { return make(defaultValue, resolved, nil) }
        if let expected = FlagValueType(expectedBy: defaultValue),
            !expected.accepts(value, declared: answer.valueType)
        {
            return make(defaultValue, .error, .typeMismatch)
        }
        return make(value, resolved, nil)
    }

    // MARK: Prefetch

    /// Every flag served to this person. The read records nothing, so the returned `FlagValues`
    /// queues the exposure itself on the first read of each served key.
    func all(context: FlagContext, sessionId: String?, completion: @escaping (FlagValues) -> Void) {
        guard answerable(context, key: nil) else { return completion(FlagValues.empty) }
        request(context, names: nil, sessionId: sessionId, errorKey: nil) { [weak self] flags, _ in
            var values: [String: JSONValue] = [:]
            var served: [String: Int] = [:]
            for (key, answer) in flags ?? [:] {
                guard !key.isEmpty, let value = answer.value else { continue }
                values[key] = value
                // An exposure names a variation; without one there is nothing to record.
                if let variationId = answer.variationId { served[key] = variationId }
            }
            let who = self?.who(context, sessionId)
            completion(
                FlagValues(values: values, served: served) { [weak self] key, variationId in
                    guard let who else { return }
                    self?.deps.expose(who, .flag(key: key, variationId: variationId))
                })
        }
    }

    // MARK: Request

    /// One `POST /v1/choose`, always `exposure: false`. `names` limits the answer to those keys;
    /// nil asks for every flag.
    private func request(
        _ context: FlagContext, names: [String]?, sessionId: String?, errorKey: String?,
        completion: @escaping ([String: FlagAnswer]?, FlagError?) -> Void
    ) {
        var identification: [String: Any] = [:]
        if let userId = context.userId, !userId.isEmpty { identification["userId"] = userId }
        if let profileId = context.profileId, !profileId.isEmpty {
            identification["profileId"] = profileId
        }
        var body: [String: Any] = [
            "identification": identification, "device": deps.device, "exposure": false,
        ]
        if let names { body["names"] = names }
        if let sessionId, !sessionId.isEmpty { body["sessionId"] = sessionId }
        deps.post(body) { [weak self] reply in
            guard let self else { return completion(nil, nil) }
            switch reply {
            case .failed(let kind, let status):
                completion(nil, self.failed(FlagError(key: errorKey, kind: kind, status: status)))
            case .answered(let data):
                guard
                    let object = Flags.json(data) as? [String: Any],
                    let raw = object["flags"] as? [String: Any]
                else {
                    return completion(
                        nil, self.failed(FlagError(key: errorKey, kind: .parse, status: nil)))
                }
                var flags: [String: FlagAnswer] = [:]
                for (key, entry) in raw {
                    if let answer = FlagAnswer(entry, key: key) { flags[key] = answer }
                }
                completion(flags, nil)
            }
        }
    }

    private func who(_ context: FlagContext, _ sessionId: String?) -> ExposureQueue.Who {
        ExposureQueue.Who(
            userId: Flags.present(context.userId) ? context.userId : nil,
            profileId: Flags.present(context.profileId) ? context.profileId : nil,
            sessionId: sessionId)
    }

    /// The gateway answers 400 unless the context names a visitor: a non-blank `userId` or
    /// `profileId`. Checked here so the caller is told why, once per key, instead of a 400 per call
    /// (S11).
    private func answerable(_ context: FlagContext, key: String?) -> Bool {
        if Flags.present(context.userId) || Flags.present(context.profileId) { return true }
        warnOnce(
            "identity:\(key ?? "")",
            "flag \"\(key ?? "(allFlags)")\": context needs a userId or a profileId; "
                + "returning the default")
        return false
    }

    private static func present(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func json(_ data: Data?) -> Any? {
        guard let data, !data.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    // MARK: Last-known answers

    private func cacheID(_ key: String, _ context: FlagContext) -> CacheID {
        if Flags.present(context.profileId) {
            return CacheID(key: key, profile: true, id: context.profileId)
        }
        return CacheID(key: key, profile: false, id: context.userId)
    }

    private func recall(_ id: CacheID) -> FlagAnswer? {
        let now = deps.now()
        return locked {
            guard let entry = cache[id] else { return nil }
            if now.timeIntervalSince(entry.at) > Flags.cacheTTL {
                cache[id] = nil
                return nil
            }
            return entry.answer
        }
    }

    private func remember(_ id: CacheID, answer: FlagAnswer) {
        let at = deps.now()
        locked {
            cache[id] = Entry(answer: answer, at: at)
            if cache.count > deps.cacheMax,
                let oldest = cache.min(by: { $0.value.at < $1.value.at })?.key
            {
                cache[oldest] = nil
            }
        }
    }

    private func forget(_ id: CacheID) {
        locked { cache[id] = nil }
    }

    var cacheCount: Int { locked { cache.count } }

    // MARK: Reporting

    /// Bounded so a stream of distinct bad keys cannot grow memory: when full it starts over, and
    /// a key seen long ago may warn once more rather than never.
    private func warnOnce(_ id: String, _ message: String) {
        let first: Bool = locked {
            if warned.contains(id) { return false }
            if warned.count >= Flags.warnedMax { warned.removeAll() }
            warned.insert(id)
            return true
        }
        if first { IntemptLogger.shared.log(.warning, message) }
    }

    /// A 401/403 is a misconfigured token that every later read repeats, so it is logged at error
    /// level once per client and at debug after.
    private func failed(_ error: FlagError) -> FlagError {
        let what =
            "flag evaluation failed (\(error.kind.rawValue)\(error.status.map { " \($0)" } ?? "")); using the default"
        if error.kind == .auth {
            let first: Bool = locked {
                defer { authFailureLogged = true }
                return !authFailureLogged
            }
            IntemptLogger.shared.log(
                first ? .error : .debug,
                "\(what). The service rejected source token \(deps.keyPrefix): check that it is "
                    + "the token of this app's source.")
        } else {
            IntemptLogger.shared.log(.debug, what)
        }
        onFlagError?(error)
        return error
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
