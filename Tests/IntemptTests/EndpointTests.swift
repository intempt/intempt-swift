import XCTest

@testable import Intempt

/// SSDK-2: every route is a short, source-token route (contracts.md C-7.2b). The token identifies
/// the source, so no org, project or source id appears in any path.
final class EndpointTests: XCTestCase {

    func testTrackPathCarriesTheGeolocationFlag() {
        XCTAssertEqual(Endpoint.track(useIPForGeolocation: true).path, "/track?ip=1")
        XCTAssertEqual(Endpoint.track(useIPForGeolocation: false).path, "/track?ip=0")
        XCTAssertEqual(
            Endpoint.track(useIPForGeolocation: true).url()?.absoluteString,
            "https://api.intempt.com/v1/track?ip=1")
    }

    func testOnlyTrackCarriesTheFlag() {
        for e in [Endpoint.consents, .choose, .expose, .feed(feedId: "1")] {
            XCTAssertFalse(e.path.contains("ip="), e.path)
        }
    }

    func testShortRoutes() {
        XCTAssertEqual(Endpoint.consents.path, "/consents/data")
        XCTAssertEqual(Endpoint.choose.path, "/choose")
        XCTAssertEqual(Endpoint.expose.path, "/expose")
        XCTAssertEqual(Endpoint.feed(feedId: "7").path, "/feeds/7/data")
        XCTAssertEqual(
            Endpoint.choose.url()?.absoluteString, "https://api.intempt.com/v1/choose")
    }

    func testNoRouteNamesAnOrgProjectSourceOrTheOldFamilies() {
        let all: [Endpoint] = [
            .track(useIPForGeolocation: true), .consents, .choose, .expose, .feed(feedId: "7"),
        ]
        for e in all {
            for banned in ["/projects/", "/sources/", "/optimization/", "/flags/"] {
                XCTAssertFalse(e.path.contains(banned), "\(e.path) contains \(banned)")
            }
        }
    }

    func testThePushWebhookStaysOnItsOwnRootRoute() {
        XCTAssertEqual(Endpoint.pushNotificationWebhook.path, "/webhooks/events/push-notification")
        XCTAssertEqual(Endpoint.pushNotificationWebhook.versionPrefix, "")
        XCTAssertEqual(Endpoint.choose.versionPrefix, "/v1")
    }

    func testConstantsMatchWireContract() {
        XCTAssertEqual(APIConstants.host, "https://api.intempt.com/v1")
        XCTAssertEqual(APIConstants.maxBatchSize, 50)
        XCTAssertEqual(EventConstants.eventIdPrefix, "ev_")
    }

    /// The old Obj-C SDK treated 401/429/500 as success and then deleted the
    /// batch. These must be classified, not conflated.
    func testRetryableStatusClassification() {
        for s in [408, 429, 500, 502, 503, 504] {
            XCTAssertTrue(APIConstants.retryableStatuses.contains(s), "\(s) should be retryable")
        }
        for s in [400, 401, 402, 403, 404, 422] {
            XCTAssertFalse(APIConstants.retryableStatuses.contains(s), "\(s) must be terminal")
        }
    }

    /// R6 (Beso, 2026-11-13): send-once narrows only event and consent delivery. The shared set
    /// above still serves push webhooks and personalization unchanged.
    func testDeliveryResendsOnlyOn429And503() {
        XCTAssertEqual(APIConstants.deliveryResendStatuses, [429, 503])
        XCTAssertTrue(APIConstants.deliveryResendStatuses.isSubset(of: APIConstants.retryableStatuses))
    }
}
