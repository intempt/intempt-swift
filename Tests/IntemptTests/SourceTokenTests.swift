import XCTest

@testable import Intempt

final class SourceTokenTests: XCTestCase {

    private func b64url(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func token(_ claims: [String: Any]) -> String {
        "eyJhbGciOiJIUzI1NiJ9.\(b64url(claims)).c2ln"
    }

    private let valid: [String: Any] = ["org": "acme", "project": "web", "source": "123"]

    func testClaimsAreDecodedFromThePayload() throws {
        let c = try IntemptCredentials(token: token(valid))
        XCTAssertEqual(c.claims, .init(org: "acme", project: "web", source: "123"))
    }

    func testNumericSourceClaimStaysExact() throws {
        let c = try IntemptCredentials(
            token: token(["org": "o", "project": "p", "source": 9_007_199_254_740_993]))
        XCTAssertEqual(c.claims?.source, "9007199254740993")
    }

    func testSignatureIsNotVerified() throws {
        XCTAssertNoThrow(try IntemptCredentials(token: "h.\(b64url(valid)).not-a-real-signature"))
    }

    func testMissingOrEmptyClaimThrows() {
        for claim in ["org", "project", "source"] {
            var missing = valid
            missing.removeValue(forKey: claim)
            XCTAssertThrowsError(try IntemptCredentials(token: token(missing)), claim)
            var empty = valid
            empty[claim] = "  "
            XCTAssertThrowsError(try IntemptCredentials(token: token(empty)), claim)
        }
    }

    func testMalformedTokensThrowMalformedSourceToken() {
        let bad = [
            "", "abc", "a.b", "a.b.c.d", "a..c", ".b.c", "a.b.",
            "h.!!!notbase64!!!.s", "h.\(Data("not json".utf8).base64EncodedString()).s",
            "h.\(Data("[1,2]".utf8).base64EncodedString()).s",
        ]
        for t in bad {
            XCTAssertThrowsError(try IntemptCredentials(token: t), t) { error in
                guard case .malformedSourceToken = error as? IntemptError else {
                    return XCTFail("wrong error for \(t): \(error)")
                }
            }
        }
    }

    func testErrorAndDescriptionNeverContainTheToken() throws {
        let t = token(valid)
        let c = try IntemptCredentials(token: t)
        XCTAssertFalse(String(describing: c).contains(t))
        XCTAssertFalse(String(reflecting: c).contains(t))
        var dumped = ""
        dump(c, to: &dumped)
        XCTAssertFalse(dumped.contains(t))
        XCTAssertFalse(
            IntemptError.malformedSourceToken(reason: "x").description.contains("eyJ"))
    }

    func testRequestsCarrySourceAuthorizationAndAppId() throws {
        let t = token(valid)
        let creds = try IntemptCredentials(token: t)
        let req = try Network().makeRequest(
            endpoint: .track(org: "acme", project: "web", sourceId: "123", useIPForGeolocation: true),
            credentials: creds, body: ["track": []])
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Source " + t)
        XCTAssertEqual(
            req.value(forHTTPHeaderField: "X-Intempt-App-Id"), Bundle.main.bundleIdentifier)
    }

    func testLegacyApiKeyStillSendsBasicWithoutAppId() throws {
        let creds = try IntemptCredentials(apiKey: "pfx.secret")
        let req = try Network().makeRequest(
            endpoint: .track(org: "a", project: "b", sourceId: "1", useIPForGeolocation: true),
            credentials: creds, body: ["track": []])
        XCTAssertEqual(
            req.value(forHTTPHeaderField: "Authorization"),
            "Basic " + Data("pfx:secret".utf8).base64EncodedString())
        XCTAssertNil(req.value(forHTTPHeaderField: "X-Intempt-App-Id"))
    }

    func testInitializeWithTokenDerivesIdentifiersFromClaims() throws {
        let instance = try IntemptInstance.initialize(
            token: token(valid), instanceName: "token-init-\(UUID().uuidString)")
        XCTAssertEqual(instance.orgId, "acme")
        XCTAssertEqual(instance.projectId, "web")
        XCTAssertEqual(instance.sourceId, "123")
    }

    func testInitializeWithTokenAndApiKeyIsAnError() {
        XCTAssertThrowsError(
            try IntemptInstance.initialize(token: token(valid), apiKey: "pfx.secret")
        ) { XCTAssertEqual($0 as? IntemptError, .conflictingCredentials) }
    }

    func testInitializeWithMalformedTokenThrows() {
        XCTAssertThrowsError(try IntemptInstance.initialize(token: "nope"))
    }
}
