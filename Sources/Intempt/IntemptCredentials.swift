//
//  IntemptCredentials.swift
//  Intempt
//
//  Copyright © 2026 Intempt Technologies, Inc.
//  Licensed under the Apache License, Version 2.0.
//
//  No mixpanel-swift equivalent: Mixpanel authenticates with a flat project
//  token. Intempt issues `prefix.secret` keys (auth/ApiKeyService.java:389-392,
//  ApiKeyEntity.java:41) presented as HTTP Basic, matching intemptjs
//  (autoTracker.module.ts:177-179).
//
import Foundation

/// Parsed API key. The wire form is literally `prefix.secret`; the prefix is
/// the lookup key server-side and the secret is hashed for comparison.
struct IntemptCredentials: Equatable {
    let prefix: String
    let secret: String
    private let isSourceToken: Bool

    /// Splits on the FIRST dot only — a secret may itself contain dots, and
    /// truncating it would authenticate with a partial credential.
    ///
    /// Throws rather than crashing. The old Obj-C SDK called
    /// `objectAtIndex:1` unguarded, so any key without a dot raised
    /// NSRangeException and took the host app down (audit finding F-02).
    init(apiKey: String) throws {
        let parts = apiKey.split(
            separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
            !parts[0].isEmpty,
            !parts[1].isEmpty
        else {
            // Length only — never key material. An Error carrying the raw key
            // ends up in integrator logs and crash reporters.
            throw IntemptError.malformedAPIKey(length: apiKey.count)
        }
        prefix = String(parts[0])
        secret = String(parts[1])
        isSourceToken = false
    }

    /// Per-source client token (contracts.md C-7.2): `<header>.<payload>.<signature>`.
    /// Only the payload is read, for org/project/source. The signature is not checked: the
    /// server verifies it on every request and the SDK holds no key to do so.
    init(token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3, !segments.contains(where: \.isEmpty) else {
            throw IntemptError.malformedSourceToken(
                reason: "expected <header>.<payload>.<signature>")
        }
        var base64 = segments[1].replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw IntemptError.malformedSourceToken(reason: "payload is not base64url JSON")
        }
        // NSNumber is accepted because a source id is a 64-bit long; String(describing:) keeps
        // it exact where a Double round-trip would not.
        func claim(_ name: String) throws -> String {
            let raw = payload[name]
            let value = (raw as? String) ?? (raw as? NSNumber).map { "\($0)" }
            guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw IntemptError.malformedSourceToken(reason: "claim \"\(name)\" is missing")
            }
            return value
        }
        let parsed = TokenClaims(
            org: try claim("org"), project: try claim("project"), source: try claim("source"))
        claims = parsed
        prefix = "source:\(parsed.source)"
        secret = trimmed
        isSourceToken = true
    }

    struct TokenClaims: Equatable {
        let org: String
        let project: String
        let source: String
    }

    private(set) var claims: TokenClaims? = nil

    /// The `Authorization` value for whichever credential this is.
    var authorizationHeader: String {
        isSourceToken ? "Source " + secret : basicAuthHeader
    }

    /// Mobile source type (contracts.md C-7.2 PROPOSED): the server checks the caller's bundle id.
    var appId: String? {
        isSourceToken ? Bundle.main.bundleIdentifier : nil
    }

    /// `Authorization: Basic base64(prefix:secret)`.
    var basicAuthHeader: String {
        let raw = "\(prefix):\(secret)"
        return "Basic " + Data(raw.utf8).base64EncodedString()
    }
}

// Redacted on purpose: `String(describing:)`, `dump()` and Mirror-based
// logging would otherwise print the secret in plaintext.
extension IntemptCredentials: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        "IntemptCredentials(prefix: \(prefix), secret: <redacted>)"
    }
    var debugDescription: String { description }
}

// CustomStringConvertible alone is NOT enough: `dump()` and any Mirror-based
// logger walk stored properties directly and would print the secret. A test
// caught this. Supplying a custom Mirror closes the reflection path too.
extension IntemptCredentials: CustomReflectable {
    var customMirror: Mirror {
        Mirror(
            self,
            children: ["prefix": prefix, "secret": "<redacted>"],
            displayStyle: .struct)
    }
}
