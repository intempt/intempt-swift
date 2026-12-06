import Foundation

/// The URLSession side of the flag, choose and exposure calls: the only file that joins the
/// injected closures of `Flags`, `Choose` and `ExposureQueue` to `Network`. Kept apart so the
/// evaluator stays free of transport (F33) and is testable with closures alone.
final class FlagTransport {

    /// S11 and D19: one flag/choose timeout, 2 s, in every SDK.
    static let timeout: TimeInterval = 2

    private let network: Network
    private let credentials: IntemptCredentials

    init(network: Network, credentials: IntemptCredentials) {
        self.network = network
        self.credentials = credentials
    }

    func postChoose(_ body: [String: Any], completion: @escaping (FlagReply) -> Void) {
        post(.choose, body, completion: completion)
    }

    func postExpose(_ body: [String: Any], completion: @escaping (FlagReply) -> Void) {
        post(.expose, body, completion: completion)
    }

    private func post(
        _ endpoint: Endpoint, _ body: [String: Any], completion: @escaping (FlagReply) -> Void
    ) {
        let request: URLRequest
        do {
            request = try network.makeRequest(
                endpoint: endpoint, credentials: credentials, body: body, timeout: Self.timeout)
        } catch {
            return completion(.failed(.badRequest, status: nil))
        }
        network.send(request) { completion(Self.reply(for: $0)) }
    }

    static func reply(for outcome: HTTPOutcome) -> FlagReply {
        if case .success(let data) = outcome { return .answered(data) }
        let (kind, status) = errorKind(for: outcome)
        return .failed(kind, status: status)
    }

    /// 408 is the gateway's timeout and 429 the service's capacity, so neither is the caller's
    /// malformed request: the same mapping as intempt-node, php and python.
    static func errorKind(for outcome: HTTPOutcome) -> (FlagError.Kind, Int?) {
        switch outcome {
        case .retryable(let status, _), .terminal(let status, _):
            switch status {
            case 401, 403: return (.auth, status)
            case 408: return (.timeout, status)
            case 429, 500...: return (.server, status)
            default: return (.badRequest, status)
            }
        case .unanswered: return (.timeout, nil)
        case .transport: return (.network, nil)
        case .success: return (.parse, nil)
        }
    }
}
