//
//  Constants.swift
//  Intempt
//
//  Structure adapted from mixpanel-swift's Constants.swift
//  (https://github.com/mixpanel/mixpanel-swift)
//  Copyright © 2016 Mixpanel. All rights reserved.
//  Licensed under the Apache License, Version 2.0.
//
//  Modifications by Intempt Technologies, Inc. (Apache License 2.0, §4(b)):
//    - All values are Intempt's: endpoints, batch sizing and the event-id
//      prefix come from the verified intemptjs wire contract, not upstream.
//    - Retry/backoff numbers are retained from upstream, which has run them
//      in production for years.
//
import Foundation

enum APIConstants {
    /// Gateway root. Webhook routes are registered directly under it, with no
    /// version segment — `PushSourceDataRoutes.java` lists
    /// `/webhooks/events/push-notification` alongside `/v1/{orgName}/...`, so
    /// the two families genuinely differ by more than a path.
    static let rootHost = "https://api.intempt.com"

    /// Production ingestion host. Every versioned path below is appended to this.
    static let host = rootHost + "/v1"

    /// Matches intemptjs's RequestBatcher batch size.
    static let maxBatchSize = 50

    /// Seconds between timer-driven flushes.
    static let flushInterval: TimeInterval = 60

    /// Statuses worth retrying, for push webhooks and personalization. Everything else non-2xx is
    /// terminal — the old Obj-C SDK treated all of them as success and deleted the batch.
    static let retryableStatuses: Set<Int> = [408, 429, 500, 502, 503, 504]

    /// Event and consent delivery narrow `retryableStatuses` to these, with one resend
    /// (INT-7436, round-2 CONTRACT S1). Every other answer is final there: a 500 or a 408 may
    /// already have been processed, so resending risks a duplicate. Kept separate from the shared
    /// set by ruling R6 (Beso, 2026-11-13): send-once must not change push or feeds.
    static let deliveryResendStatuses: Set<Int> = [429, 503]

    /// Bounds, in seconds, on the wait before that one resend. `Retry-After` is clamped into
    /// them; without the header the wait is the floor.
    static let minResendDelay: TimeInterval = 1
    static let maxResendDelay: TimeInterval = 60
}

enum QueueConstants {
    /// Hard ceiling on locally-stored events. Beyond this the oldest are
    /// evicted, so an offline device cannot fill the user's disk.
    static let maxQueueSize = 5000

    /// A consent kept because it never reached the server (offline) is
    /// dropped once older than this, or it parks the queue head forever.
    /// Android's `CONSENT_MAX_AGE_DAYS`.
    static let consentMaxAge: TimeInterval = 30 * 24 * 60 * 60
}

enum EventConstants {
    /// intemptjs generates ids as `ev_<uuid>`; ingestion and downstream
    /// dedup rely on that prefix.
    static let eventIdPrefix = "ev_"
}

/// Every endpoint a client SDK talks to: the short source-token routes of contracts.md C-7.2b, plus
/// the push webhook the Android SDK already posts to. The token names the source, so no path
/// carries an org, project or source id.
enum Endpoint {
    /// Batched events: identify, group, record, track, product all funnel here as one mixed-type
    /// `{"track":[...]}` envelope.
    ///
    /// `?ip=1` lets Intempt derive country, region and city from the address the request already
    /// arrives on; `?ip=0` asks it not to. Copied from mixpanel-swift's `useIPAddressForGeolocation`.
    case track(useIPForGeolocation: Bool)
    /// Consent is separate, unbatched and sent immediately.
    case consents
    /// Experiments, personalizations and flags in one answer. Flags and choices are read with
    /// `exposure: false`; the exposure goes to `.expose` when app code reads the value.
    case choose
    /// Batched exposures, 1..100 per call.
    case expose
    /// Product recommendation feeds.
    case feed(feedId: String)
    /// Push delivery, bounce and open reports. Org and project travel in the body, because the ids
    /// come from the notification's own payload.
    case pushNotificationWebhook

    var path: String {
        switch self {
        case .track(let useIPForGeolocation):
            return "/track?ip=" + (useIPForGeolocation ? "1" : "0")
        case .consents: return "/consents/data"
        case .choose: return "/choose"
        case .expose: return "/expose"
        case .feed(let feedId): return "/feeds/\(feedId)/data"
        case .pushNotificationWebhook: return "/webhooks/events/push-notification"
        }
    }

    /// `/v1` for the short routes, nothing for the webhook.
    var versionPrefix: String {
        switch self {
        case .pushNotificationWebhook: return ""
        case .track, .consents, .choose, .expose, .feed: return "/v1"
        }
    }

    func url(host: String = APIConstants.rootHost) -> URL? {
        URL(string: host + versionPrefix + path)
    }
}
