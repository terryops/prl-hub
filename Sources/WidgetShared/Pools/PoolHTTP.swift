import Foundation

// MARK: - The one request layer for pool data (app and widget alike)
//
// A non-200 is always a `PoolHTTPError.status(code)` — or `.busy` when our server says when to
// come back — and the caller decides what a status means for it.

/// A non-200. Carries the code so a definitive answer (4xx) can be told apart from a 5xx ("try
/// again"), which is the difference between 未在此矿池 and 查询失败. `busy`: our server's reads of
/// that pool are spent until `retryAfter` seconds from now (alerts/src/poolstats.js reserveBudget).
enum PoolHTTPError: Error, Equatable { case status(Int), busy(retryAfter: TimeInterval) }

enum PoolHTTP {
    /// POST a JSON body to `url` → (body, status). Never served from a cache: the server keeps its own.
    static func post(_ url: URL, json body: [String: String], timeout: TimeInterval) async throws -> (Data, Int) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Decode a reply. A decode failure is an error, which `isTransient` then refuses to retry.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    /// Worth another try: the request never got an answer (timeout, dropped connection, DNS or
    /// connect failure) or the server said it's busy (5xx / 429). A 4xx or an undecodable body is
    /// a definitive answer — the server 400s an identifier it doesn't take — and retrying it only
    /// burns the watch's deadline.
    static func isTransient(_ error: Error) -> Bool {
        if let e = error as? PoolHTTPError {
            switch e {
            case .status(let code): return code == 429 || code >= 500 || code == 0
            case .busy: return true
            }
        }
        guard let u = error as? URLError else { return false }
        switch u.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .badServerResponse,
             .resourceUnavailable, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    /// Run `op` up to `attempts` times — backing off 0.6s, 1.2s… between TRANSIENT failures only,
    /// or as long as a `busy` answer says — all inside one overall `deadline`. A slow pool can
    /// therefore hold its own card for at most `deadline` seconds, never the whole refresh.
    /// Cancellation propagates: the in-flight request is cancelled with the caller.
    static func retrying<T: Sendable>(attempts: Int = 3, deadline: TimeInterval,
                                      _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                var attempt = 1
                while true {
                    do { return try await op() }
                    catch {
                        guard attempt < attempts, isTransient(error), !Task.isCancelled else { throw error }
                        if case PoolHTTPError.busy(let wait)? = error as? PoolHTTPError {
                            try await Task.sleep(for: .seconds(wait))
                        } else {
                            try await Task.sleep(for: .milliseconds(600 * attempt))
                        }
                        attempt += 1
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(deadline))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}
