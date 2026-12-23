import Foundation

/// Exposures recorded when app code reads a flag value or a choice, sent to `POST /v1/expose` in
/// batches (contracts.md C-5.7: 1..100 items per call). Ported from intempt-node `src/exposure.ts`.
///
/// Fire-and-forget: a lost exposure costs one data point and never a value, a wait or an error for
/// the reader. Foundation only, so it is testable with closures alone.
final class ExposureQueue {

    static let maxBatch = 100
    static let defaultInterval: TimeInterval = 1
    /// Bounds the per-session dedupe set; when full it starts over, so a long session may report
    /// one repeat rather than grow without limit.
    static let seenMax = 5_000

    enum Item: Equatable {
        case flag(key: String, variationId: Int)
        case experience(experienceId: Int, variantId: Int, variantKey: String?)

        var wire: [String: Any] {
            switch self {
            case .flag(let key, let variationId):
                return ["key": key, "variationId": variationId]
            case .experience(let experienceId, let variantId, let variantKey):
                var item: [String: Any] = ["experienceId": experienceId, "variantId": variantId]
                if let variantKey { item["variantKey"] = variantKey }
                return item
            }
        }

        var id: String {
            switch self {
            case .flag(let key, let variationId): return "f:\(key):\(variationId)"
            case .experience(let experienceId, let variantId, _):
                return "e:\(experienceId):\(variantId)"
            }
        }
    }

    struct Who: Hashable {
        let userId: String?
        let profileId: String?
        let sessionId: String?
    }

    struct Deps {
        var post: ([String: Any], @escaping (FlagReply) -> Void) -> Void
        var schedule: (TimeInterval, @escaping () -> Void) -> Void
        var interval: TimeInterval = ExposureQueue.defaultInterval
    }

    private struct Group {
        let who: Who
        var items: [Item] = []
    }

    /// Asked when an exposure is recorded and again before a batch is sent: false once the user opted out.
    var isPermitted: () -> Bool = { true }

    private let deps: Deps
    private let lock = NSLock()
    private var groups: [Who: Group] = [:]
    private var order: [Who] = []
    private var seen = Set<String>()
    private var armed = false
    private var closed = false
    private var warned = false

    init(deps: Deps) {
        self.deps = deps
    }

    /// Dropped when this session already reported the same flag variation or experience variant.
    func add(_ who: Who, _ item: Item) {
        guard isPermitted() else { return }
        var full: Group?
        var arm = false
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        if seen.count >= Self.seenMax { seen.removeAll() }
        guard seen.insert("\(who.sessionId ?? "")|\(who.userId ?? "")|\(who.profileId ?? "")|\(item.id)").inserted
        else {
            lock.unlock()
            return
        }
        var group = groups[who] ?? Group(who: who)
        if groups[who] == nil { order.append(who) }
        group.items.append(item)
        if group.items.count >= Self.maxBatch {
            groups[who] = nil
            order.removeAll { $0 == who }
            full = group
        } else {
            groups[who] = group
        }
        if !armed && !groups.isEmpty {
            armed = true
            arm = true
        }
        lock.unlock()
        if let full { send(full) }
        if arm {
            deps.schedule(deps.interval) { [weak self] in
                self?.lock.lock()
                self?.armed = false
                self?.lock.unlock()
                self?.flush()
            }
        }
    }

    /// Sends everything queued now: on the timer, and when the app leaves the foreground.
    func flush() {
        let pending: [Group] = {
            lock.lock()
            defer { lock.unlock() }
            let all = order.compactMap { groups[$0] }
            groups.removeAll()
            order.removeAll()
            return all
        }()
        pending.forEach(send)
    }

    /// Drops everything queued and forgets what was reported.
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        groups.removeAll()
        order.removeAll()
        seen.removeAll()
    }

    func close() {
        flush()
        lock.lock()
        closed = true
        lock.unlock()
    }

    private func send(_ group: Group) {
        guard isPermitted() else { return }
        var identification: [String: Any] = [:]
        if let userId = group.who.userId, !userId.isEmpty { identification["userId"] = userId }
        if let profileId = group.who.profileId, !profileId.isEmpty {
            identification["profileId"] = profileId
        }
        var body: [String: Any] = [
            "identification": identification, "exposures": group.items.map(\.wire),
        ]
        if let sessionId = group.who.sessionId, !sessionId.isEmpty { body["sessionId"] = sessionId }
        deps.post(body) { [weak self] reply in
            guard case .failed(let kind, let status) = reply else { return }
            self?.failed(kind, status)
        }
    }

    private func failed(_ kind: FlagError.Kind, _ status: Int?) {
        let first: Bool = {
            lock.lock()
            defer { lock.unlock(); warned = true }
            return !warned
        }()
        guard first else { return }
        IntemptLogger.shared.log(
            .warning,
            "exposures were not recorded (\(kind.rawValue)\(status.map { " \($0)" } ?? "")); "
                + "further failures are not logged")
    }
}
