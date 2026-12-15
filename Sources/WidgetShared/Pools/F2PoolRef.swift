import Foundation

// MARK: - F2Pool (鱼池) — the account's read-only page
//
// F2Pool has no public per-address API: v1 demands an account-wide token that also authorises
// withdrawals, and v2 doesn't list PRL. What is public is the account's *read-only page*, a
// revocable share link the user creates on f2pool, whose tables are fed by JSON `action=…`
// endpoints on the page's own URL. So a F2Pool watch stores that page URL rather than a PRL
// address; our server reads the page from its 32-hex `key` (the identity — the server resolves the
// account from it) and the account name the page was shared under (PearlHubPools.target).

struct F2PoolRef: Equatable, Sendable {
    let key: String        // read-only key — the capability
    let account: String    // f2pool account name (display + mirrors the page's params)

    /// Canonical form, persisted in `PoolWatch.address`. Note the coin slug: F2Pool SHARES
    /// the coin-less `/mining-user/{key}`, but only `-prl` answers the AJAX endpoints
    /// (`-pearl` 404s), so the stored URL is always rewritten to the form the client calls.
    /// Built through URLComponents so a spaced/CJK account name is percent-encoded — the
    /// stored URL is re-parsed on every load, and a raw space would fail URLComponents and
    /// make the watch silently vanish.
    var pageURL: String {
        var c = URLComponents()
        c.scheme = "https"
        c.host = "www.f2pool.com"
        c.path = "/mining-user-prl/\(key)"
        if !account.isEmpty { c.queryItems = [URLQueryItem(name: "user_name", value: account)] }
        return c.string ?? "https://www.f2pool.com/mining-user-prl/\(key)"
    }

    /// Parse a pasted read-only-page link. Deliberately forgiving about the SHAPE of the
    /// paste: what F2Pool's share button hands out is `/mining-user/{key}` (no coin slug),
    /// on a phone it usually arrives wrapped in chat text or missing its scheme, and it may
    /// carry a locale prefix. Only the key is non-negotiable — it is the whole capability,
    /// and a wrong one just 404s (→ "未在此矿池") rather than silently reporting someone else.
    init?(_ raw: String) {
        // Pick the link out of whatever was pasted ("我的只读页 https://… 请查收").
        guard let r = raw.range(of: #"(?i)(https?://)?[a-z0-9.-]*f2pool\.com(/\S*)?"#,
                                options: .regularExpression) else { return nil }
        var s = String(raw[r]).trimmingCharacters(in: CharacterSet(charactersIn: "。，、）)]》」』.,;"))
        // Without a scheme, URLComponents parses the host as a path and `host` comes back nil.
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard let c = URLComponents(string: s), (c.host ?? "").hasSuffix("f2pool.com") else { return nil }
        // Take the first key-shaped segment AFTER the page slug — scanning forward (rather
        // than demanding slug+1) accepts `/mining-user/{key}`, `/mining-user-prl/{key}` and a
        // coin that sits in its own segment alike.
        let parts = c.path.split(separator: "/").map(String.init)
        guard let slug = parts.firstIndex(where: { $0.hasPrefix("mining-user") }),
              let k = parts[(slug + 1)...].first(where: { $0.count >= 16 && $0.allSatisfy(\.isHexDigit) })
        else { return nil }
        key = k.lowercased()
        account = c.queryItems?.first { $0.name == "user_name" }?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
