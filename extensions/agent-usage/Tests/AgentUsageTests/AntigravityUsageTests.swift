import Foundation
import PrismExtensionKit
import Testing
@testable import AgentUsage

/// A discovery runner whose `ps` output lists nothing — the provider reports
/// "not running".
struct NoLanguageServerRunner: AntigravityProcessRunning {
    func run(executable: String, arguments: [String], timeout: TimeInterval) throws
        -> AntigravityProcessResult
    {
        AntigravityProcessResult(exitCode: 0, stdout: "")
    }
}

/// `ps`/`lsof` fixture runner for provider-level tests.
struct StubAntigravityRunner: AntigravityProcessRunning {
    var psOutput: String
    var lsofPorts = "127.0.0.1:54400 (LISTEN)"

    func run(executable: String, arguments: [String], timeout: TimeInterval) throws
        -> AntigravityProcessResult
    {
        if executable == "/bin/ps" {
            return AntigravityProcessResult(exitCode: 0, stdout: psOutput)
        }
        return AntigravityProcessResult(exitCode: 0, stdout: """
        COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
        agy     42  user  9u IPv4 0x1        0t0  TCP \(lsofPorts)
        """)
    }
}

@Suite("Antigravity usage mapping", .english)
struct AntigravityUsageMapperTests {
    @Test("the quota summary maps its four pool buckets")
    func quotaSummary() {
        let body = Data("""
        {"groups": [{"buckets": [
            {"bucketId": "gemini-5h", "remainingFraction": 0.75, "resetTime": "2026-07-03T04:00:00Z"},
            {"bucketId": "gemini-weekly", "remainingFraction": 0.5},
            {"bucketId": "3p-5h", "remainingFraction": 0.25},
            {"bucketId": "3p-weekly", "remainingFraction": 1.0}
        ]}]}
        """.utf8)

        let metrics = AntigravityUsageMapper.quotaSummaryMetrics(body)
        #expect(metrics?.map(\.title) == ["Gemini 5h", "Gemini Weekly", "Claude & GPT 5h", "Claude & GPT Weekly"])
        guard case let .progress(used, _, _, _, _) = metrics?[0].value else {
            Issue.record("expected a progress metric")
            return
        }
        #expect(used == 25)
        guard case let .progress(claudeUsed, _, _, _, _) = metrics?[2].value else {
            Issue.record("expected a progress metric")
            return
        }
        #expect(claudeUsed == 75)
    }

    @Test("the LS envelope variant unwraps `response`")
    func quotaSummaryEnvelope() {
        let body = Data("""
        {"response": {"groups": [{"buckets": [
            {"bucketId": "gemini-5h", "remainingFraction": 1.0}
        ]}]}}
        """.utf8)
        let metrics = AntigravityUsageMapper.quotaSummaryMetrics(body)
        #expect(metrics?.count == 1)
        #expect(metrics?.first?.title == "Gemini 5h")
    }

    @Test("a parsed summary with no usable buckets is authoritative and empty")
    func emptySummary() {
        #expect(AntigravityUsageMapper.quotaSummaryMetrics(Data(#"{"groups": []}"#.utf8)) == [])
        // Not a summary at all → nil lets the caller fall back to legacy endpoints.
        #expect(AntigravityUsageMapper.quotaSummaryMetrics(Data(#"{"models": {}}"#.utf8)) == nil)
        #expect(AntigravityUsageMapper.quotaSummaryMetrics(Data("garbage".utf8)) == nil)
    }

    @Test("unrecognized bucket ids never silently join a pool")
    func unknownBucketDropped() {
        let body = Data("""
        {"groups": [{"buckets": [
            {"bucketId": "gemini-5h", "remainingFraction": 0.5},
            {"bucketId": "future-bucket", "remainingFraction": 0.1}
        ]}]}
        """.utf8)
        let metrics = AntigravityUsageMapper.quotaSummaryMetrics(body)
        #expect(metrics?.count == 1)
        #expect(metrics?.first?.title == "Gemini 5h")
    }

    @Test("legacy pooling keeps each pool's worst fraction")
    func pooling() {
        let metrics = AntigravityUsageMapper.pooledMetrics([
            AntigravityModelQuota(label: "Gemini 3 Pro (High)", modelID: "gemini-3-pro",
                                  remainingFraction: 0.9, resetTime: nil),
            AntigravityModelQuota(label: "Gemini 3 Flash", modelID: "gemini-3-flash",
                                  remainingFraction: 0.4, resetTime: nil),
            AntigravityModelQuota(label: "Claude Sonnet 4.5", modelID: "claude-sonnet",
                                  remainingFraction: 0.7, resetTime: nil),
            AntigravityModelQuota(label: "GPT-OSS 120B", modelID: "gpt-oss",
                                  remainingFraction: 0.2, resetTime: nil),
            // Blacklisted internal model is dropped entirely.
            AntigravityModelQuota(label: "Ghost", modelID: "MODEL_PLACEHOLDER_M9",
                                  remainingFraction: 0.0, resetTime: nil),
        ])

        #expect(metrics.map(\.title) == ["Gemini 5h", "Claude & GPT 5h"])
        guard case let .progress(sessionUsed, _, _, _, sessionWindow) = metrics[0].value,
              case let .progress(claudeUsed, _, _, _, _) = metrics[1].value
        else {
            Issue.record("expected progress metrics")
            return
        }
        #expect(sessionUsed == 60)
        #expect(claudeUsed == 80)
        #expect(sessionWindow == 18_000)
    }

    @Test("GetUserStatus prefers the Google user tier over the plan name")
    func userStatusPlan() {
        let body = Data("""
        {"userStatus": {
            "userTier": {"name": "Google AI Ultra"},
            "planStatus": {"planInfo": {"planName": "Pro"}},
            "cascadeModelConfigData": {"clientModelConfigs": [
                {"label": "Gemini 3 Pro (High)", "modelOrAlias": {"model": "gemini-3-pro"},
                 "quotaInfo": {"remainingFraction": 0.5}}
            ]}
        }}
        """.utf8)
        let parsed = AntigravityUsageMapper.userStatus(body)
        #expect(parsed?.plan == "Ultra")
        #expect(parsed?.quotas.count == 1)
        #expect(parsed?.quotas.first?.remainingFraction == 0.5)
    }

    @Test("GetUserStatus extracts the account email")
    func userStatusEmail() {
        let body = Data("""
        {"userStatus": {"email": "dev@example.com", "planStatus": {"planInfo": {"planName": "Pro"}}}}
        """.utf8)
        let parsed = AntigravityUsageMapper.userStatus(body)
        #expect(parsed?.email == "dev@example.com")
        #expect(parsed?.plan == "Pro")
    }

    @Test("merging a partial summary preserves summary buckets and adds missing pools in order")
    func mergePartialSummary() {
        let summary = AntigravityUsageMapper.quotaSummaryMetrics(Data("""
        {"groups": [{"buckets": [
            {"bucketId": "3p-weekly", "remainingFraction": 0.9},
            {"bucketId": "3p-5h", "remainingFraction": 1.0}
        ]}]}
        """.utf8)) ?? []
        let fallback = AntigravityUsageMapper.pooledMetrics([
            AntigravityModelQuota(label: "Gemini 3 Flash", modelID: "gemini-3-flash",
                                  remainingFraction: 0.83, resetTime: nil),
            AntigravityModelQuota(label: "Claude Opus", modelID: "claude-opus",
                                  remainingFraction: 0.5, resetTime: nil),
        ])
        let merged = AntigravityUsageMapper.mergeSummaryMetrics(summary, fallback: fallback)
        #expect(merged.map(\.title) == ["Gemini 5h", "Claude & GPT 5h", "Claude & GPT Weekly"])
        guard case let .progress(sessionUsed, _, _, _, _) = merged[0].value,
              case let .progress(claudeUsed, _, _, _, _) = merged[1].value
        else {
            Issue.record("expected progress metrics")
            return
        }
        #expect(sessionUsed == 17)
        // Authoritative summary wins for Claude even though fallback differed.
        #expect(claudeUsed == 0)
    }

    @Test("agy usage JSON maps pools, model lists, and drops epoch-0 reset times")
    func cliUsageMapping() throws {
        let json = Data("""
        {
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "description": "Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
                            "buckets": [
                                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.8114, "reset_time": "2026-12-08T07:53:36Z"},
                                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.9809, "reset_time": "2026-12-02T08:50:30Z"}
                            ]
                        },
                        {
                            "name": "Claude and GPT models",
                            "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                            "buckets": [
                                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                                {"id": "3p-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
                            ]
                        }
                    ]
                }
            }
        }
        """.utf8)
        let metrics = try #require(AntigravityUsageMapper.cliUsageMetrics(json))
        #expect(metrics.map(\.id) == [
            "session", "weekly", "claude", "claude-weekly",
            "models-gemini", "models-claude-gpt",
        ])
        #expect(metrics.map(\.title) == [
            "Gemini 5h", "Gemini Weekly", "Claude & GPT 5h", "Claude & GPT Weekly",
            "Gemini Models", "Claude & GPT Models",
        ])
        guard case let .progress(sessionUsed, _, _, sessionReset, _) = metrics[0].value,
              case let .progress(weeklyUsed, _, _, _, _) = metrics[1].value,
              case let .progress(claudeUsed, _, _, claudeReset, _) = metrics[2].value,
              case let .progress(_, _, _, claudeWeeklyReset, _) = metrics[3].value,
              case let .text(geminiModels) = metrics[4].value,
              case let .text(thirdPartyModels) = metrics[5].value
        else {
            Issue.record("expected progress and model text metrics")
            return
        }
        #expect(sessionUsed == 2)
        #expect(sessionReset != nil)
        #expect(weeklyUsed == 19)
        #expect(claudeUsed == 0)
        #expect(claudeReset == nil)
        #expect(claudeWeeklyReset == nil)
        #expect(metrics[4].section == .perModel)
        #expect(geminiModels == "Gemini 4 Neon, Gemini 4 Carbon")
        #expect(metrics[5].section == .perModel)
        #expect(thirdPartyModels == "Claude Opus 5.5, Claude Sonnet 5.5")
    }

    @Test("agy usage JSON surfaces additional groups and buckets dynamically")
    func cliUsageDynamicBuckets() throws {
        let json = Data("""
        {
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "buckets": [
                                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.9}
                            ]
                        },
                        {
                            "name": "Image Models",
                            "description": "Models within this group: Imagen 4",
                            "buckets": [
                                {"id": "image-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.5},
                                {"id": "image-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.8},
                                {"id": "image-daily", "name": "Daily Limit Remaining", "window": "daily", "remaining_fraction": 0.7}
                            ]
                        },
                        {
                            "name": "Empty Group",
                            "description": "Models within this group: Unused Model",
                            "buckets": []
                        }
                    ]
                }
            }
        }
        """.utf8)
        let metrics = try #require(AntigravityUsageMapper.cliUsageMetrics(json))
        #expect(metrics.map(\.id) == [
            "session", "bucket-image-5h", "bucket-image-weekly", "bucket-image-daily", "models-image",
        ])
        #expect(metrics.map(\.title) == [
            "Gemini 5h", "Image 5h", "Image Weekly", "Image — Daily", "Image Models",
        ])
        guard case let .progress(image5hUsed, _, _, _, image5hWindow) = metrics[1].value,
              case let .progress(imageWeeklyUsed, _, _, _, imageWeeklyWindow) = metrics[2].value,
              case let .progress(imageDailyUsed, _, _, _, imageDailyWindow) = metrics[3].value,
              case let .text(imageModels) = metrics[4].value
        else {
            Issue.record("expected dynamic bucket progress and model metrics")
            return
        }
        #expect(image5hUsed == 20)
        #expect(image5hWindow == 18_000)
        #expect(imageWeeklyUsed == 50)
        #expect(imageWeeklyWindow == 604_800)
        #expect(imageDailyUsed == 30)
        #expect(imageDailyWindow == nil)
        #expect(imageModels == "Imagen 4")
    }

    @Test("agy usage labels translate in Simplified Chinese")
    func cliUsageChineseLabels() throws {
        let json = Data("""
        {
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "description": "Models within this group: Gemini 4 Neon",
                            "buckets": [
                                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.9},
                                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.6}
                            ]
                        },
                        {
                            "name": "Claude and GPT models",
                            "description": "Models within this group: Claude Opus 5.5",
                            "buckets": [
                                {"id": "3p-5h", "window": "5h", "remaining_fraction": 1.0},
                                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1.0}
                            ]
                        }
                    ]
                }
            }
        }
        """.utf8)
        let metrics = try PrismLocalization.$language.withValue("zh-Hans") {
            try #require(AntigravityUsageMapper.cliUsageMetrics(json))
        }
        #expect(metrics.map(\.title) == [
            "Gemini 5 小时", "Gemini 每周", "Claude & GPT 5 小时", "Claude & GPT 每周",
            "Gemini 模型", "Claude & GPT 模型",
        ])
    }

    @Test("agy usage JSON rejects non-SUCCESS status")
    func cliUsageNonSuccess() {
        let json = Data(#"{"status":"ERROR","command":{"name":"usage","data":{"groups":[]}}}"#.utf8)
        #expect(AntigravityUsageMapper.cliUsageMetrics(json) == nil)
    }
}

@Suite("Antigravity language server discovery", .english)
struct AntigravityDiscoveryTests {
    @Test("a language_server process is matched by marker and its flags extracted")
    func matchesProcess() {
        let ps = """
          501 /Applications/Antigravity.app/Contents/MacOS/Antigravity
          502 /path/to/language_server_macos_arm --csrf_token=tok-abc --app_data_dir antigravity --extension_server_port 43300
          503 /other/language_server_macos_arm --csrf_token=tok-other --app_data_dir windsurf
        """
        let options = AntigravityLanguageServerDiscovery.Options(
            processName: "language_server",
            markers: ["antigravity", "antigravity-ide"],
            csrfFlag: "--csrf_token",
            portFlag: "--extension_server_port")
        let candidates = AntigravityLanguageServerDiscovery.rankedCandidates(
            psOutput: ps, options: options)
        #expect(candidates.count == 1)
        #expect(candidates.first?.pid == 502)
        #expect(AntigravityLanguageServerDiscovery.extractFlag(
            command: candidates[0].command, flag: "--csrf_token") == "tok-abc")
        #expect(AntigravityLanguageServerDiscovery.extractFlag(
            command: candidates[0].command, flag: "--extension_server_port") == "43300")
    }

    @Test("lsof output yields deduped ascending ports")
    func parsesPorts() {
        let lsof = """
        COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
        langua+ 5022 user  123u  IPv6 0x123      0t0  TCP 127.0.0.1:52168 (LISTEN)
        langua+ 5022 user  124u  IPv6 0x124      0t0  TCP 127.0.0.1:52168 (LISTEN)
        langua+ 5022 user  125u  IPv6 0x125      0t0  TCP 127.0.0.1:52200 (LISTEN)
        """
        #expect(AntigravityLanguageServerDiscovery.parseListeningPorts(lsof) == [52168, 52200])
    }

    @Test("the agy CLI matches as a bare or pathed executable")
    func agyExecutable() {
        let ps = """
          700 agy
          701 /Users/x/.local/bin/agy --print hello
          702 /usr/bin/git -C /Users/x/.gemini/antigravity-cli/scratch/ws status
          703 /tmp/notagy/server
        """
        let options = AntigravityLanguageServerDiscovery.Options(
            processName: "agy", markers: [],
            executableMarkers: ["antigravity-cli", "antigravity_cli"],
            csrfFlag: "--csrf_token", csrfOptional: true,
            portFlag: "--extension_server_port")
        let candidates = AntigravityLanguageServerDiscovery.rankedCandidates(
            psOutput: ps, options: options)
        // The git helper runs *inside* a CLI directory but its executable is
        // /usr/bin/git — it must not be mistaken for the server.
        #expect(candidates.map(\.pid) == [700, 701])
    }

    @Test("a language_server under antigravity-cli matches via its executable path")
    func cliBundledLanguageServer() {
        let ps = """
          800 /Users/x/.gemini/antigravity-cli/bin/language_server --app_data_dir /Users/x/.gemini/antigravity-cli
          801 /other/language_server --csrf_token=tok --app_data_dir windsurf
        """
        let options = AntigravityLanguageServerDiscovery.Options(
            processName: "agy", markers: [],
            executableMarkers: ["antigravity-cli", "antigravity_cli"],
            csrfFlag: "--csrf_token", csrfOptional: true,
            portFlag: "--extension_server_port")
        let candidates = AntigravityLanguageServerDiscovery.rankedCandidates(
            psOutput: ps, options: options)
        #expect(candidates.map(\.pid) == [800])
    }

    @Test("a missing csrf flag only skips candidates that require it")
    func csrfOptional() {
        let runner = StubAntigravityRunner(psOutput: " 900 /Users/x/.local/bin/agy\n")
        let discovery = AntigravityLanguageServerDiscovery(processRunner: runner)
        var options = AntigravityLanguageServerDiscovery.Options(
            processName: "agy", markers: [], csrfFlag: "--csrf_token")

        // Token required: the tokenless process is skipped.
        #expect(discovery.discover(options) == nil)

        // The CLI server ignores the token — it gets the stand-in the header
        // carries instead.
        options.csrfOptional = true
        let result = discovery.discover(options)
        #expect(result?.pid == 900)
        #expect(result?.csrf == "cli-dummy-token")
        #expect(result?.ports == [54400])
    }

    @Test("the renamed Gemini desktop app is an app marker")
    func geminiAppMarker() {
        let ps = """
          910 /Applications/Gemini.app/Contents/Resources/language_server --csrf_token=tok --app_data_dir antigravity
        """
        let options = AntigravityLanguageServerDiscovery.Options(
            processName: "language_server",
            markers: [
                "antigravity", "antigravity-ide",
                "antigravity.app", "antigravity ide.app", "gemini.app",
            ],
            csrfFlag: "--csrf_token",
            portFlag: "--extension_server_port")
        let candidates = AntigravityLanguageServerDiscovery.rankedCandidates(
            psOutput: ps, options: options)
        #expect(candidates.map(\.pid) == [910])
    }

    @Test("the extension port carries its own csrf token")
    func extensionCSRF() {
        #expect(AntigravityLanguageServerDiscovery.extractFlag(
            command: "/bin/language_server --csrf_token=main --extension_server_csrf_token ext-tok",
            flag: "--extension_server_csrf_token") == "ext-tok")
    }
}

@Suite("Antigravity provider", .english)
struct AntigravityProviderTests {
    static func makeProvider(
        installPresent: Bool = true,
        cliAvailable: Bool = false,
        runner: any AntigravityProcessRunning = NoLanguageServerRunner(),
        ls: StubHTTPClient
    ) -> AntigravityAgentUsageProvider {
        var provider = AntigravityAgentUsageProvider()
        provider.installPresence = { installPresent }
        provider.cliExecutables = ["/mock/bin/agy"]
        provider.fileExists = { _ in cliAvailable }
        provider.usageClient.loopbackClient = ls
        provider.discovery = AntigravityLanguageServerDiscovery(processRunner: runner)
        return provider
    }

    /// The stub LS answers any method 200 by default; tests override per path.
    private static let agyRunner = StubAntigravityRunner(
        psOutput: " 42 /Users/x/.local/bin/agy\n")

    @Test("a running agy CLI answers the quota summary with no credential at all")
    func agyLanguageServerPath() async {
        let provider = Self.makeProvider(runner: Self.agyRunner, ls: StubHTTPClient { request in
            // The CLI ignores the token but the header is always sent.
            #expect(request.headers["x-codeium-csrf-token"] == "cli-dummy-token")
            #expect(request.url.host() == "127.0.0.1")
            #expect(request.url.port == 54400)
            switch request.url.absoluteString {
            case let url where url.hasSuffix("GetUnleashData"):
                return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
            case let url where url.hasSuffix("GetUserStatus"):
                return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {"userStatus": {"email": "dev@example.com", "userTier": {"name": "Google AI Pro"}}}
                """.utf8))
            case let url where url.hasSuffix("RetrieveUserQuotaSummary"):
                return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data("""
                {"groups": [{"buckets": [{"bucketId": "gemini-5h", "remainingFraction": 0.5}]}]}
                """.utf8))
            default:
                return AgentUsageHTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        })

        let result = await provider.fetchUsage()
        guard case let .success(report) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(report.plan == "Pro")
        #expect(report.accountLabel == "dev@example.com")
        #expect(report.metrics.map(\.title) == ["Gemini 5h"])
    }

    @Test("the desktop language server sends its real csrf token")
    func desktopCSRF() async {
        let provider = Self.makeProvider(
            runner: StubAntigravityRunner(psOutput: """
             42 /path/language_server_macos_arm --csrf_token=tok-abc --app_data_dir antigravity
            """),
            ls: StubHTTPClient { request in
                #expect(request.headers["x-codeium-csrf-token"] == "tok-abc")
                if request.url.absoluteString.hasSuffix("GetUnleashData") {
                    return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
                }
                if request.url.absoluteString.hasSuffix("GetUserStatus") {
                    return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data("""
                    {"userStatus": {"planStatus": {"planInfo": {"planName": "Pro"}},
                     "cascadeModelConfigData": {"clientModelConfigs": [
                        {"label": "Gemini 3 Pro", "modelOrAlias": {"model": "gemini-3-pro"},
                         "quotaInfo": {"remainingFraction": 0.5}}]}}}
                    """.utf8))
                }
                // No quota summary on this build → legacy pooled metrics.
                return AgentUsageHTTPResponse(statusCode: 404, headers: [:], body: Data())
            })

        let result = await provider.fetchUsage()
        guard case let .success(report) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(report.plan == "Pro")
        #expect(report.metrics.map(\.title) == ["Gemini 5h"])
    }

    @Test("an install without a running server stays enabled but reports not-running")
    func installedNotRunning() async {
        let provider = Self.makeProvider(
            installPresent: true,
            runner: NoLanguageServerRunner(),
            ls: StubHTTPClient(status: 200, body: "{}"))
        #expect(provider.hasLocalCredentials())
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .notConfigured = failure {} else {
            Issue.record("expected notConfigured, got \(failure)")
        }
    }

    @Test("no install and no process means not configured")
    func notConfigured() async {
        let provider = Self.makeProvider(
            installPresent: false,
            runner: NoLanguageServerRunner(),
            ls: StubHTTPClient(status: 200, body: "{}"))
        #expect(!provider.hasLocalCredentials())
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .notConfigured = failure {} else {
            Issue.record("expected notConfigured, got \(failure)")
        }
    }

    @Test("a process whose ports never answer is a network failure")
    func unreachable() async {
        let provider = Self.makeProvider(
            runner: Self.agyRunner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .network = failure {} else {
            Issue.record("expected network, got \(failure)")
        }
    }

    @Test("a server rejecting the stand-in token reports unreachable")
    func csrfRejected() async {
        // Live `agy` builds generate the CSRF token at runtime: the dummy
        // token earns a 401 on every method, so the endpoint is skipped like
        // a dead port and the surface error is a network one, not a parse
        // failure or a credential problem.
        let provider = Self.makeProvider(
            runner: Self.agyRunner,
            ls: StubHTTPClient(status: 401, body: #"{"code":"unauthenticated","message":"invalid CSRF token"}"#))
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .network = failure {} else {
            Issue.record("expected network, got \(failure)")
        }
    }

    @Test("a build without GetUnleashData still answers the real endpoints")
    func unleashMissing() async {
        let provider = Self.makeProvider(
            runner: Self.agyRunner,
            ls: StubHTTPClient { request in
                if request.url.absoluteString.hasSuffix("GetUnleashData") {
                    return AgentUsageHTTPResponse(statusCode: 404, headers: [:], body: Data())
                }
                if request.url.absoluteString.hasSuffix("RetrieveUserQuotaSummary") {
                    return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data("""
                    {"groups": [{"buckets": [{"bucketId": "gemini-5h", "remainingFraction": 0.5}]}]}
                    """.utf8))
                }
                return AgentUsageHTTPResponse(statusCode: 404, headers: [:], body: Data())
            })
        let result = await provider.fetchUsage()
        guard case let .success(report) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(report.metrics.map(\.title) == ["Gemini 5h"])
    }

    @Test("endpoints answering with unusable data are an invalid response")
    func unparseable() async {
        let provider = Self.makeProvider(
            runner: Self.agyRunner,
            ls: StubHTTPClient(status: 200, body: "not json"))
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .invalidResponse = failure {} else {
            Issue.record("expected invalidResponse, got \(failure)")
        }
    }

    // MARK: - CLI fallback (`agy usage --json`)

    @Test("a dead local API falls back to `agy usage --json`")
    func cliFallback() async {
        let cliJSON = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"name":"Gemini Models","buckets":[
                {"id":"gemini-5h","remaining_fraction":0.98,"reset_time":"2026-12-02T08:50:30Z"},
                {"id":"gemini-weekly","remaining_fraction":0.81,"reset_time":"2026-12-08T07:53:36Z"}
            ]},
            {"name":"Claude and GPT models","buckets":[
                {"id":"3p-5h","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"},
                {"id":"3p-weekly","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"}
            ]}
        ]}}}
        """
        let runner = CLIFallbackRunner(psOutput: "", cliResult: AntigravityProcessResult(exitCode: 0, stdout: cliJSON))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })

        let result = await provider.fetchUsage()
        guard case let .success(report) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(runner.cliExecutable == "/mock/bin/agy")
        #expect(runner.cliInvocations == [["usage", "--json"]])
        #expect(report.metrics.map(\.title) == ["Gemini 5h", "Gemini Weekly", "Claude & GPT 5h", "Claude & GPT Weekly"])
    }

    @Test("an older agy without the `usage` subcommand falls back to `agy -p /usage`")
    func cliLegacyPrintFallback() async {
        let cliJSON = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"buckets":[{"id":"gemini-5h","remaining_fraction":0.75}]}
        ]}}}
        """
        let runner = CLIFallbackRunner(psOutput: "") { arguments in
            if arguments.first == "usage" {
                return AntigravityProcessResult(
                    exitCode: 2,
                    stdout: "",
                    stderr: #"Error: unexpected argument "usage"."#)
            }
            return AntigravityProcessResult(exitCode: 0, stdout: cliJSON)
        }
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })

        let result = await provider.fetchUsage()
        guard case let .success(report) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(runner.cliInvocations.count == 2)
        #expect(runner.cliInvocations[0] == ["usage", "--json"])
        #expect(runner.cliInvocations[1].prefix(4) == ["-p", "/usage", "--output-format", "json"])
        #expect(report.metrics.map(\.title) == ["Gemini 5h"])
    }

    @Test("a CSRF-gated agy still falls back to `agy usage --json`")
    func csrfGatedFallsBack() async {
        let cliJSON = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"buckets":[{"id":"3p-weekly","remaining_fraction":0.9}]}
        ]}}}
        """
        let runner = CLIFallbackRunner(
            psOutput: " 42 /Users/x/.local/bin/agy\n",
            cliResult: AntigravityProcessResult(exitCode: 0, stdout: cliJSON))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient(status: 401, body: #"{"code":"unauthenticated"}"#))
        let result = await provider.fetchUsage()
        guard case let .success(report) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(report.metrics.map(\.title) == ["Claude & GPT Weekly"])
    }

    @Test("an auth failure from `agy usage --json` surfaces as authExpired without retrying")
    func cliUnauthorized() async {
        let runner = CLIFallbackRunner(
            psOutput: "",
            cliResult: AntigravityProcessResult(exitCode: 1, stdout: "Not signed in. Run `agy` to login."))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        #expect(runner.cliInvocations.count == 1)
        if case .authExpired = failure {} else {
            Issue.record("expected authExpired, got \(failure)")
        }
    }

    @Test("an auth failure on stderr from `agy usage --json` surfaces as authExpired")
    func cliUnauthorizedStderr() async {
        let runner = CLIFallbackRunner(
            psOutput: "",
            cliResult: AntigravityProcessResult(
                exitCode: 1, stdout: "", stderr: "error: unauthorized (401) — please sign in"))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .authExpired = failure {} else {
            Issue.record("expected authExpired, got \(failure)")
        }
    }

    @Test("a JSON error response with auth text from `agy usage --json` surfaces as authExpired")
    func cliUnauthorizedJSON() async {
        let runner = CLIFallbackRunner(
            psOutput: "",
            cliResult: AntigravityProcessResult(
                exitCode: 0, stdout: #"{"status":"ERROR","response":"Not signed in. Run agy to login."}"#))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .authExpired = failure {} else {
            Issue.record("expected authExpired, got \(failure)")
        }
    }

    @Test("a non-zero exit from `agy usage --json` without auth error surfaces as network failure without retrying")
    func cliNetworkFailure() async {
        let runner = CLIFallbackRunner(
            psOutput: "",
            cliResult: AntigravityProcessResult(exitCode: 1, stdout: "dial tcp: i/o timeout"))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        #expect(runner.cliInvocations.count == 1)
        if case .network = failure {} else {
            Issue.record("expected network, got \(failure)")
        }
    }

    @Test("unparseable JSON from `agy usage --json` surfaces as invalidResponse")
    func cliInvalidResponse() async {
        let runner = CLIFallbackRunner(
            psOutput: "",
            cliResult: AntigravityProcessResult(exitCode: 0, stdout: "not json"))
        let provider = Self.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in throw AgentUsageClientError.transport })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .invalidResponse = failure {} else {
            Issue.record("expected invalidResponse, got \(failure)")
        }
    }

    @Test("a CSRF rejection after GetUnleashData 404 without CLI reports network failure")
    func csrfRejectedAfterUnleash404() async {
        let provider = Self.makeProvider(
            runner: Self.agyRunner,
            ls: StubHTTPClient { request in
                if request.url.absoluteString.hasSuffix("GetUnleashData") {
                    return AgentUsageHTTPResponse(statusCode: 404, headers: [:], body: Data("404 page not found".utf8))
                }
                return AgentUsageHTTPResponse(
                    statusCode: 401, headers: [:],
                    body: Data(#"{"code":"unauthenticated","message":"invalid CSRF token"}"#.utf8))
            })
        let result = await provider.fetchUsage()
        guard case let .failure(failure) = result else {
            Issue.record("expected a failure")
            return
        }
        if case .network = failure {} else {
            Issue.record("expected network, got \(failure)")
        }
    }
}

private final class CLIFallbackRunner: AntigravityProcessRunning, @unchecked Sendable {
    private let base: StubAntigravityRunner
    private let handler: @Sendable ([String]) -> AntigravityProcessResult
    private let lock = NSLock()
    private var recordedExecutable: String?
    private var recordedInvocations: [[String]] = []

    init(psOutput: String, cliResult: AntigravityProcessResult) {
        self.base = StubAntigravityRunner(psOutput: psOutput)
        self.handler = { _ in cliResult }
    }

    init(psOutput: String, handler: @escaping @Sendable ([String]) -> AntigravityProcessResult) {
        self.base = StubAntigravityRunner(psOutput: psOutput)
        self.handler = handler
    }

    var cliExecutable: String? { lock.withLock { recordedExecutable } }
    var cliInvocations: [[String]] { lock.withLock { recordedInvocations } }

    func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> AntigravityProcessResult {
        if executable == "/mock/bin/agy" {
            lock.withLock {
                recordedExecutable = executable
                recordedInvocations.append(arguments)
            }
            return handler(arguments)
        }
        return try base.run(executable: executable, arguments: arguments, timeout: timeout)
    }
}

@MainActor
@Suite("Antigravity provider deadline and cancellation", .english)
struct AntigravityProviderLifecycleTests {
    @Test("cancelling either local probe stops discovery and CLI fallback", arguments: [false, true])
    func cancelledProbe(cli: Bool) async {
        let started = AgentUsageTestEvent()
        let runner = CountingAntigravityRunner(base: StubAntigravityRunner(psOutput: cli
            ? "42 /Users/x/.local/bin/agy"
            : "42 /path/language_server_macos_arm --csrf_token=token --app_data_dir antigravity"))
        let provider = AntigravityProviderTests.makeProvider(
            cliAvailable: true,
            runner: runner,
            ls: StubHTTPClient { _ in
                started.signal()
                try await Task.sleep(for: .seconds(30))
                return AgentUsageHTTPResponse(statusCode: 200, headers: [:], body: Data())
            })
        let task = Task { await provider.fetchUsage() }
        let didStart = await started.wait()
        task.cancel()
        let result = await task.value

        #expect(didStart)
        #expect(result == .failure(.network("Cancelled.")))
        #expect(runner.scanCount == (cli ? 2 : 1))
        #expect(runner.cliCount == 0)
    }

    @Test("an already cancelled refresh does not start discovery")
    func cancelledBeforeDiscovery() async {
        let runner = CountingAntigravityRunner(base: StubAntigravityRunner(psOutput: ""))
        let gate = AgentUsageTestGate()
        let provider = AntigravityProviderTests.makeProvider(
            runner: runner, ls: StubHTTPClient(status: 500))
        let task = Task {
            await gate.wait()
            return await provider.fetchUsage()
        }
        task.cancel()
        await gate.open()
        let result = await task.value
        #expect(result == .failure(.network("Cancelled.")))
        #expect(runner.scanCount == 0)
    }

    @Test("cancellation returns while subprocess discovery is still blocked")
    func blockedDiscoveryCancellation() async {
        let runner = BlockingAntigravityRunner()
        defer { runner.release() }
        let provider = AntigravityProviderTests.makeProvider(
            runner: runner, ls: StubHTTPClient(status: 500))
        let task = Task { await provider.fetchUsage() }
        let didStart = await runner.started.wait()
        #expect(didStart)

        let cancelledAt = ContinuousClock.now
        task.cancel()
        let result = await task.value
        #expect(result == .failure(.network("Cancelled.")))
        #expect(ContinuousClock.now - cancelledAt < .seconds(2))
    }

    @Test("cancelling an async subprocess terminates the child promptly")
    func asyncSubprocessCancellation() async {
        let runner = SystemAntigravityProcessRunner()
        let task = Task {
            try await runner.runAsync(executable: "/bin/sleep", arguments: ["30"], timeout: 10)
        }
        try? await Task.sleep(for: .milliseconds(50))
        let cancelledAt = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            #expect(ContinuousClock.now - cancelledAt < .seconds(2))
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
    }
}

private final class BlockingAntigravityRunner: AntigravityProcessRunning, @unchecked Sendable {
    let started = AgentUsageTestEvent()
    private let gate = DispatchSemaphore(value: 0)

    func run(executable: String, arguments: [String], timeout: TimeInterval) throws
        -> AntigravityProcessResult
    {
        started.signal()
        _ = gate.wait(timeout: .now() + 5)
        return AntigravityProcessResult(exitCode: 0, stdout: "")
    }

    func release() { gate.signal() }
}

private final class CountingAntigravityRunner: AntigravityProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var scans = 0
    private var clis = 0
    let base: StubAntigravityRunner

    init(base: StubAntigravityRunner) { self.base = base }

    var scanCount: Int { lock.withLock { scans } }
    var cliCount: Int { lock.withLock { clis } }

    func run(executable: String, arguments: [String], timeout: TimeInterval) throws
        -> AntigravityProcessResult
    {
        if executable == "/bin/ps" { lock.withLock { scans += 1 } }
        if executable == "/mock/bin/agy" { lock.withLock { clis += 1 } }
        return try base.run(executable: executable, arguments: arguments, timeout: timeout)
    }
}
