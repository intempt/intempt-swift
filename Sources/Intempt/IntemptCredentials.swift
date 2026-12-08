//
//  IntemptCredentials.swift
//  Intempt
//
//  Copyright © 2026 Intempt Technologies, Inc.
//  Licensed under the Apache License, Version 2.0.
//
import Foundation

/// The per-source token (contracts.md C-7.2b): 24 characters of lowercase Crockford base32, no
/// prefix, no dots. It is opaque: org, project and source are resolved by the gateway, so the SDK
/// reads nothing out of it and holds no other credential.
struct IntemptCredentials: Equatable {
    private let token: String

    private static let shape = try! NSRegularExpression(pattern: "^[0-9a-hjkmnp-tv-z]{24}$")

    /// Throws rather than crashing, and never echoes the input: an Error carrying a token ends up
    /// in integrator logs and crash reporters.
    init(token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard Self.shape.firstMatch(in: trimmed, range: range) != nil else {
            throw IntemptError.malformedSourceToken(
                reason: "expected the 24-character source token created with the source")
        }
        self.token = trimmed
    }

    var authorizationHeader: String { "Source " + token }

    /// The mobile source type has the gateway check the caller's bundle id.
    var appId: String? {
        Self.appId(
            bundleURL: Bundle.main.bundleURL, bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    /// An app extension (notification service, share) runs with its own bundle id, which no source
    /// lists in `appIds`; the host app's is the one the gateway knows. The host is the `.app` two
    /// levels above `Host.app/PlugIns/Ext.appex`, and its id falls back to the extension's own when
    /// it cannot be read, rather than sending nothing.
    static func appId(
        bundleURL: URL,
        bundleIdentifier: String?,
        hostBundleIdentifier: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> String? {
        guard bundleURL.pathExtension == "appex" else { return bundleIdentifier }
        let host = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        return hostBundleIdentifier(host) ?? bundleIdentifier
    }

    /// Names the credential in logs and cache keys without revealing it: FNV-1a, 32 bits. Not a
    /// security hash; 8 hex characters of a 120-bit secret identify nothing.
    var fingerprint: String {
        var hash: UInt32 = 2_166_136_261
        for byte in token.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 8 - hex.count) + hex
    }
}

// Redacted on purpose: `String(describing:)`, `dump()` and Mirror-based logging would otherwise
// print the token in plaintext.
extension IntemptCredentials: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    var description: String { "IntemptCredentials(token: <redacted>, fingerprint: \(fingerprint))" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["token": "<redacted>"], displayStyle: .struct)
    }
}
