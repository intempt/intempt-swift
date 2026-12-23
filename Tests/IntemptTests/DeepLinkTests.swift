import XCTest

@testable import Intempt

final class DeepLinkTests: IntemptTestCase {

    private func makeSDK(_ name: String = "links") throws -> IntemptInstance {
        try IntemptInstance.makeForTesting(instanceName: name, store: defaults, databaseDirectory: tempDir)
    }

    private func link(_ string: String) throws -> URL {
        try XCTUnwrap(URL(string: string))
    }

    private func values(_ string: String) throws -> [String: String]? {
        DeepLink(try link(string))?.data.compactMapValues { $0 as? String }
    }

    func testEveryAllowedParameterIsKeptUnderItsOwnName() throws {
        let query = DeepLink.allowed.sorted().map { "\($0)=v_\($0)" }.joined(separator: "&")

        let data = try XCTUnwrap(values("https://shop.example/p?\(query)"))

        for name in DeepLink.allowed {
            XCTAssertEqual(data[name], "v_\(name)")
        }
        XCTAssertEqual(data.count, DeepLink.allowed.count + 1)
        XCTAssertEqual(data["url"], "https://shop.example/p")
    }

    func testNothingElseOfTheLinkIsKept() throws {
        let data = try values("https://user:secret@shop.example/p?utm_term=shoes&token=abc&gclid=g1#frag")

        XCTAssertEqual(data, ["gclid": "g1", "url": "https://shop.example/p"])
    }

    func testCustomSchemeLinkIsReported() throws {
        XCTAssertEqual(try values("shop://item/1?gclid=x"), ["gclid": "x", "url": "shop://item/1"])
    }

    func testLinkWithoutCampaignParametersIsIgnored() throws {
        let sdk = try makeSDK()

        XCTAssertFalse(sdk.handle(url: try link("https://shop.example/p")))
        XCTAssertFalse(sdk.handle(url: try link("https://shop.example/p?token=abc")))
        XCTAssertEqual(sdk.queuedEventCount(), 0)
    }

    func testEmptyAndOverlongValuesAreDropped() throws {
        let long = String(repeating: "a", count: DeepLink.maxValueLength + 1)

        let data = try values("shop://p?gclid=\(long)&utm_source=&utm_medium=cpc")

        XCTAssertEqual(data, ["utm_medium": "cpc", "url": "shop://p"])
    }

    func testTheSameLinkDeliveredTwiceIsReportedOnce() throws {
        let sdk = try makeSDK()
        let url = try link("shop://p?gclid=x")

        XCTAssertTrue(sdk.handle(url: url))
        XCTAssertFalse(sdk.handle(url: url))
        XCTAssertTrue(sdk.handle(url: try link("shop://p?gclid=y")))
        XCTAssertEqual(sdk.queuedEventCount(), 2)
    }

    func testOptedOutInstanceReportsNothingEvenAfterRestart() throws {
        try makeSDK().optOut()

        let second = try makeSDK()

        XCTAssertFalse(second.handle(url: try link("shop://p?gclid=x")))
        XCTAssertEqual(second.queuedEventCount(), 0)
    }

    func testDeepLinkGoesOutAsATrackEvent() throws {
        let session = MockSession()
        let sdk = try IntemptInstance.makeForTesting(
            store: defaults, databaseDirectory: tempDir,
            network: Network(session: session, host: "example.invalid"))

        XCTAssertTrue(sdk.handle(url: try link("shop://p?fbclid=f1&utm_source=meta")))
        sdk.flush()
        waitUntil("the event is sent") { session.requestCount == 1 }

        let entry = try XCTUnwrap((session.bodies.first?["track"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["name"] as? String, "Deep link opened")
        XCTAssertEqual(entry["type"] as? String, "track")
        let payload = try XCTUnwrap((entry["payload"] as? [[String: Any]])?.first)
        let data = try XCTUnwrap(payload["data"] as? [String: String])
        XCTAssertEqual(data, ["fbclid": "f1", "utm_source": "meta", "url": "shop://p"])
    }
}
