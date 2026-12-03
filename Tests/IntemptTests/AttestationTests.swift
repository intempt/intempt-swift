import XCTest

@testable import Intempt

final class AttestationTests: XCTestCase {
    private struct Fixed: AttestationProvider {
        let result: Result<String, Error>
        func attest() async throws -> String { try result.get() }
    }

    private struct Hangs: AttestationProvider {
        func attest() async throws -> String {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return "late"
        }
    }

    private let request = HandshakeRequest(
        identification: .init(sourceId: "s", profileId: "p", userId: nil),
        sessionId: "sess",
        device: ["os": "ios"],
        attestation: nil
    )

    func testProofIsSentAsPlatformAndToken() async throws {
        let proof = await AttestationResolver.resolve(Fixed(result: .success("tok")))
        XCTAssertEqual(proof, HandshakeAttestation(platform: "ios", token: "tok"))
        let withProof = HandshakeRequest(
            identification: request.identification, sessionId: request.sessionId,
            device: request.device, attestation: proof)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(withProof)) as? [String: Any])
        XCTAssertEqual(json["attestation"] as? [String: String], ["platform": "ios", "token": "tok"])
    }

    func testNoProviderOmitsTheField() async throws {
        let proof = await AttestationResolver.resolve(nil)
        XCTAssertNil(proof)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertNil(json["attestation"])
    }

    func testAThrowingProviderStillLetsTheHandshakeGoOutWithoutProof() async {
        struct Boom: Error {}
        let proof = await AttestationResolver.resolve(Fixed(result: .failure(Boom())))
        XCTAssertNil(proof)
    }

    func testAHangingProviderIsCutOffAtTheTimeout() async {
        let proof = await AttestationResolver.resolve(Hangs(), timeout: 0.1)
        XCTAssertNil(proof)
    }

    func testABlankTokenCountsAsNoProof() async {
        let proof = await AttestationResolver.resolve(Fixed(result: .success("  ")))
        XCTAssertNil(proof)
    }
}
