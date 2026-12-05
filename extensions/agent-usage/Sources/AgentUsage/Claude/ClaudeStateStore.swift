import CryptoKit
import Foundation

/// Persists Claude's server-imposed 429 cooldown window and cached `/api/oauth/profile`
/// payload in the extension's data directory so both survive process restarts.
///
/// Anthropic budgets `/api/oauth/usage` per account (~30 requests/hour, shared
/// with Claude Code itself) and holds 429 penalties for up to an hour. Keeping
/// the cooldown on disk stops a freshly relaunched extension from immediately
/// hitting the endpoint again, and caching the rarely changing profile cuts
/// routine request volume in half.
final class ClaudeStateStore: @unchecked Sendable {
    static let defaultFileName = "claude-state.json"
    /// Starting cooldown after the first 429 when the server omits `Retry-After`.
    static let baseRateLimitBackoff: TimeInterval = 3 * 60
    /// Upper bound on exponential 429 backoff (matches Anthropic's ~1h penalty).
    static let maxRateLimitBackoff: TimeInterval = 60 * 60
    /// Cap on server-supplied `Retry-After` so a malformed header can never
    /// lock out refreshes indefinitely on disk.
    static let maxServerRetryAfter: TimeInterval = 2 * 60 * 60
    /// How long a cached `/api/oauth/profile` response stays fresh before re-reading.
    static let profileTTL: TimeInterval = 60 * 60

    struct PersistedState: Codable, Equatable, Sendable {
        struct RateLimitWindow: Codable, Equatable, Sendable {
            var until: Date
            var strikes: Int
        }

        struct CachedProfile: Codable, Equatable, Sendable {
            var data: Data
            var fetchedAt: Date
            var tokenFingerprint: String?
            var subscriptionType: String?
            var rateLimitTier: String?
            var serviceName: String?
        }

        var rateLimit: RateLimitWindow?
        var profile: CachedProfile?
    }

    private let fileURL: URL?
    private let lock = NSLock()
    private var loaded = false
    private var state = PersistedState()

    /// Pass `nil` (the default) for an in-memory store used by unit tests.
    init(fileURL: URL? = nil) {
        self.fileURL = fileURL
    }

    /// Remaining seconds in an active 429 cooldown window, or `nil` if clear.
    func rateLimitWait(at now: Date) -> TimeInterval? {
        lock.withLock {
            loadIfNeededLocked()
            guard let until = state.rateLimit?.until, now < until else { return nil }
            return until.timeIntervalSince(now)
        }
    }

    /// Records a 429 response, advancing exponential backoff and honoring any
    /// longer (bounded) `Retry-After` interval from the server.
    @discardableResult
    func recordRateLimit(retryAfter: TimeInterval?, at now: Date) -> TimeInterval {
        lock.withLock {
            loadIfNeededLocked()
            let strikes = (state.rateLimit?.strikes ?? 0) + 1
            let exponent = Double(min(strikes - 1, 10))
            let backoff = min(Self.baseRateLimitBackoff * pow(2, exponent), Self.maxRateLimitBackoff)
            let serverWait = min(
                (retryAfter.map { $0.isFinite && $0 > 0 ? $0 : 0 }) ?? 0,
                Self.maxServerRetryAfter)
            let wait = max(serverWait, backoff)
            state.rateLimit = PersistedState.RateLimitWindow(
                until: now.addingTimeInterval(wait),
                strikes: strikes)
            saveLocked()
            return wait
        }
    }

    /// Clears the 429 strike counter after a successful 2xx response.
    func clearRateLimit() {
        lock.withLock {
            loadIfNeededLocked()
            guard state.rateLimit != nil else { return }
            state.rateLimit = nil
            saveLocked()
        }
    }

    /// Returns the cached profile JSON and whether it is still fresh enough to
    /// skip a network read. A token or config-directory change drops the cache
    /// immediately so switching accounts never leaks the prior email or plan.
    func cachedProfile(
        for credentials: ClaudeCredentials,
        serviceName: String,
        at now: Date
    ) -> (data: Data, isFresh: Bool)? {
        let tokenID = Self.fingerprint(credentials.accessToken)
        return lock.withLock {
            loadIfNeededLocked()
            guard let cached = state.profile else { return nil }
            guard cached.tokenFingerprint == tokenID else { return nil }
            if let cachedService = cached.serviceName, cachedService != serviceName {
                return nil
            }
            let metadataMatches = cached.subscriptionType == credentials.subscriptionType
                && cached.rateLimitTier == credentials.rateLimitTier
            let age = now.timeIntervalSince(cached.fetchedAt)
            let isFresh = metadataMatches && age >= 0 && age < Self.profileTTL
            return (cached.data, isFresh)
        }
    }

    func recordProfile(
        _ data: Data,
        for credentials: ClaudeCredentials,
        serviceName: String,
        at now: Date
    ) {
        let tokenID = Self.fingerprint(credentials.accessToken)
        lock.withLock {
            loadIfNeededLocked()
            state.profile = PersistedState.CachedProfile(
                data: data,
                fetchedAt: now,
                tokenFingerprint: tokenID,
                subscriptionType: credentials.subscriptionType,
                rateLimitTier: credentials.rateLimitTier,
                serviceName: serviceName)
            saveLocked()
        }
    }

    private static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data)
        else { return }
        state = decoded
    }

    private func saveLocked() {
        guard let fileURL, let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
