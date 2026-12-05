import Foundation

/// Reads Claude Code's stored claude.ai login and turns it into a usage report.
///
/// Read-only like Codex: Claude Code renews its own token whenever it runs, and
/// a rejected or expired token surfaces as "run `claude`". To stay comfortably
/// inside Anthropic's ~30 req/hr per-account budget, automatic refreshes throttle
/// to two minutes, `/api/oauth/profile` is cached for an hour, expired tokens
/// fail locally without hitting the network, and 429 cooldowns persist across
/// process restarts.
struct ClaudeAgentUsageProvider: AgentUsageProvider {
    let id: AgentUsageProviderID = .claude
    let displayName = "Claude"
    let icon: AgentUsageProviderIcon = .asset("icons/claude.svg")
    /// Two minutes between automatic refreshes halves steady-state request rate
    /// while staying responsive; manual Refresh still runs immediately unless
    /// a server-imposed 429 cooldown is active.
    var refreshThrottle: TimeInterval { 120 }

    var authStore = ClaudeAuthStore()
    var client: any AgentUsageHTTPClient = URLSessionAgentUsageHTTPClient()
    var stateStore = ClaudeStateStore()
    var now: @Sendable () -> Date = Date.init

    func hasLocalCredentials() -> Bool {
        authStore.hasCredentials()
    }

    func fetchUsage() async -> Result<AgentUsageReport, AgentUsageFailure> {
        let optionalDeadline = AgentUsageTiming.current.enrichmentDeadline
        let credentials: ClaudeCredentials
        do {
            credentials = try await authStore.loadCredentials()
        } catch is CancellationError {
            return .failure(.network(localized("Cancelled.")))
        } catch {
            return .failure(.notConfigured(localized("Not signed in. Run `claude` and sign in to connect this Mac.")))
        }
        guard credentials.canReadUsage else {
            return .failure(.notConfigured(
                localized("This Claude Code token cannot read usage. Run `claude` and use /login to sign in with claude.ai.")))
        }

        let currentTime = now()
        if let expiresAt = credentials.expiresAt, expiresAt <= currentTime {
            return .failure(.authExpired(
                localized("Claude's saved login expired. Run `claude` to refresh it.")))
        }
        if let wait = stateStore.rateLimitWait(at: currentTime) {
            return .failure(Self.rateLimitedFailure(wait: wait))
        }

        let usageClient = ClaudeUsageClient(client: client)
        let usageData: Data
        do {
            usageData = try await usageClient.fetchUsage(credentials: credentials, now: currentTime)
        } catch is CancellationError {
            return .failure(.network(localized("Cancelled.")))
        } catch let ClaudeUsageClientError.rateLimited(retryAfter) {
            let wait = stateStore.recordRateLimit(retryAfter: retryAfter, at: now())
            return .failure(Self.rateLimitedFailure(wait: wait))
        } catch {
            return .failure(Self.failure(from: error))
        }
        guard !Task.isCancelled else {
            return .failure(.network(localized("Cancelled.")))
        }
        stateStore.clearRateLimit()

        // The profile (email + plan) rarely changes; reuse the hourly cache so
        // ordinary refreshes spend one request instead of two.
        let serviceName = authStore.keychainServiceName
        let cachedProfile = stateStore.cachedProfile(
            for: credentials, serviceName: serviceName, at: currentTime)
        let profile: Data?
        if let cachedProfile, cachedProfile.isFresh {
            profile = cachedProfile.data
        } else {
            let stateStore = self.stateStore
            let now = self.now
            let fetched = await AgentUsageRequestBudget.optionalData(before: optionalDeadline) {
                do {
                    let data = try await usageClient.fetchProfile(credentials: credentials, now: now())
                    try Task.checkCancellation()
                    stateStore.recordProfile(data, for: credentials, serviceName: serviceName, at: now())
                    return data
                } catch let ClaudeUsageClientError.rateLimited(retryAfter) {
                    stateStore.recordRateLimit(retryAfter: retryAfter, at: now())
                    throw ClaudeUsageClientError.rateLimited(retryAfter: retryAfter)
                }
            }
            profile = fetched ?? cachedProfile?.data
        }

        do {
            return .success(try ClaudeUsageMapper.report(
                from: usageData,
                profile: profile,
                credentials: credentials,
                fetchedAt: now()
            ))
        } catch {
            return .failure(Self.failure(from: error))
        }
    }

    static func rateLimitedFailure(wait: TimeInterval) -> AgentUsageFailure {
        .network(localized("Claude is rate limiting usage requests. Try again in \(AgentUsageFormat.durationText(wait))."))
    }

    static func failure(from error: Error) -> AgentUsageFailure {
        switch error {
        case AgentUsageClientError.unauthorized:
            return .authExpired(localized("Claude rejected the saved login. Run `claude` to refresh it."))
        case let ClaudeUsageClientError.rateLimited(retryAfter):
            if let retryAfter, retryAfter > 0 {
                return rateLimitedFailure(wait: retryAfter)
            }
            return .network(localized("Claude is rate limiting usage requests. Try again in a few minutes."))
        case AgentUsageClientError.http(429):
            return .network(localized("Claude is rate limiting usage requests. Try again in a few minutes."))
        case let AgentUsageClientError.http(status):
            return .network(localized("Claude usage request failed (HTTP \(status)). Try again in a moment."))
        case AgentUsageClientError.transport:
            return .network(localized("Could not reach Claude. Check the connection and try again."))
        case AgentUsageClientError.invalidResponse:
            return .invalidResponse(localized("Claude returned an unexpected response."))
        default:
            return .invalidResponse(localized("Claude usage could not be read."))
        }
    }
}
