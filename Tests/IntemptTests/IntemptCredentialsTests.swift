import XCTest

@testable import Intempt

final class IntemptCredentialsTests: XCTestCase {

    static let token = "0123456789abcdefghjkmnpq"

    func testAShortTokenIsAcceptedAndSentAsSource() throws {
        let credentials = try IntemptCredentials(token: Self.token)
        XCTAssertEqual(credentials.authorizationHeader, "Source " + Self.token)
    }

    func testSurroundingWhitespaceIsTrimmed() throws {
        let credentials = try IntemptCredentials(token: "  \(Self.token)\n")
        XCTAssertEqual(credentials.authorizationHeader, "Source " + Self.token)
    }

    func testAnythingButTwentyFourLowercaseCrockfordCharsIsRejected() {
        let bad = [
            "", "short", String(Self.token.dropLast()), Self.token + "a",
            Self.token.uppercased(),
            "0123456789abcdefghjkmnpi",  // i is not Crockford
            "0123456789abcdefghjkmnpl", "0123456789abcdefghjkmnpo", "0123456789abcdefghjkmnpu",
            "pfx.secret", "aaa.bbb.ccc",
            "0123456789abcdefghjkmn-q",
        ]
        for value in bad {
            XCTAssertThrowsError(try IntemptCredentials(token: value), value) { error in
                guard case IntemptError.malformedSourceToken = error else {
                    return XCTFail("wrong error for \(value): \(error)")
                }
            }
        }
    }

    func testTheErrorNeverCarriesTheTokenText() {
        let leaky = "0123456789abcdefghjkmnpiX"
        XCTAssertThrowsError(try IntemptCredentials(token: leaky)) { error in
            XCTAssertFalse("\(error)".contains(leaky))
        }
    }

    func testDescriptionDumpAndMirrorNeverPrintTheToken() throws {
        let credentials = try IntemptCredentials(token: Self.token)
        var dumped = ""
        dump(credentials, to: &dumped)
        for text in ["\(credentials)", String(reflecting: credentials), dumped] {
            XCTAssertFalse(text.contains(Self.token), text)
        }
    }

    func testTheFingerprintIsStableShortAndNotTheToken() throws {
        let a = try IntemptCredentials(token: Self.token)
        let b = try IntemptCredentials(token: "zzzzzzzzzzzzzzzzzzzzzzzz")
        XCTAssertEqual(a.fingerprint, try IntemptCredentials(token: Self.token).fingerprint)
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
        XCTAssertEqual(a.fingerprint.count, 8)
        XCTAssertFalse(Self.token.contains(a.fingerprint))
    }

    func testTheAppIdIsTheBundleIdentifier() throws {
        XCTAssertEqual(
            try IntemptCredentials(token: Self.token).appId, Bundle.main.bundleIdentifier)
    }

    func testAnExtensionSendsItsHostAppsBundleIdentifierNotItsOwn() {
        let appex = URL(fileURLWithPath: "/Apps/Shop.app/PlugIns/Notify.appex")
        var asked: URL?
        let id = IntemptCredentials.appId(
            bundleURL: appex, bundleIdentifier: "com.example.shop.notify",
            hostBundleIdentifier: {
                asked = $0
                return "com.example.shop"
            })
        XCTAssertEqual(id, "com.example.shop")
        XCTAssertEqual(asked?.path, "/Apps/Shop.app")
    }

    func testAnExtensionWhoseHostCannotBeReadFallsBackToItsOwnIdentifier() {
        let appex = URL(fileURLWithPath: "/Apps/Shop.app/PlugIns/Notify.appex")
        XCTAssertEqual(
            IntemptCredentials.appId(
                bundleURL: appex, bundleIdentifier: "com.example.shop.notify",
                hostBundleIdentifier: { _ in nil }),
            "com.example.shop.notify")
    }

    func testAnAppKeepsItsOwnBundleIdentifier() {
        let app = URL(fileURLWithPath: "/Apps/Shop.app")
        XCTAssertEqual(
            IntemptCredentials.appId(
                bundleURL: app, bundleIdentifier: "com.example.shop",
                hostBundleIdentifier: { _ in "wrong" }),
            "com.example.shop")
    }
}
