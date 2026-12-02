//
//  IntemptInstance.swift
//  Intempt
//
//  Structure adapted from mixpanel-swift's MixpanelInstance.swift +
//  Mixpanel.swift (https://github.com/mixpanel/mixpanel-swift)
//  Copyright © 2016-2025 Mixpanel. All rights reserved.
//  Licensed under the Apache License, Version 2.0.
//
//  Modifications by Intempt Technologies, Inc. (Apache License 2.0, §4(b)):
//    - Intempt's public API surface and wire models throughout.
//    - `initialize` collects org / project / sourceId, which the endpoints
//      require, and THROWS on blank input. The old Obj-C SDK logged an error
//      and continued: NSAssert compiles out in Release, so blank credentials
//      produced requests to ".../(null)/projects/(null)/..." forever (F-04).
//    - Opt-out performs a full purge AND clears identity. intemptjs only
//      sets a flag and leaves the queue intact.
//    - consent(.reject) routes through the same gate as optOut. The old SDK
//      recorded the answer and gated nothing (F-42).
//
//  Retained from upstream: one serial queue owns all mutable state, and every
//  public entry point dispatches onto it. This is the structural reason the
//  old SDK's unsynchronised-ivar races cannot occur here.
//
import Foundation

public final class IntemptInstance {

    // MARK: - Manager

    private static var instances: [String: IntemptInstance] = [:]
    private static let instancesLock = ReadWriteLock(label: "com.intempt.instances")

    /// Creates or returns the named instance.
    ///
    /// - Parameter useIPAddressForGeolocation: Whether Intempt may derive country, region and city
    ///   from the address the request already arrives on. Default `true`, matching mixpanel-swift's
    ///   `useIPAddressForGeolocation`.
    ///
    ///   The SDK never reads or sends the device's address itself -- it sends `?ip=1` or `?ip=0`,
    ///   and the platform resolves it from the connection against a local database and discards it
    ///   before storing anything. No third party is involved.
    ///
    ///   Leaving this on means the app collects **Coarse Location**, because the derived
    ///   country/region/city is stored. Apple's rule is that anything derived from data you send
    ///   off device counts separately from the data itself, so the app's own privacy label must say
    ///   so. Setting it to `false` stops the derivation.
    ///
    ///   It does NOT change what this SDK's privacy manifest declares. `PrivacyInfo.xcprivacy`
    ///   lists Coarse Location unconditionally, and Apple merges a dependency's manifest into the
    ///   app's label whatever the app passes here — a manifest is static and cannot read a runtime
    ///   argument. An app that sets `false` and expects the label to change will be surprised at
    ///   review. Declaring a category the app may not exercise is the safe direction; claiming one
    ///   it does exercise is not.
    ///
    /// - Throws: `IntemptError.malformedAPIKey` if the key is not
    ///   `prefix.secret`; `IntemptError.missingConfiguration` if any
    ///   identifier is blank.
    @discardableResult
    public static func initialize(
        apiKey: String,
        orgId: String,
        projectId: String,
        sourceId: String,
        instanceName: String = "default",
        useIPAddressForGeolocation: Bool = true
    ) throws -> IntemptInstance {
        let credentials = try IntemptCredentials(apiKey: apiKey)
        return try register(
            credentials: credentials, orgId: orgId, projectId: projectId, sourceId: sourceId,
            instanceName: instanceName, useIPAddressForGeolocation: useIPAddressForGeolocation)
    }

    private static func register(
        credentials: IntemptCredentials, orgId: String, projectId: String, sourceId: String,
        instanceName: String, useIPAddressForGeolocation: Bool
    ) throws -> IntemptInstance {
        for (value, field) in [(orgId, "orgId"), (projectId, "projectId"), (sourceId, "sourceId")] {
            guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw IntemptError.missingConfiguration(field: field)
            }
        }
        // Resolves screen/scene facts on the main thread before any event is
        // enqueued on a background queue.
        AutomaticProperties.warm()

        return instancesLock.write {
            if let existing = instances[instanceName] {
                // Idempotent by design, but the geolocation flag is a privacy decision and
                // dropping it silently fails in the unsafe direction. "Initialise at launch,
                // initialise again after the consent banner" is the ordinary shape, and it
                // used to leave collection on with no signal of any kind.
                if existing.useIPAddressForGeolocation != useIPAddressForGeolocation {
                    IntemptLogger.shared.log(
                        .warning,
                        "initialize(instanceName: \(instanceName)) asked for "
                            + "useIPAddressForGeolocation: \(useIPAddressForGeolocation) but that "
                            + "instance already exists with "
                            + "\(existing.useIPAddressForGeolocation). The existing value stands. "
                            + "Pass it on the first initialize, or use a separate instanceName.")
                }
                return existing
            }
            let created = IntemptInstance(
                credentials: credentials, orgId: orgId, projectId: projectId,
                sourceId: sourceId, instanceName: instanceName,
                useIPAddressForGeolocation: useIPAddressForGeolocation)
            instances[instanceName] = created
            // Before checkVersion, so App Install lands inside a started session.
            created.beginSessionIfNeeded()
            created.automatic.checkVersion()
            created.flusher.startTimer()
            return created
        }
    }

    /// Initializes from a per-source token; org, project and source come from its claims.
    ///
    /// - Parameter apiKey: Exists only so passing both credentials is a reported error
    ///   (`IntemptError.conflictingCredentials`) instead of a silent precedence choice.
    /// - Throws: `IntemptError.malformedSourceToken` if the token cannot be decoded or lacks an
    ///   `org`, `project` or `source` claim.
    @discardableResult
    public static func initialize(
        token: String,
        apiKey: String? = nil,
        instanceName: String = "default",
        useIPAddressForGeolocation: Bool = true
    ) throws -> IntemptInstance {
        guard apiKey == nil else { throw IntemptError.conflictingCredentials }
        let credentials = try IntemptCredentials(token: token)
        let claims = credentials.claims!
        return try register(
            credentials: credentials, orgId: claims.org, projectId: claims.project,
            sourceId: claims.source, instanceName: instanceName,
            useIPAddressForGeolocation: useIPAddressForGeolocation)
    }

    public static func mainInstance() -> IntemptInstance? {
        instancesLock.read { instances["default"] }
    }

    public static func instance(named name: String) -> IntemptInstance? {
        instancesLock.read { instances[name] }
    }

    /// Test seam — drops all registered instances.
    static func removeAllInstances() {
        instancesLock.write { instances.removeAll() }
    }

    // MARK: - State

    let credentials: IntemptCredentials
    let orgId: String
    let projectId: String
    let sourceId: String
    let instanceName: String

    let identity: IdentityManager
    let db: IntemptDB
    private let network: Network
    let flusher: Flush
    private let personalization: Personalization
    private let flags: Flags
    private let chooser: Choose
    let pushWebhook: PushWebhookSender
    var automatic: AutomaticEvents!
    /// Held so its observers live as long as the instance; `deinit` removes them.
    private var lifecycle: AppLifecycle!

    /// Sole owner of mutable state. Every public method funnels through it.
    private let stateQueue: DispatchQueue
    private var optedOut = false

    /// Whether this instance lets Intempt derive country, region and city from the address its
    /// requests arrive on.
    ///
    /// `public` deliberately. `initialize` is idempotent, so a second call asking for a different
    /// value keeps the first — and the logger is silent by default, which left an integrator with
    /// no way at all to find out which value is in force. A privacy decision a caller cannot read
    /// back is one they cannot verify.
    public let useIPAddressForGeolocation: Bool

    private init(
        credentials: IntemptCredentials,
        orgId: String,
        projectId: String,
        sourceId: String,
        instanceName: String,
        useIPAddressForGeolocation: Bool = true,
        storeOverride: UserDefaults = .standard,
        databaseDirectory: URL? = nil,
        network: Network = Network()
    ) {
        self.credentials = credentials
        self.useIPAddressForGeolocation = useIPAddressForGeolocation
        self.orgId = orgId
        self.projectId = projectId
        self.sourceId = sourceId
        self.instanceName = instanceName
        self.stateQueue = DispatchQueue(label: "com.intempt.instance.\(instanceName)", qos: .utility)
        self.identity = IdentityManager(namespace: instanceName, store: storeOverride)
        let db = IntemptDB(namespace: instanceName, directoryOverride: databaseDirectory)
        self.db = db
        self.network = network
        self.flusher = Flush(
            db: db, network: network, credentials: credentials,
            orgId: orgId, projectId: projectId, sourceId: sourceId,
            useIPAddressForGeolocation: useIPAddressForGeolocation)
        self.personalization = Personalization(
            network: network, credentials: credentials,
            orgId: orgId, projectId: projectId, sourceId: sourceId)
        let flagTransport = FlagTransport(
            network: network, credentials: credentials, orgId: orgId, projectId: projectId)
        self.flags = Flags(
            deps: Flags.Deps(
                sourceId: sourceId,
                device: Personalization.deviceClass,
                keyPrefix: credentials.prefix,
                post: { route, body, done in flagTransport.post(route, body, completion: done) },
                openStream: { flagTransport.openStream($0) },
                schedule: { delay, work in
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + delay, execute: work)
                },
                now: Date.init))
        self.chooser = Choose(
            deps: Choose.Deps(
                sourceId: sourceId,
                device: Personalization.deviceClass,
                post: { body, done in flagTransport.postChoose(body, completion: done) }))
        self.pushWebhook = PushWebhookSender(network: network, credentials: credentials)

        // Re-asked before every retry. The webhook's backoff outlives the call
        // that started it, so a gate checked only at the entry point would let
        // a report leave after `optOut()` had already returned.
        self.pushWebhook.isPermitted = { [weak self] in self?.hasOptedOut() == false }
        self.flusher.isPermitted = { [weak self] in self?.hasOptedOut() == false }

        // `automatic` needs to call back into `self`, so it is built after all
        // stored properties are initialised and captures self weakly.
        let identity = self.identity
        self.automatic = AutomaticEvents(
            namespace: instanceName, store: storeOverride
        ) { [weak self] name, data, userAttributes in
            guard let self else { return }
            self.enqueueAutomatic(
                name: name, data: data, userAttributes: userAttributes,
                sessionId: identity.sessionId)
        }

        self.lifecycle = AppLifecycle { [weak self] transition in
            guard let self else { return }
            // Ahead of `note`, so "Session start" precedes "Application Opened".
            if transition == .foreground {
                self.beginSessionIfNeeded()
            }
            self.automatic.note(transition)
            switch transition {
            case .background, .terminate:
                // Leaving the app ends the session, so the next foreground starts a new one
                // rather than waiting out the 30-minute idle rollover.
                self.identity.closeCurrentSession()
                self.flags.pauseStream()

                // Hold a background assertion so a flush that starts as the app
                // suspends is not frozen mid-request.
                BackgroundTask.perform { done in
                    self.flusher.flushNow { _ in done() }
                }
            case .foreground:
                self.flusher.startTimer()
            }
        }
    }

    /// The flag stream reconnects on a timer that outlives every caller; only this ends it.
    deinit {
        flags.close()
    }

    /// Test-only constructor: injects the store, database directory and network.
    ///
    /// Automatic events default to ALL OFF here, unlike production where
    /// sessions are on. A test asserting "track() queued one event" should not
    /// silently also be asserting session-start behaviour; the automatic path
    /// has its own tests. Pass `automaticEvents:` to exercise it.
    static func makeForTesting(
        apiKey: String = "pfx.secret",
        orgId: String = "acme",
        projectId: String = "web",
        sourceId: String = "1",
        instanceName: String = "test-\(UUID().uuidString)",
        store: UserDefaults,
        databaseDirectory: URL,
        network: Network = Network(),
        automaticEvents: AutomaticEventOptions = AutomaticEventOptions(
            sessions: false, versionChanges: false, appStateChanges: false)
    ) throws -> IntemptInstance {
        let instance = IntemptInstance(
            credentials: try IntemptCredentials(apiKey: apiKey),
            orgId: orgId, projectId: projectId, sourceId: sourceId,
            instanceName: instanceName, storeOverride: store,
            databaseDirectory: databaseDirectory, network: network)
        instance.automaticEvents = automaticEvents
        return instance
    }

    // MARK: - Identity accessors

    public var sdkVersion: String { Intempt.sdkVersion }
    public func getProfileId() -> String { identity.profileId }
    public func getSessionId() -> String { identity.sessionId }

    // MARK: - Opt in / out

    public func hasOptedOut() -> Bool { stateQueue.sync { optedOut } }
    /// Whether collection is currently permitted.
    ///
    /// The name the cross-SDK contract settled on, so the same call reads the
    /// same way through a React Native bridge as it does here.
    public func isOptedIn() -> Bool { !hasOptedOut() }

    @available(*, deprecated, renamed: "isOptedIn()")
    public func isUserOptIn() -> Bool { isOptedIn() }

    /// Stops collection AND discards everything already collected. Merely
    /// setting a flag — which is all intemptjs does — leaves queued events to
    /// be uploaded after the user has objected.
    ///
    /// Pending CONSENT records are deliberately preserved: they are the
    /// evidence of the user's decision and must still reach the server.
    /// Purging them would mean a withdrawal is never recorded anywhere — a
    /// test caught exactly that.
    public func optOut() {
        stateQueue.sync {
            optedOut = true
            db.deleteAll(.events)
            identity.reset()
        }
    }

    public func optIn() {
        stateQueue.sync { optedOut = false }
    }

    // MARK: - Lifecycle

    /// Rotates the anonymous identity so the next user on a shared device
    /// cannot inherit the previous one.
    public func logOut() {
        stateQueue.sync { identity.logOut() }
    }

    /// New anonymous identity and an empty queue.
    public func reset() {
        stateQueue.sync {
            db.deleteAll(.events)
            identity.reset()
        }
    }

    // MARK: - Tracking

    @discardableResult
    public func track(eventTitle: String, data: [String: IntemptType]? = nil) -> Bool {
        enqueue { env in
            TrackModel(envelope: env, name: eventTitle, data: data)
        }
    }

    @discardableResult
    public func identify(
        userId: String,
        eventTitle: String = "Identify",
        userAttributes: [String: IntemptType]? = nil,
        data: [String: IntemptType]? = nil
    ) -> Bool {
        enqueue { env in
            IdentifyModel(
                envelope: env, name: eventTitle, userId: userId,
                userAttributes: userAttributes, data: data)
        }
    }

    /// Intempt's account concept. Note `accountAttributes` — the old Obj-C
    /// SDK named this parameter `userAttributes` while sending an account.
    @discardableResult
    public func group(
        accountId: String,
        eventTitle: String = "Identify",
        accountAttributes: [String: IntemptType]? = nil
    ) -> Bool {
        enqueue { env in
            GroupModel(
                envelope: env, name: eventTitle, accountId: accountId,
                accountAttributes: accountAttributes)
        }
    }

    @discardableResult
    public func record(
        eventTitle: String,
        userId: String? = nil,
        accountId: String? = nil,
        data: [String: IntemptType]? = nil,
        userAttributes: [String: IntemptType]? = nil,
        accountAttributes: [String: IntemptType]? = nil
    ) -> Bool {
        enqueue { env in
            RecordModel(
                envelope: env, name: eventTitle, userId: userId, accountId: accountId,
                data: data, userAttributes: userAttributes, accountAttributes: accountAttributes)
        }
    }

    @discardableResult
    public func productAdd(productId: String, quantity: Int) -> Bool {
        enqueue { env in
            ProductModel(
                envelope: env, name: EventNames.productAdd, productId: productId, quantity: quantity)
        }
    }

    @discardableResult
    public func productView(productId: String) -> Bool {
        enqueue { env in
            ProductModel(
                envelope: env, name: EventNames.productView, productId: productId, quantity: nil)
        }
    }

    @discardableResult
    public func productOrdered(products: [(productId: String, quantity: Int)]) -> Bool {
        var allOK = true
        for p in products {
            let ok = enqueue { env in
                ProductModel(
                    envelope: env, name: EventNames.productOrdered, productId: p.productId,
                    quantity: p.quantity)
            }
            allOK = allOK && ok
        }
        return allOK
    }

    // MARK: - Consent

    /// Records the answer AND enforces it. `.reject` runs the same gate as
    /// `optOut()`: collection stops and queued events are purged.
    ///
    /// - Parameter validUntil: how long the answer holds, in SECONDS from now.
    ///   Sent as the absolute expiry in epoch milliseconds; `0` expires now.
    @discardableResult
    public func consent(
        action: ConsentAction,
        validUntil: TimeInterval,
        email: String? = nil,
        message: String? = nil,
        category: String? = nil
    ) -> Bool {
        let model = ConsentModel(
            action: action,
            profileId: identity.profileId,
            sourceId: sourceId,
            source: Self.platformName,
            validUntil: ConsentModel.expiry(after: validUntil, from: Date()),
            email: email, message: message, category: category)

        // Consent is transmitted even when opted out — a withdrawal must reach
        // the server. It goes to its own endpoint, unbatched.
        let stored = stateQueue.sync { () -> Bool in
            guard let data = JSONHandler.encodeAPIData(model.toPayload()) else { return false }
            return db.insert(.consents, data: data)
        }

        switch action {
        case .reject: optOut()
        case .accept: optIn()
        }
        return stored
    }

    static var platformName: String {
        #if os(iOS)
            return "ios"
        #elseif os(tvOS)
            return "tvos"
        #elseif os(watchOS)
            return "watchos"
        #elseif os(macOS)
            return "macos"
        #else
            return "unknown"
        #endif
    }

    // MARK: - Delivery

    /// Seconds between automatic flushes. 0 disables the timer.
    public var flushInterval: TimeInterval {
        get { flusher.flushInterval }
        set { flusher.flushInterval = newValue }
    }

    /// Called once for each batch that is not delivered, on its final outcome (INT-7444).
    ///
    /// `track` and the other recording calls return only whether the event was queued and never
    /// fail for a delivery problem; this is where one surfaces. A `.transport` failure means the
    /// batch never reached the server and is still queued; it is reported once, not on every
    /// flush. Every other kind means the events are gone. Runs on the SDK's delivery queue, not
    /// main, so hop to main before touching UI.
    public var onDeliveryFailure: ((DeliveryFailure) -> Void)? {
        get { flusher.onDeliveryFailure }
        set { flusher.onDeliveryFailure = newValue }
    }

    /// Sends everything queued now.
    /// - Parameter completion: number of events delivered.
    public func flush(completion: ((Int) -> Void)? = nil) {
        flusher.flushNow(completion: completion)
    }

    // MARK: - Personalization

    /// Recommended products from a configured feed.
    ///
    /// - Parameter fields: catalog columns to return. Defaults to a compact
    ///   set on purpose — an unfielded request returns every column including
    ///   raw ML embedding vectors, measured at 443x the payload size
    ///   (docs/CONTRACT.md). Widen it deliberately, never by omission.
    /// - Parameter productId: required by feeds whose input is `PRODUCT`.
    ///   Omitting it there returns an empty list, not an error.
    public func products(
        feedId: String,
        count: Int = 10,
        fields: [String] = Intempt.defaultFeedFields,
        productId: String? = nil,
        completion: @escaping (Result<[ProductRecommendation], IntemptError>) -> Void
    ) {
        personalization.products(
            feedId: feedId,
            profileId: identity.profileId,
            count: count,
            fields: fields,
            productId: productId,
            completion: completion)
    }

    // MARK: - Experiments and personalizations

    /// The experiments and personalizations served to this person, over choose-api.
    ///
    /// Pass `names` or `groups`. Leaving out both evaluates, and so EXPOSES, every API-channel
    /// experience the person is eligible for, and spends every `once` display among them.
    /// Completes with `[]` on any failure, a malformed call included; it never throws.
    ///
    /// - Parameter disableExposure: evaluate without recording an exposure or spending a `once`
    ///   display, for a read that does not show the result.
    public func choose(
        context: FlagContext? = nil,
        names: [String]? = nil,
        groups: [String]? = nil,
        disableExposure: Bool = false,
        completion: @escaping ([Choice]) -> Void
    ) {
        chooser.choose(
            context: resolvedFlagContext(context), sessionId: identity.sessionId, names: names,
            groups: groups, disableExposure: disableExposure, completion: completion)
    }

    // MARK: - Flags

    /// The flag's value for this person, or `defaultValue` when nothing was served or the read
    /// failed. Flags only: an experiment or personalization is read with `choose`.
    ///
    /// One `/flags/evaluate` call, which records the exposure on the server. While the flag
    /// stream is connected, an answer younger than 60 s is served from memory; the stream drops a
    /// changed key at once.
    ///
    /// - Parameter disableExposure: true evaluates without recording an exposure, for a value read
    ///   ahead of rendering it (pre-render, prefetch). Leave it false where the value is shown:
    ///   that read is what counts the person as exposed (INT-7456).
    public func variation(
        key: String,
        context: FlagContext? = nil,
        defaultValue: JSONValue,
        disableExposure: Bool = false,
        completion: @escaping (JSONValue) -> Void
    ) {
        variationDetail(
            key: key, context: context, defaultValue: defaultValue, disableExposure: disableExposure
        ) {
            completion($0.value)
        }
    }

    /// `variation` plus why: the server's reason and the served variation, or `.error` with an
    /// `errorCode` (and an `error` when the request failed). A value whose type does not match
    /// `defaultValue` comes back as the default with `.typeMismatch`; a `.null` default accepts any.
    public func variationDetail(
        key: String,
        context: FlagContext? = nil,
        defaultValue: JSONValue,
        disableExposure: Bool = false,
        completion: @escaping (FlagDetail) -> Void
    ) {
        flags.detail(
            key: key, context: resolvedFlagContext(context), sessionId: identity.sessionId,
            defaultValue: defaultValue, disableExposure: disableExposure, completion: completion)
    }

    /// Called for every failed flag request: `variation`, the typed variations, `variationDetail`
    /// and `allFlags` (INT-7454). The caller still gets its default; this is where the failure
    /// becomes visible. A 401/403 is also logged at error level once per instance. Runs on the
    /// network callback's thread.
    public var onFlagError: ((FlagError) -> Void)? {
        get { flags.onFlagError }
        set { flags.onFlagError = newValue }
    }

    /// The device identifier is filled in from the SDK's own identity when the caller does not
    /// supply one, because it is the value that survives sign-in. Merged, not defaulted: a caller
    /// passing only a userId must still send the stored profileId (INT-7453). Empty counts as
    /// missing because `Flags` omits an empty profileId from the wire anyway. No userId is
    /// added: see `FlagEvaluateTests.testTheDefaultContextDerivesOnProfileIdNotUserId`.
    private func resolvedFlagContext(_ context: FlagContext?) -> FlagContext {
        let supplied = context?.profileId.flatMap { $0.isEmpty ? nil : $0 }
        return FlagContext(userId: context?.userId, profileId: supplied ?? identity.profileId)
    }

    /// Every flag served to this person, in one `/flags/all` call that records nothing.
    ///
    /// The first read of each served key from the returned `FlagValues` records its exposure, once
    /// per map, so a screen that prefetches twelve flags and shows one counts one. `keys` and
    /// `count` expose nothing; `dictionary` exposes every served key. `snapshot()` and `peek(_:)`
    /// expose nothing either: a caller using them calls `expose(_:)` for each key it uses.
    public func allFlags(
        context: FlagContext? = nil,
        completion: @escaping (FlagValues) -> Void
    ) {
        flags.all(
            context: resolvedFlagContext(context), sessionId: identity.sessionId,
            completion: completion)
    }

    // The typed calls are `variation` with a typed default: a served value of another type comes
    // back as the default (TYPE_MISMATCH in the detail) and is never coerced.

    public func boolVariation(
        key: String,
        context: FlagContext? = nil,
        defaultValue: Bool,
        disableExposure: Bool = false,
        completion: @escaping (Bool) -> Void
    ) {
        variation(
            key: key, context: context, defaultValue: .bool(defaultValue), disableExposure: disableExposure
        ) { value in
            if case .bool(let b) = value { completion(b) } else { completion(defaultValue) }
        }
    }

    public func stringVariation(
        key: String,
        context: FlagContext? = nil,
        defaultValue: String,
        disableExposure: Bool = false,
        completion: @escaping (String) -> Void
    ) {
        variation(
            key: key, context: context, defaultValue: .string(defaultValue), disableExposure: disableExposure
        ) { value in
            if case .string(let s) = value { completion(s) } else { completion(defaultValue) }
        }
    }

    public func numberVariation(
        key: String,
        context: FlagContext? = nil,
        defaultValue: Double,
        disableExposure: Bool = false,
        completion: @escaping (Double) -> Void
    ) {
        variation(
            key: key, context: context, defaultValue: .number(defaultValue), disableExposure: disableExposure
        ) { value in
            if case .number(let n) = value { completion(n) } else { completion(defaultValue) }
        }
    }

    /// Any JSON value, arrays and scalars included (F30 #4). A `.null` default accepts any value.
    public func jsonVariation(
        key: String,
        context: FlagContext? = nil,
        defaultValue: JSONValue,
        disableExposure: Bool = false,
        completion: @escaping (JSONValue) -> Void
    ) {
        variation(
            key: key, context: context, defaultValue: defaultValue, disableExposure: disableExposure,
            completion: completion)
    }

    /// Calls back immediately.
    ///
    /// Present so the cross-SDK surface is the same everywhere, and so a caller porting from an
    /// SDK that polls a local flag store does not have to remove the call. Evaluation here is
    /// remote: each `variation` is a request, so there is no local state to wait for.
    ///
    /// - Parameter timeoutMs: ACCEPTED AND IGNORED. It exists so a call site ported from an SDK
    ///   that does poll compiles unchanged. There is nothing to time out on, so passing a value
    ///   does not delay, cap or fail anything — the completion always runs on the calling thread
    ///   before this returns.
    public func waitForInitialization(
        timeoutMs: Int? = nil,
        completion: @escaping () -> Void
    ) {
        completion()
    }

    // MARK: - Enqueue

    /// Single choke point: opt-out gate, property validation, identity rule,
    /// encoding, then persistence. Every entry point above goes through it.
    private func enqueue(_ make: (EventEnvelope) -> IntemptModel) -> Bool {
        // Both of these run OUTSIDE stateQueue, and that is load-bearing.
        // `noteActivity` may emit a session-start event, which re-enters this
        // class's enqueue path — and `DispatchQueue.sync` on a serial queue
        // cannot be re-entered. Doing it inside the lock deadlocks on the first
        // event of every session. `IdentityManager` has its own lock, so
        // ordering these before the barrier is safe.
        beginSessionIfNeeded()

        return stateQueue.sync {
            guard !optedOut else { return false }

            let model = make(identity.makeEnvelope())
            let payload = model.toPayload()

            // Reject NaN/unsupported values at the boundary rather than
            // discovering it at encode time.
            for (key, value) in payload {
                if let typed = value as? IntemptType, !typed.isValidNestedTypeAndValue() {
                    IntemptLogger.shared.log(
                        .warning, "\(model.type) dropped: invalid value for '\(key)'")
                    return false
                }
            }

            do {
                try PayloadValidator.validate(payload)
            } catch {
                IntemptLogger.shared.log(.warning, "\(model.type) dropped: \(error)")
                return false
            }

            guard let data = JSONHandler.encodeAPIData(model.toEnvelopeEntry()) else {
                IntemptLogger.shared.log(.warning, "\(model.type) dropped: encoding failed")
                return false
            }

            let inserted = db.insert(.events, data: data)
            db.trim(.events, to: QueueConstants.maxQueueSize)
            return inserted
        }
    }

    /// Starts the current session if "Session start" has not gone out for it.
    ///
    /// Runs at `initialize` and on every foreground as well as on each event: an app
    /// that tracks nothing still has sessions, and the background close ends them
    /// (INT-5604). Must run outside `stateQueue`; see the note in `enqueue`.
    private func beginSessionIfNeeded() {
        identity.recordActivity()

        // Checked here rather than left to `enqueueAutomatic`'s gate: a start swallowed
        // there still marks the session started, and after `optIn` that session would
        // get an end with no start.
        guard !hasOptedOut() else { return }
        automatic.noteActivity(sessionId: identity.sessionId)
    }

    /// Path for events the SDK generates itself.
    ///
    /// Deliberately does NOT call `automatic.noteActivity` — that is what emits
    /// session start, and calling it here would recurse.
    private func enqueueAutomatic(
        name: String,
        data: [String: IntemptType]?,
        userAttributes: [String: IntemptType]?,
        sessionId: String
    ) {
        stateQueue.sync {
            guard !optedOut else { return }

            let model: IntemptModel
            if name == EventNames.sessionStart {
                // intemptjs's shape: no type, eventId == sessionId, no pageId.
                model = SessionModel(
                    sessionId: sessionId,
                    profileId: identity.profileId,
                    name: name,
                    sessionAttributes: data,
                    userAttributes: userAttributes)
            } else if let userAttributes {
                model = RecordModel(
                    envelope: identity.makeEnvelope(), name: name,
                    userId: nil, accountId: nil, data: data,
                    userAttributes: userAttributes, accountAttributes: nil)
            } else {
                model = TrackModel(
                    envelope: identity.makeEnvelope(), name: name, data: data)
            }

            guard let encoded = JSONHandler.encodeAPIData(model.toEnvelopeEntry()) else {
                IntemptLogger.shared.log(.warning, "automatic event '\(name)' dropped: encoding")
                return
            }
            db.insert(.events, data: encoded)
            db.trim(.events, to: QueueConstants.maxQueueSize)
        }
    }

    // MARK: - Autocapture

    /// UIKit autocapture. Off by default; call `start()` after configuring.
    ///
    /// ```swift
    /// intempt.autocapture.configure(.all)
    /// intempt.autocapture.start()
    /// ```
    public private(set) lazy var autocapture: Autocapture = {
        Autocapture { [weak self] name, properties in
            guard let self else { return }
            _ = self.track(eventTitle: name, data: properties)
        }
    }()

    // MARK: - Push (APNs)

    /// Registers the APNs device token from
    /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    ///
    /// Pass the raw `Data`. Do not stringify it first — the widespread
    /// `token.description` idiom has produced the literal "32 bytes" since
    /// iOS 13.
    ///
    /// Sent as `apns_token_<sourceId>` on an "App Install/Upgrade" event, which
    /// is precisely how the Android SDK sends `fcm_token_<sourceId>`. The
    /// destinations job finds it by the `apns_token_` prefix.
    @discardableResult
    public func setPushToken(_ deviceToken: Data) -> Bool {
        guard Push.isPlausible(deviceToken) else {
            IntemptLogger.shared.log(
                .error,
                "push token rejected: \(deviceToken.count) bytes is too short to be an APNs token "
                    + "— pass the raw Data from the registration callback, not a string")
            return false
        }
        let hex = Push.hexString(from: deviceToken)
        // Per-source attribute name, exactly as the Android SDK builds
        // "fcm_token_<sourceId>". The source initialisation renames the
        // schema's placeholder `device_token` field to this, so a flat name
        // matches no column and the token is silently dropped after a 201.
        return record(
            eventTitle: EventNames.appInstallUpgrade,
            userAttributes: [EventKeys.apnsToken(sourceId: sourceId): hex])
    }

    /// Reports that a push was opened. Call from
    /// `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    ///
    /// Two things happen. A "Push Opened" event is queued for analytics, and an
    /// `opened` report is posted to the push webhook so the send's own numbers
    /// move — the same webhook `NotificationDispatcherActivity` posts to on
    /// Android. The webhook is skipped when the payload carries no Intempt
    /// metadata, which is how a notification from somewhere else is ignored.
    ///
    /// The notification body is never read — only the campaign identifier and
    /// the developer-authored title. Nothing is reported once the user has opted
    /// out — `PushWebhookSender` refuses before every attempt, so the gate does
    /// not need repeating here.
    @discardableResult
    public func trackPushOpen(_ userInfo: [AnyHashable: Any]) -> Bool {
        pushWebhook.report(.opened, userInfo: userInfo)
        return track(eventTitle: EventNames.pushOpened, data: Push.attribution(from: userInfo))
    }

    /// Nothing is reported once the user has opted out. The webhook body carries
    /// `masterId` and `accountId`, which identify a person, and `optOut` promises
    /// to stop collection — a report that outlives it would be the one piece of
    /// person-linked traffic the opt-out did not reach.
    ///
    /// The check here is not the send gate — `PushWebhookSender` is, before every
    /// attempt. It exists for its own reason: to stop the authorization probe
    /// being consulted at all, which is a system call about someone who has said
    /// stop.
    ///
    /// Reports a push arrival. Call from
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`, or
    /// from a notification service extension's
    /// `didReceive(_:withContentHandler:)`.
    ///
    /// Reports `delivered`, or `bounced` when notifications are denied and the
    /// system will therefore not display it. That mirrors Android exactly:
    /// `FirebaseService.notifySafely` checks `POST_NOTIFICATIONS` and reports
    /// BOUNCED instead of rendering.
    ///
    /// Both are bounded by the same platform fact, which is not a gap in this
    /// SDK: iOS only wakes the app for a notification that is `content-available`
    /// or `mutable-content`, or that arrives in the foreground. A plain alert
    /// delivered to a backgrounded app is never seen by any code, here or in a
    /// service extension, so it is reported by neither.
    @discardableResult
    public func trackPushReceived(_ userInfo: [AnyHashable: Any]) -> Bool {
        if !hasOptedOut(), let metadata = PushMetadata(userInfo: userInfo) {
            let sender = pushWebhook
            PushAuthorization.probe { displayable in
                sender.report(displayable ? .delivered : .bounced, metadata: metadata)
            }
        }
        return track(eventTitle: EventNames.pushReceived, data: Push.attribution(from: userInfo))
    }

    // MARK: - Autocapture configuration

    /// Which lifecycle events the SDK emits on its own.
    ///
    /// Only sessions are on by default. An SDK that silently starts writing
    /// events the integrator never asked for is how an event-volume bill
    /// surprises someone.
    public var automaticEvents: AutomaticEventOptions {
        get {
            AutomaticEventOptions(
                sessions: automatic.options.sessions,
                versionChanges: automatic.options.versionChanges,
                appStateChanges: automatic.options.appStateChanges)
        }
        set {
            automatic.options = AutomaticEvents.Options(
                sessions: newValue.sessions,
                versionChanges: newValue.versionChanges,
                appStateChanges: newValue.appStateChanges)
        }
    }

    /// Test seam — queued event count.
    func queuedEventCount() -> Int { db.count(.events) }
    func queuedConsentCount() -> Int { db.count(.consents) }
}
