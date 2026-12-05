import Foundation

/// Tracks pool quota for Antigravity (Google's Codeium/Windsurf-derived IDE and
/// its `agy` CLI). Quotas are fraction-based and shown as up to four percent
/// meters: the shared Gemini pool and the shared non-Gemini pool (Claude,
/// GPT-OSS), each with a rolling 5-hour and a weekly window.
///
/// Sources, best first:
/// 1. Antigravity language server (running desktop app / IDE extension).
/// 2. `agy` language server (running CLI: the bare `agy` binary or the
///    `language_server` it installs under `antigravity-cli`).
/// 3. `agy usage --json` (falling back to `agy -p /usage --output-format json`
///    on older `agy` builds without the `usage` subcommand): when no local
///    language server answers (desktop app closed, or `agy` gated behind a
///    runtime CSRF token), the `agy` CLI handles its own credentials and
///    queries Cloud Code directly without starting a conversation.
///
/// On the language-server sources `RetrieveUserQuotaSummary` is tried first —
/// the only endpoint reporting the merged pools and the weekly windows;
/// builds without it fall back to the legacy per-model endpoints, which are
/// 5-hour only.
struct AntigravityAgentUsageProvider: AgentUsageProvider {
    let id: AgentUsageProviderID = .antigravity
    let displayName = "Antigravity"
    let icon: AgentUsageProviderIcon = .asset("icons/antigravity.svg")

    var usageClient = AntigravityUsageClient()
    var discovery = AntigravityLanguageServerDiscovery()
    var cliExecutables: [String] = AntigravityAgentUsageProvider.defaultCLIExecutables()
    var fileExists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    /// Install detection seam — tests substitute it so the suite never depends
    /// on what the host actually has installed.
    var installPresence: @Sendable () -> Bool = { AntigravityPresence.isInstalled() }

    static func defaultCLIExecutables(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        [
            home.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
    }

    /// A matching install (`~/.antigravity`, `agy`, `Antigravity.app`, …) — no
    /// subprocess, no Keychain.
    func hasLocalCredentials() -> Bool {
        installPresence()
    }

    func fetchUsage() async -> Result<AgentUsageReport, AgentUsageFailure> {
        let outcome = await probe()
        guard !Task.isCancelled else { return .failure(.network(localized("Cancelled."))) }
        switch outcome {
        case .result(let result):
            return .success(AgentUsageReport(
                providerID: id,
                providerName: displayName,
                plan: result.plan,
                accountLabel: result.account,
                metrics: result.metrics,
                fetchedAt: Date()))
        case .cancelled:
            return .failure(.network(localized("Cancelled.")))
        case .answered, .unreachable, .noProcess:
            break
        }
        // The local API produced nothing — an unsigned-in or CSRF-gated `agy`
        // is indistinguishable from a dead port, so `agy usage --json` is the
        // fallback that still reaches the same quota service without scanning
        // binaries or touching Keychain directly.
        if let agyPath = cliExecutables.first(where: fileExists) {
            return await cliUsage(executable: agyPath)
        }
        return lsFailure(outcome)
    }

    // MARK: - CLI fallback

    private func cliUsage(executable: String) async -> Result<AgentUsageReport, AgentUsageFailure> {
        let runner = discovery.processRunner
        let timeout = max(Double(AgentUsageTiming.current.refreshDeadlineSeconds - 1), 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var output: AntigravityProcessResult
        do {
            output = try await runner.runAsync(
                executable: executable,
                arguments: ["usage", "--json"],
                timeout: timeout)
        } catch is CancellationError {
            return .failure(.network(localized("Cancelled.")))
        } catch {
            return .failure(.network(
                localized("Couldn't reach Antigravity's quota service. Check your connection.")))
        }
        guard !Task.isCancelled else {
            return .failure(.network(localized("Cancelled.")))
        }

        // Older `agy` releases (< 1.5.22) lack the `usage` subcommand and exit
        // non-zero with a CLI argument error; fall back to print mode for them.
        if !output.succeeded {
            let initialCombined = output.stdout + "\n" + output.stderr
            if !Self.looksLikeAuthFailure(initialCombined),
               Self.looksLikeUnsupportedSubcommand(initialCombined)
            {
                let remaining = max(Self.remainingSeconds(until: deadline), 1)
                do {
                    output = try await runner.runAsync(
                        executable: executable,
                        arguments: [
                            "-p", "/usage", "--output-format", "json",
                            "--print-timeout", "\(Int(remaining.rounded(.down)))s",
                        ],
                        timeout: remaining)
                } catch is CancellationError {
                    return .failure(.network(localized("Cancelled.")))
                } catch {
                    return .failure(.network(
                        localized("Couldn't reach Antigravity's quota service. Check your connection.")))
                }
                guard !Task.isCancelled else {
                    return .failure(.network(localized("Cancelled.")))
                }
            }
        }

        let combinedOutput = output.stdout + "\n" + output.stderr
        guard output.succeeded else {
            if Self.looksLikeAuthFailure(combinedOutput) {
                return .failure(.authExpired(
                    localized("Antigravity rejected the saved `agy` sign-in. Run `agy` to sign in again.")))
            }
            return .failure(.network(
                localized("Couldn't reach Antigravity's quota service. Check your connection.")))
        }
        guard let metrics = AntigravityUsageMapper.cliUsageMetrics(Data(output.stdout.utf8)) else {
            if Self.looksLikeAuthFailure(combinedOutput) {
                return .failure(.authExpired(
                    localized("Antigravity rejected the saved `agy` sign-in. Run `agy` to sign in again.")))
            }
            return .failure(.invalidResponse(
                localized("Antigravity's quota service answered with data Prism couldn't read.")))
        }
        return .success(AgentUsageReport(
            providerID: id,
            providerName: displayName,
            plan: nil,
            accountLabel: nil,
            metrics: metrics,
            fetchedAt: Date()))
    }

    private static func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline)
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    private static func looksLikeUnsupportedSubcommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("unexpected argument")
            || lower.contains("unknown command")
            || lower.contains("unknown subcommand")
            || lower.contains("flag provided but not defined")
            || lower.contains("unknown flag")
            || lower.contains("usage of agy")
    }

    private static func looksLikeAuthFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("sign in") || lower.contains("login")
            || lower.contains("unauthorized") || lower.contains("unauthenticated")
            || lower.contains("401") || lower.contains("403")
    }

    /// The failure a language-server-only provider would have reported — kept
    /// for hosts without the `agy` credential file.
    private func lsFailure(_ outcome: LSOutcome) -> Result<AgentUsageReport, AgentUsageFailure> {
        switch outcome {
        case .answered:
            return .failure(.invalidResponse(
                localized("Antigravity's local API answered with data Prism couldn't read.")))
        case .unreachable:
            return .failure(.network(
                localized("Antigravity is running but its local API isn't answering. Make sure you're signed in, restart Antigravity or `agy`, and try again.")))
        case .noProcess:
            return .failure(.notConfigured(
                localized("Antigravity isn't running. Open Antigravity or run `agy`, then refresh.")))
        case .cancelled:
            return .failure(.network(localized("Cancelled.")))
        case .result:
            preconditionFailure("checked by caller")
        }
    }

    private struct ProbeResult {
        var plan: String?
        var account: String? = nil
        var metrics: [AgentUsageMetric]
    }

    /// How a single probe attempt ended — the provider prefers the most
    /// informative failure across both sources.
    private enum LSOutcome {
        case result(ProbeResult)
        /// An endpoint returned HTTP, but nothing parsed into metrics.
        case answered
        /// A process was found, but every endpoint failed at transport level.
        case unreachable
        /// No matching process exists.
        case noProcess
        /// The task was cancelled mid-probe; the result is discarded anyway.
        case cancelled
    }

    /// Desktop app / IDE extension language server — requires its
    /// `--csrf_token`. "gemini.app" is the renamed Antigravity desktop app.
    private static let appOptions = AntigravityLanguageServerDiscovery.Options(
        processName: "language_server",
        markers: [
            "antigravity", "antigravity-ide",
            "antigravity.app", "antigravity ide.app", "gemini.app",
        ],
        csrfFlag: "--csrf_token",
        portFlag: "--extension_server_port")

    /// The `agy` CLI hosts the same server locally — either as the bare `agy`
    /// binary or a language_server under its `antigravity-cli` directory. The
    /// token isn't on the command line, so a stand-in is sent; builds that
    /// enforce a runtime-generated token simply reject it, which surfaces as
    /// "running but unreachable" rather than a credential failure.
    private static let cliOptions = AntigravityLanguageServerDiscovery.Options(
        processName: "agy",
        markers: [],
        executableMarkers: ["antigravity-cli", "antigravity_cli"],
        csrfFlag: "--csrf_token",
        csrfOptional: true,
        portFlag: "--extension_server_port")

    private func probe() async -> LSOutcome {
        let app = await probeLS(options: Self.appOptions)
        if case .cancelled = app { return .cancelled }
        if case .result = app { return app }
        let cli = await probeLS(options: Self.cliOptions)
        if case .cancelled = cli { return .cancelled }
        if case .result = cli { return cli }
        if case .answered = app { return .answered }
        if case .answered = cli { return .answered }
        if case .unreachable = app { return .unreachable }
        if case .unreachable = cli { return .unreachable }
        return .noProcess
    }

    // MARK: - Language server

    /// Blocking subprocess (`ps`/`lsof`) must not stall the cooperative
    /// executor or hold a cancelled refresh open while it finishes.
    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T? {
        let completion = DiscoveryCompletion<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard completion.install(continuation) else { return }
                Task.detached(priority: .utility) {
                    completion.finish(work())
                }
            }
        } onCancel: {
            completion.cancel()
        }
    }

    /// Exactly one of cancellation or discovery resumes the waiting task.
    /// The subprocess may finish later; its result is then discarded.
    private final class DiscoveryCompletion<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var cancelled = false

        func install(_ continuation: CheckedContinuation<T?, Never>) -> Bool {
            let shouldRun = lock.withLock {
                guard !cancelled else { return false }
                self.continuation = continuation
                return true
            }
            if !shouldRun { continuation.resume(returning: nil) }
            return shouldRun
        }

        func finish(_ result: T) {
            let pending = lock.withLock {
                let pending = continuation
                continuation = nil
                return pending
            }
            pending?.resume(returning: result)
        }

        func cancel() {
            let pending = lock.withLock {
                cancelled = true
                let pending = continuation
                continuation = nil
                return pending
            }
            pending?.resume(returning: nil)
        }
    }

    private func probeLS(
        options: AntigravityLanguageServerDiscovery.Options
    ) async -> LSOutcome {
        guard !Task.isCancelled else { return .cancelled }
        let discovery = self.discovery
        let discoveryResult = await Self.offMain { discovery.discover(options) }
        guard !Task.isCancelled else { return .cancelled }
        guard let discoveryResult, let discovered = discoveryResult else { return .noProcess }

        // HTTPS first (the LS serves a self-signed cert), then HTTP, then the
        // HTTP-only extension port — which may carry its own CSRF token.
        var endpoints: [(scheme: String, port: Int, csrf: String)] = []
        for port in discovered.ports {
            endpoints.append(("https", port, discovered.csrf))
            endpoints.append(("http", port, discovered.csrf))
        }
        if let extensionPort = discovered.extensionPort {
            endpoints.append(("http", extensionPort, discovered.extensionCSRF ?? discovered.csrf))
        }

        var answered = false
        for endpoint in endpoints {
            guard !Task.isCancelled else { return .cancelled }

            // Reachability check: the same process can hold non-API listeners
            // open, so an endpoint only enters the real chain once it answers
            // GetUnleashData — the dedicated context payload is one the real
            // server always recognizes. A rejection (401…) fails every other
            // method the same way and is skipped; a 404 just means this build
            // lacks the method, so the real chain is still worth trying.
            guard let unleash = await usageClient.callLS(
                scheme: endpoint.scheme, port: endpoint.port, csrf: endpoint.csrf,
                method: "GetUnleashData", body: AntigravityUsageClient.lsUnleashBody),
                  unleash.isSuccess || unleash.statusCode == 404
            else { continue }

            // GetUserStatus is the primary source: plan, account, per-model
            // quotas. Builds without GetUnleashData return 404 on the probe
            // above and only reveal a CSRF rejection (401/403) here — skip
            // those endpoints instead of treating a rejected token as an
            // unparseable response.
            guard !Task.isCancelled else { return .cancelled }
            var parsed: (plan: String?, email: String?, quotas: [AntigravityModelQuota])?
            if let response = await usageClient.callLS(
                scheme: endpoint.scheme, port: endpoint.port,
                csrf: endpoint.csrf, method: "GetUserStatus")
            {
                if response.statusCode == 401 || response.statusCode == 403 { continue }
                if response.statusCode != 404 { answered = true }
                if response.isSuccess {
                    parsed = AntigravityUsageMapper.userStatus(response.body)
                }
            }

            // The quota summary is authoritative for the merged pools whenever
            // the server produces one — even an empty one: the legacy pooling
            // below fabricates "fully used" from missing quota info, so a
            // parsed summary never falls through to it. Explicit per-model
            // fractions from GetUserStatus can still supplement a partial
            // summary that omits the Gemini pool.
            guard !Task.isCancelled else { return .cancelled }
            let summary = await usageClient.callLS(
                scheme: endpoint.scheme, port: endpoint.port,
                csrf: endpoint.csrf, method: "RetrieveUserQuotaSummary")
            if let summary {
                if (summary.statusCode == 401 || summary.statusCode == 403), !answered, parsed == nil {
                    continue
                }
                if summary.statusCode != 401 && summary.statusCode != 403 && summary.statusCode != 404 {
                    answered = true
                }
            }
            if let summary,
               summary.isSuccess,
               var metrics = AntigravityUsageMapper.quotaSummaryMetrics(summary.body)
            {
                if !metrics.isEmpty,
                   !metrics.contains(where: { $0.id == AntigravityUsageMapper.Pool.session.id }),
                   let explicitQuotas = parsed?.quotas.filter(\.hasExplicitFraction),
                   !explicitQuotas.isEmpty
                {
                    metrics = AntigravityUsageMapper.mergeSummaryMetrics(
                        metrics, fallback: AntigravityUsageMapper.pooledMetrics(explicitQuotas))
                }
                return .result(ProbeResult(
                    plan: parsed?.plan, account: parsed?.email, metrics: metrics))
            }

            // No usable summary — pool the per-model quotas GetUserStatus
            // reported (legacy builds are 5-hour only).
            if let parsed {
                let metrics = AntigravityUsageMapper.pooledMetrics(parsed.quotas)
                if !metrics.isEmpty {
                    return .result(ProbeResult(
                        plan: parsed.plan, account: parsed.email, metrics: metrics))
                }
            }

            // GetUserStatus gave nothing — the documented fallback endpoint.
            guard !Task.isCancelled else { return .cancelled }
            if let fallback = await usageClient.callLS(
                scheme: endpoint.scheme, port: endpoint.port,
                csrf: endpoint.csrf, method: "GetCommandModelConfigs")
            {
                if fallback.statusCode == 401 || fallback.statusCode == 403 { continue }
                if fallback.statusCode != 404 { answered = true }
                if fallback.isSuccess,
                   let quotas = AntigravityUsageMapper.commandModelConfigs(fallback.body)
                {
                    let metrics = AntigravityUsageMapper.pooledMetrics(quotas)
                    if !metrics.isEmpty {
                        return .result(ProbeResult(
                            plan: parsed?.plan, account: parsed?.email, metrics: metrics))
                    }
                }
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        return answered ? .answered : .unreachable
    }
}

/// Cheap "Antigravity exists on this Mac" probe — app data dirs, the `agy` CLI's
/// data dir, the binary, and the app bundle itself. File existence only: no
/// subprocess, no Keychain.
enum AntigravityPresence {
    static func isInstalled(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        let candidates = [
            home.appendingPathComponent(".antigravity").path,
            home.appendingPathComponent(".gemini/antigravity").path,
            home.appendingPathComponent(".gemini/antigravity-cli").path,
            home.appendingPathComponent(".local/bin/agy").path,
            "/usr/local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/Applications/Antigravity.app",
            "/Applications/Gemini.app",
            home.appendingPathComponent("Applications/Antigravity.app").path,
            home.appendingPathComponent("Applications/Gemini.app").path,
        ]
        return candidates.contains(where: fileExists)
    }
}
