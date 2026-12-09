import Foundation

/// Supplies the App Attest object or assertion for the session handshake (contracts C-5.2,
/// OQ-11). The app implements it so the SDK carries no DeviceCheck dependency of its own.
public protocol AttestationProvider: Sendable {
    /// May throw; the SDK treats any failure as "no proof".
    func attest() async throws -> String
}

/// `attestation` field of the handshake request.
public struct HandshakeAttestation: Codable, Equatable, Sendable {
    public static let ios = "ios"
    public let platform: String
    public let token: String
}

/// C-5.2 request body. A nil `attestation` is omitted from the JSON by the synthesized encoder.
public struct HandshakeRequest: Codable, Equatable, Sendable {
    public struct Identification: Codable, Equatable, Sendable {
        public let sourceId: String
        public let profileId: String
        public let userId: String?
    }

    public let identification: Identification
    public let sessionId: String
    public let device: [String: String]
    public let attestation: HandshakeAttestation?
}

/// Every failure (throw, timeout, empty token) returns nil so the handshake is still sent
/// without proof: only the server's enforce mode may turn a missing proof into a 403.
enum AttestationResolver {
    static let timeout: TimeInterval = 5

    static func resolve(
        _ provider: AttestationProvider?,
        timeout: TimeInterval = AttestationResolver.timeout
    ) async -> HandshakeAttestation? {
        guard let provider else { return nil }
        let token: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { try? await provider.attest() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let token, !token.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return HandshakeAttestation(platform: HandshakeAttestation.ios, token: token)
    }
}
