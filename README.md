# Intempt Swift SDK

Analytics, personalization and consent for iOS, tvOS, macOS and watchOS.

> **Built on mixpanel-swift.** This SDK's foundation — its storage layer,
> concurrency model, type system, retry curve and flush loop — is derived from
> [mixpanel-swift](https://github.com/mixpanel/mixpanel-swift), which Mixpanel
> released under the Apache License 2.0. We inherited a design that has run in
> production for the better part of a decade rather than rediscovering its
> lessons. See [NOTICE](NOTICE) for the file-by-file attribution. Intempt is not
> affiliated with or endorsed by Mixpanel, Inc.

## Requirements

| | |
|---|---|
| Swift | 5.9+ |
| Xcode | 15.0+ |
| iOS / tvOS | 15.0+ |
| macOS | 12.0+ |
| watchOS | 8.0+ |

## Install

### Swift Package Manager

```swift
dependencies: [
    .package(url: "https://github.com/intempt/intempt-swift.git", from: "0.1.0")
]
```

In Xcode: **File → Add Package Dependencies**, enter the repository URL, and
choose **Up to Next Major Version** from `0.1.0`.

### CocoaPods

```ruby
pod 'Intempt', '~> 0.1.0'
```

This is also what a React Native or other cross-platform wrapper depends on:

```ruby
s.dependency 'Intempt', '0.1.1'
```

The version appears in three places — `Intempt.podspec`, `Intempt.sdkVersion`,
and the `v0.1.1` git tag the podspec resolves against. `scripts/check-version-sync.sh`
fails CI when they disagree, because a pod that ships reporting a version it is
not only surfaces when someone debugs a support ticket against the wrong source.

Publishing a new version is documented in [docs/RELEASING.md](docs/RELEASING.md).
Two things there are worth knowing before you need them: the git tag *is* the
Swift Package Manager release, and pushing that tag does **not** publish to
CocoaPods — that step is a manual workflow, and it refuses to run until the tag
exists.

## Quick start

```swift
import Intempt

let intempt = try IntemptInstance.initialize(
    token: "your24characterSourceToken"
)

intempt.track(eventTitle: "Checkout Started", data: [
    "cart_value": 129.99,
    "item_count": 3,
])

intempt.identify(userId: "user@example.com", userAttributes: [
    "plan": "pro",
    "signup_date": Date(),
])
```

`initialize` is declared on `IntemptInstance`. The `Intempt` enum is a namespace
for constants (`sdkVersion`, `defaultFeedFields`), not an entry point.

Later, reach the same instance from anywhere with `IntemptInstance.mainInstance()`,
which returns an optional rather than trapping if you call it before `initialize`.

`initialize` throws rather than logging and continuing. The only credential is the
24-character source token created with the source (lowercase Crockford base32, no
prefix); a malformed token is a build-time integration error. Every request carries
`Authorization: Source <token>` and `X-Intempt-App-Id` (the app's bundle ID), and the
gateway resolves organisation, project and source from the token. There are no API
keys, org, project or source ids in the SDK.

## Public API

### Tracking

```swift
intempt.track(eventTitle: String, data: [String: IntemptType]?)
intempt.identify(userId: String, eventTitle: String, userAttributes: [String: IntemptType]?, data: [String: IntemptType]?)
intempt.group(accountId: String, eventTitle: String, accountAttributes: [String: IntemptType]?)
intempt.record(eventTitle: String, userId: String?, accountId: String?, data: ..., userAttributes: ..., accountAttributes: ...)
```

`identify` sets the **user**. `group` sets the **account** — Intempt's concept
for the company a user belongs to. `record` does both in one call.

### Commerce

```swift
intempt.productView(productId: String)
intempt.productAdd(productId: String, quantity: Int)
intempt.productOrdered(products: [(productId: String, quantity: Int)])
```

### Deep links

```swift
ContentView()
    .onOpenURL { url in intempt.handle(url: url) }   // custom schemes and universal links
```

In a UIKit app, call `handle(url:)` from `scene(_:willConnectTo:options:)`, `scene(_:continue:)` and
`scene(_:openURLContexts:)`, or from `application(_:open:options:)` and
`application(_:continue:restorationHandler:)`. Call `initialize` at app start, before the first link arrives.

A link with campaign parameters (`utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `gclid`, `gbraid`,
`wbraid`, `fbclid`) is queued as `Deep link opened`, and the call returns true. Other links are ignored. Only
those parameters and the scheme, host and path are sent; a value over 512 characters is dropped. A token in the
path is sent with it, so do not pass links that carry secrets in their path.

### Recommendations

```swift
intempt.products(feedId: "feed-id", count: 10) { result in
    // Result<[ProductRecommendation], IntemptError>
    if case .success(let products) = result {
        render(products)          // .productId, .title, .imageURL, .price
    }
}
```

Feeds take different inputs. A profile-input feed keys off the current profile
and needs no `productId`; a product-input feed returns an empty list until you
pass one. Both answer `200`, so asking the wrong kind looks like a profile with
no recommendations rather than a mistake.

`products` defaults `fields:` to `Intempt.defaultFeedFields` deliberately. An
unfielded request returns every catalog column including raw ML embedding
vectors — measured at **443x** the payload. Widen it on purpose, never by
omission.

### Feature flags

Flags are read by KEY over the `/flags/*` routes. Experiments and personalizations
are not flags: read them with `choose` (below).

```swift
intempt.boolVariation(key: "new_checkout", defaultValue: false) { on in
    on ? showNewCheckout() : showOldCheckout()
}

intempt.stringVariation(key: "pricing_cta", defaultValue: "Get started") { cta in
    button.setTitle(cta, for: .normal)
}

intempt.numberVariation(key: "results_per_page", defaultValue: 20) { n in … }
intempt.jsonVariation(key: "onboarding", defaultValue: .object([:])) { config in … }

// The untyped form, if you want the raw JSONValue.
intempt.variation(key: "new_checkout", defaultValue: .bool(false)) { value in … }
```

`defaultValue` is **required**, and that is the whole design. It is what you get
on a network failure, a timeout (2 s), an unknown key or a malformed response. No
flag call throws. A served value of the wrong type falls back to your default too
— a flag configured as a string and read as a bool returns your default, never
`true` — and `variationDetail` says `TYPE_MISMATCH`.

Each read is one `POST /v1/choose` request that names the key and asks for
`exposure: false`; the value comes from the `flags` map of the answer. The exposure
is queued when the value is read and sent in batches to `POST /v1/expose` (up to
100 per call, flushed every second and when the app goes to the background). There is
no stream and no downloaded flag store. When a read fails, the last-known value in
memory (at most 24 h old) is served with reason `.cached`. Pass
`disableExposure: true` to a read made ahead of rendering: it queues no exposure.

Every flag at once:

```swift
intempt.allFlags { values in       // FlagValues
    let on = values["new_checkout"]  // the first read of a key records its exposure
}
```

One `/v1/choose` request with `exposure: false`, which records nothing: the first read of each key from
the returned `FlagValues` records that key's exposure, once. `keys` and `count`
record nothing; `dictionary` records every key.

A bridge that copies the values out (React Native) reads them without exposure and reports each
key it uses itself:

```swift
let copy = values.snapshot()        // records NO exposure; values.peek("key") is the same for one key
values.expose("new_checkout")       // once per map, for each key actually used
```

`snapshot()` and `peek(_:)` record nothing: a key you use without calling `expose(_:)` is never
counted as exposed.

```swift
intempt.waitForInitialization { … }   // calls back immediately
```

Present so a call site ported from an SDK that polls a local flag store compiles
unchanged. `timeoutMs` is accepted and ignored.

```swift
intempt.variationDetail(key: "checkout-redesign", defaultValue: .bool(false)) { detail in … }
intempt.onFlagError = { error in … }   // FlagError { key, kind, status }
```

`variationDetail` returns `FlagDetail { value, reason, errorCode, error, variationId,
valueType, rule, variant }`. `reason` is the server's (`targeted`, `not_targeted`,
`not_in_rollout`, `off`, `killed`, `not_client_side`), `.cached`, `.unanswered`
for an answer without a known reason, or `.error` with an `errorCode`
(`FLAG_NOT_FOUND` for an invalid or unknown key, `TYPE_MISMATCH`,
`TARGETING_KEY_MISSING`, `GENERAL`). `onFlagError` is called for every failed
flag request.

### Experiments and personalizations

```swift
intempt.choose(names: ["home_hero"]) { choices in   // [Choice]
    let hero = choices.first { $0.name == "home_hero" }?.body
}
```

One `/optimization/choose-api` request; `groups:` selects by group. Pass `names`
or `groups`: leaving out both evaluates, and so exposes, every experience the
person is eligible for. `disableExposure: true` evaluates without recording. Any
failure completes with `[]`.

**No local evaluation.** The server buckets, so no second implementation can
disagree with it.

Assignment is derived from `profileId` by default, because that identifier is
present before and after someone signs in — deriving on `userId` re-buckets them
mid-session. Pass `FlagContext(...)` to override it.

### Consent

```swift
intempt.consent(action: .accept, validUntil: 31_536_000)
intempt.consent(action: .reject, validUntil: 0)
```

`validUntil` is how long the answer holds, in seconds from now; the SDK sends the
absolute expiry (epoch milliseconds) the endpoint expects, so `0` expires now.

`.reject` **enforces** the decision: collection stops and the queue is purged.
The withdrawal record itself is preserved and still transmitted — it's the
evidence the user objected, and dropping it would mean the objection is
recorded nowhere.

### Privacy

```swift
intempt.optOut()          // stop collecting AND discard what's queued
intempt.optIn()
intempt.hasOptedOut()
intempt.logOut()          // rotate anonymous identity
intempt.reset()           // new identity, empty queue
```

The opt-out is stored per instance name and holds across app launches until `optIn()` or
`consent(action: .accept, ...)`.
While opted out no exposure is sent. Flag and `choose` reads still answer, and still send the profile id.

### Geolocation

```swift
IntemptInstance.initialize(
    token: sourceToken,
    useIPAddressForGeolocation: false)
```

Intempt derives country, region and city server-side from the address a request already
arrives on (on by default, matching mixpanel-swift). The device never reads or sends its own
address — the SDK sends `?ip=1`/`?ip=0` and the platform discards the connection address
after resolving it. Leaving this on means the app collects Coarse Location; the shipped
privacy manifest declares it, so set this to `false` before release if you don't want to.

### Delivery

```swift
intempt.flush()                   // fire and forget
intempt.flush { sent in ... }      // completion carries the count
intempt.flushInterval = 30         // seconds; 0 disables the timer
intempt.onDeliveryFailure = { failure in … }   // DeliveryFailure
```

`track` and the other recording calls return only whether the event was queued;
they never throw for a delivery problem. Each batch, and each consent, is sent
once. A 503 or 429 gets one resend after `Retry-After` (clamped to 1–60 s). Any
other answer drops it, and so does a request that may have reached the server
but was never answered (a timeout). Only a request that never reached the server
(offline, DNS, refused, TLS handshake) is kept for the next flush.
`onDeliveryFailure` hears every drop, and every kept batch once, as
`DeliveryFailure { kind: transport | terminal | dropped, status, eventCount,
eventIds, retryAfter, terminal }`. Push webhooks and feed reads keep their own
status classification. See [docs/CONTRACT.md](docs/CONTRACT.md#failure-policy).

### Autocapture (iOS, tvOS)

```swift
intempt.autocapture.configure(.all)
intempt.autocapture.start()
```

Or pick the families you want:

```swift
intempt.autocapture.configure(AutocaptureOptions(
    screens: true,        // UIViewController appeared      -> "View screen"
    taps: true,           // UIControl action, e.g. a button -> "Action"
    controlChanges: true, // UIControl value changed         -> "Edit Field"
    screenExits: true,    // disappeared, carries dwell time -> "Leave screen"
    rawTouches: true      // taps NOT on a UIControl         -> "Touch"
))
```

`taps` and `rawTouches` are separate on purpose: a button press already emits
*Action*, so counting it as a *Touch* too would double-count every press.
`rawTouches` covers what the first one misses — taps that land on plain views.

Off by default, and **nothing is swizzled until `start()`**. `.all` turns on all
five; `.none` is the other preset.

**What a user types is never captured.** The contents of a `UITextField` or `UITextView`
are never read, and a secure text field is skipped entirely. An *Edit Field* event says a
field changed, not what it changed to. A button's title and a switch's state still come
through. To send a typed value on purpose, pass it in `track()` or `record()`. This is the
same rule the web and Android SDKs follow: see
[Autocapture and automatic events](https://docs.intempt.com/api/sdk/autocapture).

### Push (APNs)

```swift
intempt.setPushToken(deviceToken)   // didRegisterForRemoteNotificationsWithDeviceToken
intempt.trackPushOpen(userInfo)     // userNotificationCenter(_:didReceive:)
intempt.trackPushReceived(userInfo) // didReceiveRemoteNotification, incl. silent
```

Pass the **raw `Data`**. Do not stringify it first: the widespread
`token.description` idiom has produced the literal `"32 bytes"` since iOS 13,
and `setPushToken` returns `false` rather than registering that. The token is
sent as `apns_token_` on an *App Install/Upgrade* event, which is how
the destinations job finds the device.

APNs only. There is no Firebase or FCM dependency at any layer.

`trackPushOpen` and `trackPushReceived` do two things. They queue an analytics
event, and they report the outcome to Intempt's push webhook so the send's own
delivered / bounced / opened numbers move — the same webhook and the same three
statuses the Android SDK reports. `trackPushReceived` reports `bounced` instead
of `delivered` when the system will not display the notification — both when the
user has denied notifications and when they have never been prompted. That is
what Android's `checkSelfPermission(POST_NOTIFICATIONS) == PERMISSION_GRANTED`
means: only granted counts as a delivery.

Neither call does anything for a notification Intempt did not send: with no
Intempt metadata in the payload, no request is made.

One platform limit worth knowing before you read the numbers. iOS only wakes
your app for a notification that is `content-available` or `mutable-content`, or
that arrives while the app is in the foreground. A plain alert delivered to a
backgrounded app is never seen by any code, so it is never reported as
delivered.

**Today that means `delivered` and `bounced` fire only for a push that arrives
while your app is in the foreground.** Intempt composes the APNs payload, and it
does not currently set `mutable-content`, so a Notification Service Extension is
never invoked for an Intempt-sent push — adding one on your side would not change
the numbers. `opened` has no such limit and is reported for every tap.

If you send Intempt pushes through your own sender and set `mutable-content: 1`,
calling `trackPushReceived` from a service extension does give full delivery
coverage. The call works from either process.

## Property types

`IntemptType` accepts `String`, `Int`, `UInt`, `Double`, `Float`, `Bool`,
`Date`, `URL`, `NSNull`, `NSNumber`, and arrays/dictionaries of the same,
nested to any depth. Values that cannot survive the wire — `NaN`, `infinity` —
are rejected at the call boundary rather than serialized as the string `"nan"`.

## Data on disk

Events land in SQLite (WAL mode) under `Library/`, excluded from iCloud and
iTunes backup, with iOS data protection set to
`COMPLETEUNTILFIRSTUSERAUTHENTICATION` so a background flush cannot hang on a
locked screen. The queue is capped at 5,000 events; past that the oldest are
evicted, so an offline device cannot fill the user's disk.

A batch is deleted **only** after the server acknowledges it. Not before the
POST, and never as a blanket delete.

## Testing

```bash
swift test
```

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
