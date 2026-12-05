import Foundation

enum ClaudeUsageClientError: Error, Equatable, Sendable {
    /// HTTP 429 from Anthropic's OAuth endpoints, carrying any parsed `Retry-After` seconds.
    case rateLimited(retryAfter: TimeInterval?)
}

/// Calls the claude.ai OAuth endpoints Claude Code uses for its own `/usage`.
struct ClaudeUsageClient: Sendable {
    var client: any AgentUsageHTTPClient

    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    static let betaHeader = "oauth-2025-04-20"

    init(client: any AgentUsageHTTPClient = URLSessionAgentUsageHTTPClient()) {
        self.client = client
    }

    func fetchUsage(credentials: ClaudeCredentials, now: Date = Date()) async throws -> Data {
        try await send(url: Self.usageURL, credentials: credentials, timeout: 10, now: now)
    }

    /// Account email and live plan; a failure here is tolerated by the caller.
    func fetchProfile(credentials: ClaudeCredentials, now: Date = Date()) async throws -> Data {
        try await send(url: Self.profileURL, credentials: credentials, timeout: 4, now: now)
    }

    /// Parses an HTTP `Retry-After` header (delta seconds or RFC 7231 date).
    static func retryAfter(from response: AgentUsageHTTPResponse, now: Date) -> TimeInterval? {
        guard let raw = response.header("Retry-After")?.trimmedCredentialValue, !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw), seconds.isFinite, seconds > 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            let delta = date.timeIntervalSince(now)
            return delta > 0 ? delta : nil
        }
        return nil
    }

    private func send(
        url: URL,
        credentials: ClaudeCredentials,
        timeout: TimeInterval,
        now: Date
    ) async throws -> Data {
        let headers = [
            "Authorization": "Bearer \(credentials.accessToken)",
            "Accept": "application/json",
            "anthropic-beta": Self.betaHeader,
            "User-Agent": "Prism/1.0 (macOS)",
        ]

        let response: AgentUsageHTTPResponse
        try Task.checkCancellation()
        do {
            response = try await client.send(
                AgentUsageHTTPRequest(url: url, headers: headers, timeout: timeout))
        } catch {
            try Task.checkCancellation()
            throw AgentUsageClientError.transport
        }
        try Task.checkCancellation()
        switch response.statusCode {
        case 200..<300: return response.body
        case 401, 403: throw AgentUsageClientError.unauthorized
        case 429: throw ClaudeUsageClientError.rateLimited(retryAfter: Self.retryAfter(from: response, now: now))
        default: throw AgentUsageClientError.http(response.statusCode)
        }
    }
}
