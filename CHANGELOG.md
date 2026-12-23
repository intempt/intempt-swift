# Changelog

All notable changes to the Intempt Swift SDK are documented here. This project
follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `handle(url:)`: pass it the universal links and URL scheme links that open your app. Links with campaign
  parameters (`utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `gclid`, `gbraid`, `wbraid`, `fbclid`) are
  reported as `Deep link opened`. Only those parameters and the scheme, host and path are sent. No IDFA, no
  tracking prompt, no method swizzling.

### Fixed

- Opting out now lasts across app launches. Before, `optOut()` and `consent(action: .reject, ...)` were forgotten
  when the app restarted, and the SDK started collecting again. Earlier versions did not store the choice, so this
  update cannot restore it: if your app stores the user's refusal, call `optOut()` once after `initialize` on the
  first launch of this version.
- No exposure is sent while opted out, and `optOut()` drops the ones still queued. Flag and `choose` reads still
  work and still send the profile id.

## [1.0.1] - 2026-12-13

No functional change since 1.0.0, which was never published; 1.0.1 is the first published version of the 1.x line and contains everything listed under 1.0.0.

## [1.0.0] — unreleased

### Changed — BREAKING (semver-major)

- **The SDK authenticates with the short source token only.** `IntemptInstance.initialize(token:instanceName:useIPAddressForGeolocation:)`
  replaces every apiKey/orgId/projectId/sourceId initialiser. Every request carries
  `Authorization: Source <token>` and `X-Intempt-App-Id` (bundle ID). API keys, JWT claim parsing and
  `IntemptError.malformedAPIKey` / `conflictingCredentials` are gone.
- **Short routes:** `/v1/track` (keeps `?ip=`), `/v1/choose`, `/v1/expose`, `/v1/feeds/{feedId}/data`,
  `/v1/consents/data`. No body carries a `sourceId` any more. The push webhook stays on its old route.
- **Flags ride `/v1/choose`** (`exposure: false`, read from the answer's `flags` map). `/flags/*`, the flag
  stream (`FlagStream`, `Network.openStream`) and the freshness cache are removed; an in-memory last-known
  value still answers an outage. A 404 on the route is now a general error, not "flag not found".
- **Exposure is sent on read** to `/v1/expose` in batches, deduplicated per session; `choose()` exposes the
  choices it returns.
- `apns_token_<sourceId>` is now the constant attribute `apns_token_` (no source id exists on the device).

## [0.7.0] — unreleased

### Changed — BREAKING (semver-major)

- **Flags are read over the `/flags/*` routes; experiments and personalizations move to
  `choose()` (SDK-ALIGN; D13, D20).** `variation`, the typed variations, `variationDetail` and
  `allFlags` no longer call `/optimization/choose-api`, and there is no fallback to it. They read
  FLAGS only: a key that names an experiment or personalization now returns your default with
  `FLAG_NOT_FOUND`. Move those reads to `choose(names:groups:disableExposure:)`, which returns
  `[Choice]`. Once audience-service stops serving flags from choose-api, a 0.6.x client reads
  every flag as its default.
- **`allFlags` returns `FlagValues`, not `[String: JSONValue]`.** `/flags/all` records no exposure;
  the first read of a key from `FlagValues` sends `/flags/expose` once. `keys`/`count` record
  nothing; `dictionary` records every key.
- **`jsonVariation` takes and returns any `JSONValue`** (arrays and scalars included, F30 #4), not
  `[String: JSONValue]`.
- **`FlagDetail` gains `errorCode`, `variationId`, `valueType`, `rule` and `variant`; `FlagReason`
  gains `notInRollout`, `killed`, `notClientSide` and `cached`.** An invalid or empty key returns
  the default with `FLAG_NOT_FOUND` and one warning per key, with no request, no `FlagError` and no
  `onFlagError` call (it was `bad_request` through the hook, and a DEBUG `assertionFailure` on an
  empty key). A 404 is `FLAG_NOT_FOUND`, a 500 `GENERAL`; a value of another type than the default
  is the default with `TYPE_MISMATCH`.
- **429 maps to `FlagError.Kind.server`**, not `badRequest`, as in every other SDK.

### Added

- `/flags/stream` (server-sent events): opened on the first flag read, reconnecting with a backoff
  of 1 s doubling to 60 s, paused while the app is in the background. While it is connected a flag
  answer younger than 60 s is served from memory and a changed key is dropped at once. A failed
  read serves the last-known value (at most 24 h old) with reason `cached`.
- Flag and choose requests time out after 2 s (S11, D19).
- **`FlagValues.peek(_:)`, `FlagValues.snapshot()` and `FlagValues.expose(_:)`, for bridges that
  copy `allFlags` out (React Native; PLAN §7 item 5).** `peek` and `snapshot` return the served
  values and record NO exposure. `expose(key)` sends `/flags/expose` for that key once per map,
  sharing the once-only bookkeeping with `subscript` and `dictionary`, and sends nothing for a key
  that was not served with a variation. A caller that reads through `snapshot` must call `expose`
  for each key it actually uses, or those exposures are never recorded.

## [0.6.3] — 2026-11-25

### Fixed

- **Push reports from a journey send are addressed to its run (INT-5960).** destinations-processor
  stamps `runId` and `subrunId` into the push metadata of every journey send, and a journey waiting
  on the push's outcome only accepts a report addressed to its run. `PushMetadata` read only the
  eight campaign ids, so the delivered / bounced / opened webhook went out without them. Both are
  now read (optional, same string/number rules as the other ids) and sent when present; a send
  outside a journey keeps the same eleven-field body.

## [0.6.2] — 2026-11-24

### Fixed

- **The SDK no longer sends "Session end" (INT-5603).** The server writes session_end itself, with
  the source stamped. The copy the SDK sent arrived without a sourceId, showed as source "-1" in
  Events > Live and created a separate profile for each ended session. Sessions still roll after
  30 minutes idle and on background/terminate, and each new session still sends "Session start".

## [0.6.1] — 2026-11-18

### Fixed

- **Every session sends "Session start", not only sessions with a tracked event (INT-5604).** The
  start went out only from the tracking path, while the background close sent "Session end"
  regardless, so an app that only called `initialize` sent ends and no starts. `initialize` and
  each return to the foreground now start the current session; the launch foreground and the first
  event in that session do not start it again. A session that never started (the one a background
  opens before a terminate, for example) gets no "Session end". Opt-out still suppresses both.

## [0.6.0] — 2026-11-14

### Changed

- **BREAKING: delivery sends each batch once; only 503 and 429 get one resend (INT-7436).** The
  wait before that resend is `Retry-After` clamped to 1–60 s, 1 s when absent. Every other status
  the server answers (400, 401–404, 408, 413, 422, 500, 502, 504, …) drops the batch on the first
  answer, and so does a request that may have been received but was never answered (a timeout, a
  connection lost after the write), since the server may already hold it. Only a request that
  never reached the server (offline, DNS, connection refused, TLS handshake failure) is kept for
  the next flush; docs/CONTRACT.md "Failure policy" lists the codes. The exponential backoff and
  the 0.5.0 R-retry table (403/404/408/5xx kept and retried) are gone. Events that used to sit in
  the queue on a bad key or a 5xx are now dropped and reported through `onDeliveryFailure`.
  Push webhooks and personalization keep their status classification unchanged.
- **BREAKING: consents follow the same send-once policy (INT-7436).** The three-strike rule and the
  retry with backoff on 403/404/408/429/5xx are gone: a consent answered with anything but 2xx is
  dropped (503/429 after their one resend) and reported through `onDeliveryFailure` as one failure
  with `eventCount` 1 and no event ids. A consent dropped without a request (older than 30 days,
  undecodable, unsendable) is reported too, as `dropped`. `consent(action:validUntil:)` still
  returns only whether the record was queued and never throws for a delivery problem.
- **The one 503/429 resend re-checks opt-out for event batches only.** An event batch is not
  resent if the user opted out during the `Retry-After` wait. A consent is always resent, so a
  withdrawal queued by `consent(.reject)`, which opts out at once, still reaches the server.

### Added

- **`variationDetail` and `onFlagError` (INT-7454).** A flag request that failed used to read
  exactly like "flag not configured": the default, no log, no signal. `variationDetail(key:)`
  returns `FlagDetail { value, reason, error }`: `reason` is `.error` with a `FlagError { key,
  kind: auth | badRequest | server | timeout | network | parse, status }` on a failure, `.off`
  when the service answered and served nothing, and `.unanswered` for a served value (the
  serving response sends no reason). `onFlagError` is called for every failed flag request,
  `allFlags` included, and a 401/403 is logged at error level once per instance, naming the API
  key prefix and source. The default is still returned and nothing throws. `FlagReason` gains
  `.error` and is now public.
- **Evaluation is separated from exposure (INT-7456).** `allFlags` sends `exposure: false`, so a
  bulk read no longer records an exposure or spends a `ONCE` display for experiences the app never
  renders. A single-key read (`variation`, `variationDetail`, the typed variations) records the
  exposure as before; each takes `disableExposure: true` for a read made ahead of rendering. Needs
  the audience-service change that reads the field; an older service ignores it.
- **`IntemptInstance.onDeliveryFailure` (INT-7444).** Called once per batch on its final outcome
  with a `DeliveryFailure { kind: transport | terminal | dropped, status, eventCount, eventIds,
  retryAfter, terminal }`. A `transport` failure (batch kept) is reported once per batch, not on
  every flush. `track` and the other recording calls still return only whether the event was
  queued and never fail for a delivery problem.

## [0.5.0] — 2026-11-12

### Fixed

- **A caller's `FlagContext` keeps the stored profileId (INT-7453).** `variation` / `allFlags`
  used a caller-supplied context as-is, so a `{userId}` context went without a profileId and an
  empty one (what the React Native bridge builds) sent no identifier, got a 400 and resolved to
  the default. The caller's `userId` is kept and the stored profileId fills in when the context's
  is nil or empty, as intempt-android does.
- **Consents are recorded again (INT-5956).** `consent(action:validUntil:)` documents
  `validUntil` as a duration in seconds, but the raw value was sent, and push-source accepts only
  an absolute epoch (2010–2040), `unlimited` or `-1`. So `31_536_000` and the documented
  withdrawal `0` were both answered 400 and no consent was ever recorded. The SDK now sends
  `(now + validUntil) × 1000` as an integer, epoch milliseconds, the same unit intemptjs and
  intempt-android send. The signature is unchanged. A duration no epoch can hold (`.infinity`)
  is sent as `-1`, unlimited.
- **A rejected consent no longer blocks every consent behind it.** A consent answered
  400/413/422 was kept and resent on every flush and launch, and because consents drain one at a
  time, oldest first, it held back every later consent, a withdrawal included. It is now dropped
  after three consecutive rejections, with an error log naming the server's message, and the
  drain moves on. See *Changed* for which statuses count.

### Changed

- **Delivery retries and drops exactly as intempt-android does (R-retry, INT-7438).** 403, 404,
  408, 429, every 5xx and network failures keep events and consents and retry with backoff.
  Any other status at 300 or above drops an event batch on the first answer, 401 and 402
  included, and the next batch is sent in the same flush; it counts as one strike against a
  consent, which is dropped after three in a row. Before, 400/413/422 took three strikes and
  401, 402, 404, 501 and 505 were kept forever. A consent still undelivered after 30 days is
  dropped. Push webhooks and personalization classify statuses as before.

## [0.4.1] — 2026-11-02

### Fixed

- **USER-input feeds return the profile's products again (INT-5952).** `products(feedId:)`
  sent the profile as a flat `profileId`, a field the audience-service `FeedRequest` does not
  have: it was dropped, the profile was never resolved and every USER-input feed (recently
  viewed, ...) answered `{"products":[]}`. The body now carries `id` + `type: "profile"`, the
  shape the backend resolves and intemptjs and intempt-android already send.

## [0.4.0] — 2026-09-08

### Added

- **Push delivered / bounced / opened now reach Intempt.** `trackPushOpen` and
  `trackPushReceived` previously emitted only analytics events, and nothing consumed them:
  `IosSourceInitialization` provisions nine collections and none is a push collection, so
  both events were dropped after a 201. Both calls now also POST to
  `/webhooks/events/push-notification` — the same gateway route, the same
  `PushNotificationEvent` body and the same three statuses the Android SDK has always used.
  `trackPushOpen` reports `opened`; `trackPushReceived` reports `delivered`, or `bounced`
  when the system will not display the notification. That means denied AND never-asked, which
  is what Android's `checkSelfPermission(POST_NOTIFICATIONS) == PERMISSION_GRANTED` means:
  only granted counts, and a user who has never been prompted is not granted. The analytics events still fire — this is additive.
  `destinationType` and `subject` are `apns`, matching `DestinationTypes.APNS` and
  `RSocketConnectorName.APNS`. A notification carrying no Intempt metadata makes no request.
  Requires single-metadata `feature/apns-destination-type` and destinations-processor #391,
  which is what puts the metadata in the payload.

  Reporting stops at `optOut()`. The webhook is not routed through `track`, so it carries its
  own gate — the body includes `masterId` and `accountId`, which identify a person.

  Failed reports are retried up to four times with a doubling delay, matching the Android
  SDK. A journey branches on these signals, so a dropped DELIVERED sends the wrong follow-up
  to a real person. Retries follow `APIConstants.retryableStatuses` — 408, 429 and 5xx — so a
  400/401/403/422 is abandoned after one attempt, and the opt-out gate is re-asked before every
  retry, not only before the first send.

  iOS only wakes an app for a `content-available` or `mutable-content` notification, or one
  arriving in the foreground. Intempt's own sender sets neither, so today `delivered` and
  `bounced` fire only for foreground arrivals and a Notification Service Extension would not
  change that. `opened` is reported for every tap.

### Changed

- `Endpoint` gained `versionPrefix`, and `Network`'s default host is now the gateway root.
  The webhook routes are registered outside `/v1`, so a single host constant could not serve
  both families. `Endpoint.path` is unchanged and the existing wire assertions still hold.

## [0.3.0] — 2026-09-03

### Added

- **`useIPAddressForGeolocation` — an init-time opt-out for server-side geolocation.**
  `intempt/push-source-service#439` began deriving country, region and city at ingestion
  from the address the request already arrives on, on by default for every SDK. This adds
  the other half: a way to decline. `IntemptInstance.initialize(..., useIPAddressForGeolocation:
  false)` sends `?ip=0` on the track endpoint instead of `?ip=1`; the device never reads or
  sends its own address either way, and the platform discards the connection address after
  resolving it. Named after mixpanel-swift's option of the same name.
- **`PrivacyInfo.xcprivacy` now declares `NSPrivacyCollectedDataTypeCoarseLocation`.** The
  derived country/region/city is persisted and queryable, which is what Apple's privacy
  manifest rules mean by "collected", even though the IP itself is never stored.
  `PreciseLocation` is deliberately absent — nothing here touches CoreLocation.

### Removed

- **BREAKING:** `IntemptInstance.alias(userId:anotherUserId:)` and the `AliasModel` wire
  model. Linking two user identities is the CDP's job, not the caller's: identity
  resolution already converges two user ids the moment they share any identifier, so
  `alias` only reached the case where two ids never co-occur at all — an id-scheme
  migration, which belongs in a server-side backfill. A wrong call permanently fused two
  real people and there is no unmerge. `identify` is unchanged and remains the stitch
  trigger. `docs/CONTRACT.md` still lists the `alias` wire type because ingestion still
  accepts it; only the client surface is gone.

### Docs

- `docs/SDK-API-CONTRACT.md`'s SDK inventory now lists `intempt-java` and corrects the
  JavaScript SDK's repo name from `intemptjs` (former name) to `intempt-js`, with the
  reasons it stays out of the cross-SDK contract recorded rather than implied.

## [0.2.0] — 2026-08-31

A **minor** bump, not a patch: eleven new public declarations. The podspec sat at `0.1.1`
while CocoaPods trunk served only `0.1.0`, so `0.1.1` was never released and the surface
below would otherwise have shipped inside a patch version.

### Added

- **Feature flags, experiments and personalizations, read by key.** `variation`,
  `allFlags`, the four typed helpers (`boolVariation`, `stringVariation`,
  `numberVariation`, `jsonVariation`), `waitForInitialization` and
  `FlagContext`. Eight new public symbols, against
  `POST /{org}/projects/{project}/optimization/choose-api`. `defaultValue` is
  required everywhere: a network failure, a timeout, an unknown key or a
  malformed response all resolve to it rather than throwing. Evaluation is
  remote only — the server buckets, and `scripts/check-no-local-bucketing.mjs`
  fails the build on a second derivation.
- **`variationDetail` is deliberately WITHHELD** and stays internal until the
  serving response carries a `reason`. `ExperienceApiChoose` is
  `{name, group, body}` today, so every reason the method could return would
  read `off` — including for someone targeted and served. The conformance gate
  now enforces the absence rather than a comment describing it.
- **`docs/CONVENTIONS.md` and `docs/TESTING.md`**, and a CI job asserting bucket
  derivation stays server-only (`EXP-ASSIGN-004`, `EXP-ASSIGN-005`).

### Fixed

- **A JSON null body reached the caller as `JSONValue.null` instead of their
  default.** `.map` alone produces `.some(.null)`, which sails past `??`.
  `variation` and `allFlags` now share one `servedValue` helper so they cannot
  answer differently about the same key — they did, for one revision.
- **tvOS sent `device: "tv"`, which the service cannot deserialise.**
  `ExperienceDevice` is `all`/`desktop`/`mobile` with no `@JsonCreator`, so the
  whole request failed to bind and every flag read on tvOS returned the caller's
  default, silently. tvOS now reports `mobile`.
- **`sessionId` was never sent.** Without it `ChooserHelper` stores the literal
  `"default"`, so a `ONCE_PER_VISIT` experience was served once ever per profile
  rather than once per visit, and every Kafka `ExperienceChoose` from iOS was
  stamped `"default"`.
- **An unanswered evaluation reported `off`.** `EXP-SERVE-001` requires a caller
  to tell a deliberate off state from a request the service did not answer;
  `Flags.unanswered` aliased the two. `FlagReason` now carries a distinct,
  SDK-local `unanswered`.
- **A flag key the service refuses was sent anyway.**
  `ExperienceApiChooseRequest.names` is validated against `^[a-zA-Z0-9_-]*$` by
  `HandlerUtils.requestToMono`, so `variation("checkout.new")` spent a round trip
  to be refused and the caller could not tell that refusal from "no flag is
  configured" — both arrive as the default. `Flags.isValidKey` now rejects it
  locally. Deliberately not an `assertionFailure`: a dotted key is a naming
  mistake, not a structural bug, and aborting a debug build over one is worse
  than reading the default.
- **`scripts/check-no-local-bucketing.mjs` passed while scanning nothing.**
  `GUARD_SRC` defaulted to `src`, which no Swift package has, and a missing root
  yielded silently — so run without CI's environment the guard reported OK on a
  real breach. It now fails on a missing or empty root, defaults to this repo's
  own directories, and prints the file count it actually read. This was finding
  F1 of the `intempt-android` review, fixed there and not carried across; the
  script is vendored into every Intempt SDK, so the same hole exists wherever it
  landed with an empty allowlist.
- **`IntemptDemo` was outside the format gate.** `swift format lint` covered
  `Sources` and `Tests` only, which is why an indentation regression in the demo
  — the file an evaluator copies from — could go green.
- **`docs/CONTRACT.md` was wrong about `choose-api` in two ways** — it said the
  endpoint has no `names` array (it does, and it is the filter this whole
  surface depends on) and printed `choose-web`'s 200 body under a `choose-api`
  heading. Both cost an earlier reviewer a false CRITICAL against another SDK.

## [0.1.1] — 2026-08-18

### Added

- **Coverage measurement.** `swift test --enable-code-coverage` plus
  `scripts/coverage.sh`, reporting line/function/region coverage to the job log
  and the run summary. Reports without gating: `COVERAGE_MIN` turns enforcement
  on once a floor is chosen from a real figure. First run reports 88.95% line
  coverage.
- **Init-cost measurement.** `InitPerformanceTests` and a non-parallel `perf`
  CI job measuring cold init, warm init and one `track()` enqueue. First run
  reports 7.08 ms cold init and 0.22 ms median enqueue.

No changes to the shipped SDK. Every file under `Sources/` is byte-identical to
0.1.0 apart from the `sdkVersion` constant, so upgrading is a no-op for
behaviour. This release exists so the version reported by the SDK matches the
tag the measurement work landed under.

## [0.1.0] — 2026-08-16

### Added

Initial Swift SDK, replacing the deprecated Objective-C `IntemptTracker`. The
foundation is derived from mixpanel-swift (Apache 2.0) — see `NOTICE`.

- **Tracking** — `track`, `identify`, `group`, `alias`, `record`, and the three
  commerce events (`productView`, `productAdd`, `productOrdered`), all batched
  through a single `{"track":[…]}` envelope.
- **Storage** — SQLite in WAL mode, capped at 5,000 events, backup-excluded,
  with iOS data protection set for background access after first unlock.
- **Delivery** — timer-driven flush with exponential backoff (60s→600s,
  jittered), `Retry-After` honored as a floor, app-lifecycle triggers, and a
  background task assertion so a flush started on suspend can finish. A batch
  is claimed before the POST and deleted only on acknowledgement; stale claims
  from a crashed process are recovered at startup; undecodable rows and
  permanently-rejected batches are dropped rather than blocking the queue,
  while 401/403 never cost data.
- **Personalization** — `experiments` and `products` against
  `optimization/choose-api` and `feeds/{id}/data`.
- **Consent** — `consent(action:validUntil:)` transmitted to `consents/data`,
  with `.reject` enforcing the decision rather than merely recording it.
- **Autocapture (iOS)** — opt-in screen, touch and control capture via
  Objective-C runtime swizzling that is safe on inherited methods, refuses to
  double-install, and can be fully removed. Never records text-field contents,
  skips secure fields, and honours an `intempt-ignore` opt-out.
- **Push** — APNs device-token registration and push-open attribution.
- **Privacy** — `PrivacyInfo.xcprivacy` manifest declaring collected data types
  and required-reason API usage. No IDFA, no IDFV, no carrier lookup, no IP
  geolocation and no StoreKit observation: each was refused rather than
  omitted, because each imposes a consent prompt or a dependency on every
  embedding app.
- **Verification** — 285 tests including 10 that run end-to-end against
  production; a type-check gate across iOS, iOS Simulator, tvOS, watchOS and
  macOS; and a demo app with 15 XCUITests, the only place the UIKit code
  actually executes.

### Fixed relative to the deprecated Objective-C SDK

- Requests are no longer sent to `.../(null)/projects/(null)/...` when
  credentials are blank. `initialize` throws. The old SDK asserted, and
  `NSAssert` compiles out in Release.
- Server errors are no longer treated as success. The old SDK branched on
  `error != nil`, which `NSURLSession` leaves nil for 401, 403, 429 and 500 —
  so every server failure ran the destructive delete path.
- Events are no longer marked sent before the POST, and a success no longer
  blanket-deletes rows belonging to other in-flight batches.
- `consent(.reject)` now gates collection. The old SDK recorded the answer and
  enforced nothing.
- Mutable state is owned by a serial queue, eliminating the unsynchronized-ivar
  races in the old implementation.

### Fixed relative to upstream mixpanel-swift

Defects found while adapting, each covered by a test in
`Tests/IntemptTests/UpstreamComparisonTests.swift`:

- Deleting an empty id list produced `WHERE id IN )`, which failed to prepare,
  which triggered `recreate()`, which deleted the database. Deleting nothing is
  now a no-op.
- Any sqlite error — including a transient `SQLITE_BUSY` — destroyed the store.
  Failures are now classified: only `SQLITE_CORRUPT`/`SQLITE_NOTADB` recreate.
- Property validation stopped one level deep, so an invalid value nested inside
  an array-of-dictionaries reached the encoder. It now recurses.
- Non-finite doubles serialized to the string `"nan"`. They are rejected at the
  call boundary.
- Logging sinks were invoked while holding the lock that guards them, so a sink
  that logged deadlocked.
- Backoff state was coupled to the network class and read `Date()` internally,
  making the documented `Retry-After` behavior untestable. It is now an
  injectable value type with every branch covered.
