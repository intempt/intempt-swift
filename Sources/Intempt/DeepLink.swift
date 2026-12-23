//
//  DeepLink.swift
//  Intempt
//
//  Copyright © 2026 Intempt Technologies, Inc.
//  Licensed under the Apache License, Version 2.0.
//

import Foundation

/// The campaign parameters of a link that opened the app.
///
/// Only the allow-listed parameters and the link without its query, fragment and credentials
/// are kept. The platform decides whether the link came from an ad.
struct DeepLink {
    static let allowed: Set<String> = [
        "gclid", "gbraid", "wbraid", "fbclid", "utm_source", "utm_medium", "utm_campaign", "utm_content",
    ]
    /// A longer value is dropped, never cut: a cut click id is a wrong one.
    static let maxValueLength = 512

    let data: [String: IntemptType]

    /// Nil when the link has no allow-listed parameter.
    init?(_ url: URL) {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        var found: [String: String] = [:]
        for item in parts.queryItems ?? [] where Self.allowed.contains(item.name) {
            guard let value = item.value, !value.isEmpty, value.count <= Self.maxValueLength else { continue }
            if found[item.name] == nil { found[item.name] = value }
        }
        guard !found.isEmpty else { return nil }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        if let stripped = parts.string { found["url"] = stripped }
        data = found
    }
}
