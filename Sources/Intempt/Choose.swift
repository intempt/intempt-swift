import Foundation

/// One served experience or personalization. Production choose-api returns only `name`, `group`
/// and `body`; `experienceId`, `variantId` and `reason` are present only on audience-service builds
/// that send them.
public struct Choice: Sendable, Equatable {
    public let name: String
    public let group: String?
    /// `.null` when the row carried no body.
    public let body: JSONValue
    public let experienceId: Int?
    public let variantId: Int?
    public let reason: String?

    init(
        name: String, group: String? = nil, body: JSONValue, experienceId: Int? = nil,
        variantId: Int? = nil, reason: String? = nil
    ) {
        self.name = name
        self.group = group
        self.body = body
        self.experienceId = experienceId
        self.variantId = variantId
        self.reason = reason
    }
}

/// Experiments and personalizations over `POST /v1/choose`, ported from intempt-node
/// `src/choose.ts` (D13: one `choose()`, no per-mode methods). Shares only the transport's
/// `FlagReply` with the flag evaluator, which reads the `flags` map of the same route.
///
/// Every failure, a malformed call included, completes with `[]` after one log line: the caller
/// renders its fallback, which is what an unserved experiment looks like anyway. Node rejects a
/// malformed call instead; a completion-handler API has no throw to give the caller.
final class Choose {

    struct Deps {
        var device: String
        var post: ([String: Any], @escaping (FlagReply) -> Void) -> Void
        var expose: (ExposureQueue.Who, ExposureQueue.Item) -> Void
    }

    private let deps: Deps

    init(deps: Deps) {
        self.deps = deps
    }

    /// The server is always asked with `exposure: false`; the exposure of each returned choice
    /// that names an experience and a variant is queued here, unless `disableExposure`. A choice
    /// has no separate "read" moment in this API, so it counts as exposed when it is returned.
    func choose(
        context: FlagContext,
        sessionId: String?,
        names: [String]?,
        groups: [String]?,
        disableExposure: Bool,
        completion: @escaping ([Choice]) -> Void
    ) {
        if let problem = invalid(context, names: names, groups: groups) {
            IntemptLogger.shared.log(.error, "choose: \(problem); returning no choices")
            return completion([])
        }

        var identification: [String: Any] = [:]
        if let userId = context.userId, !userId.isEmpty { identification["userId"] = userId }
        if let profileId = context.profileId, !profileId.isEmpty {
            identification["profileId"] = profileId
        }
        var body: [String: Any] = ["identification": identification, "device": deps.device]
        if let names { body["names"] = names }
        if let groups { body["groups"] = groups }
        // Without it `ChooserHelper.allowOncePerSession` stores the literal "default", and a
        // ONCE_PER_VISIT experience is served once ever per profile rather than once per visit.
        if let sessionId, !sessionId.isEmpty { body["sessionId"] = sessionId }
        body["exposure"] = false

        deps.post(body) { [self] reply in
            switch reply {
            case .failed(let kind, let status):
                IntemptLogger.shared.log(
                    kind == .auth ? .error : .warning,
                    "choose: request failed (\(kind.rawValue)\(status.map { " \($0)" } ?? "")), "
                        + "returning no choices")
                completion([])
            case .answered(let data):
                guard
                    let data,
                    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let rows = object["choices"] as? [Any]
                else {
                    IntemptLogger.shared.log(
                        .warning, "choose: reply has no choices array, returning no choices")
                    return completion([])
                }
                let choices = rows.compactMap(Choose.choice)
                if !disableExposure {
                    let who = ExposureQueue.Who(
                        userId: (context.userId ?? "").isEmpty ? nil : context.userId,
                        profileId: (context.profileId ?? "").isEmpty ? nil : context.profileId,
                        sessionId: sessionId)
                    for choice in choices {
                        guard let experienceId = choice.experienceId, let variantId = choice.variantId
                        else { continue }
                        self.deps.expose(
                            who,
                            .experience(
                                experienceId: experienceId, variantId: variantId,
                                variantKey: nil))
                    }
                }
                completion(choices)
            }
        }
    }

    /// `ExperienceApiChooseRequest.names`: `^[a-zA-Z0-9_-]*$`, tightened to reject the empty string.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy(nameCharacters.contains)
    }

    private static let nameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")

    static func choice(_ raw: Any) -> Choice? {
        guard case .object(let row) = JSONValue.from(raw), case .string(let name)? = row["name"]
        else { return nil }
        func string(_ field: String) -> String? {
            if case .string(let s)? = row[field] { return s }
            return nil
        }
        func integer(_ field: String) -> Int? {
            if case .number(let n)? = row[field] { return Int(exactly: n) }
            return nil
        }
        return Choice(
            name: name, group: string("group"), body: row["body"] ?? .null,
            experienceId: integer("experienceId"), variantId: integer("variantId"),
            reason: string("reason"))
    }

    /// Same identity rule as the flag reads, and the server's own name pattern, checked before the
    /// round trip: `requestToMono` refuses the whole body on one bad entry.
    private func invalid(_ context: FlagContext, names: [String]?, groups: [String]?) -> String? {
        let present = { (v: String?) in
            !(v ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !present(context.userId) && !present(context.profileId) {
            return "context needs a userId or a profileId"
        }
        for (field, values) in [("names", names), ("groups", groups)] {
            if let bad = values?.first(where: { !Choose.isValidName($0) }) {
                return "\(field) entries must match ^[a-zA-Z0-9_-]+$, got \"\(bad)\""
            }
        }
        return nil
    }
}
