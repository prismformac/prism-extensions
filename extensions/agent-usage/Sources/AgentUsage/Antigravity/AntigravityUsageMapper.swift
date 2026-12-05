import Foundation
import PrismExtensionKit

/// One model's quota as any Cloud Code endpoint reports it, normalized before
/// pooling. `remainingFraction` is 0…1 (1 = full); a model with no quota info
/// is treated as depleted.
struct AntigravityModelQuota: Equatable, Sendable {
    var label: String
    var modelID: String?
    var remainingFraction: Double
    var resetTime: Date?
    /// False when the LS endpoint omitted `remainingFraction` and the mapper
    /// substituted 0 — such entries must never supplement a partial summary.
    var hasExplicitFraction: Bool = true
}

/// Turns Antigravity's quota responses into metrics. The authoritative source
/// is `retrieveUserQuotaSummary` / `agy usage --json`: two pools — Gemini
/// ("Gemini 5h"/"Gemini Weekly") and third-party models ("Claude & GPT 5h"/
/// "Claude & GPT Weekly") — each with a rolling 5-hour and a weekly window,
/// plus any additional groups/buckets or model lists `agy usage --json` reports.
/// Builds without that RPC fall back to the legacy per-model endpoints, whose
/// quotas collapse into the two 5-hour pool meters keeping each pool's worst
/// remaining fraction.
enum AntigravityUsageMapper {
    /// Internal/duplicate model IDs that must never surface as a meter.
    static let modelBlacklist: Set<String> = [
        "MODEL_CHAT_20706", "MODEL_CHAT_23310",
        "MODEL_GOOGLE_GEMINI_2_5_FLASH", "MODEL_GOOGLE_GEMINI_2_5_FLASH_THINKING",
        "MODEL_GOOGLE_GEMINI_2_5_FLASH_LITE", "MODEL_GOOGLE_GEMINI_2_5_PRO",
        "MODEL_PLACEHOLDER_M19", "MODEL_PLACEHOLDER_M9", "MODEL_PLACEHOLDER_M12",
    ]

    static let sessionWindowSeconds = 18_000
    static let weeklyWindowSeconds = 604_800

    enum Pool {
        /// The shared Gemini pool's rolling 5-hour and weekly windows.
        case session, weekly
        /// The shared non-Gemini pool (Claude, GPT-OSS, …).
        case claude, claudeWeekly

        var id: String {
            switch self {
            case .session: "session"
            case .weekly: "weekly"
            case .claude: "claude"
            case .claudeWeekly: "claude-weekly"
            }
        }

        var title: String {
            switch self {
            case .session: localized("\("Gemini") 5h")
            case .weekly: localized("\("Gemini") Weekly")
            case .claude: localized("\("Claude & GPT") 5h")
            case .claudeWeekly: localized("\("Claude & GPT") Weekly")
            }
        }

        var windowSeconds: Int {
            switch self {
            case .session, .claude: sessionWindowSeconds
            case .weekly, .claudeWeekly: weeklyWindowSeconds
            }
        }
    }

    /// The four pool buckets `retrieveUserQuotaSummary` reports, matched by
    /// exact `bucketId` only — a future bucket must never silently join a pool.
    static let summaryBuckets: [(bucketID: String, pool: Pool)] = [
        ("gemini-5h", .session),
        ("gemini-weekly", .weekly),
        ("3p-5h", .claude),
        ("3p-weekly", .claudeWeekly),
    ]

    // MARK: - Quota summary (authoritative)

    /// `retrieveUserQuotaSummary` → up to four pool meters. `nil` means "not a
    /// summary" and the caller may fall back; a non-nil result — even an empty
    /// one — is authoritative: the legacy path fabricates "fully used" from
    /// missing quota info, so a parsed summary must never fall through to it.
    /// A bucket without a usable `remainingFraction` drops its own line rather
    /// than fabricating 0% or 100%.
    static func quotaSummaryMetrics(_ data: Data) -> [AgentUsageMetric]? {
        guard let root = AgentUsageParse.jsonObject(data) else { return nil }
        // The envelope arrives as {"response": …}, {"summary": …}, or bare —
        // the LS RPC uses "response", the Cloud Code endpoint may use either.
        let container = (root["response"] as? [String: Any])
            ?? (root["summary"] as? [String: Any])
            ?? root
        guard let groups = container["groups"] as? [[String: Any]] else { return nil }

        var pooled: [String: (fraction: Double, resetTime: Date?)] = [:]
        for bucket in groups.flatMap({ ($0["buckets"] as? [[String: Any]]) ?? [] }) {
            guard let id = bucket["bucketId"] as? String,
                  summaryBuckets.contains(where: { $0.bucketID == id }),
                  pooled[id] == nil // duplicate bucket id — first one wins
            else { continue }
            guard let fraction = AgentUsageParse.number(bucket["remainingFraction"]), fraction.isFinite
            else { continue }
            pooled[id] = (fraction, AgentUsageISO8601.date(fromAny: bucket["resetTime"]))
        }

        return summaryBuckets.compactMap { spec in
            guard let entry = pooled[spec.bucketID] else { return nil }
            return metric(pool: spec.pool, fraction: entry.fraction, resetTime: entry.resetTime)
        }
    }

    /// `agy usage --json` (and legacy `agy -p /usage --output-format json`) →
    /// pool quota meters plus per-group model lists when present. Known pools
    /// keep their canonical IDs and order (Gemini 5h first as the primary
    /// meter); any new groups or buckets `agy` adds later surface automatically
    /// using their `group.name` and `window`. Returns `nil` when the payload is
    /// not a successful `usage` command response, and ignores epoch-0
    /// (`1970-01-01T00:00:00Z`) placeholder reset times.
    static func cliUsageMetrics(_ data: Data) -> [AgentUsageMetric]? {
        guard let root = AgentUsageParse.jsonObject(data) else { return nil }
        if let status = AgentUsageParse.string(root["status"]), status != "SUCCESS" {
            return nil
        }
        guard let command = root["command"] as? [String: Any],
              let commandData = command["data"] as? [String: Any],
              let groups = commandData["groups"] as? [[String: Any]]
        else { return nil }

        var knownPooled: [String: (fraction: Double, resetTime: Date?)] = [:]
        var extraMetrics: [AgentUsageMetric] = []
        var modelMetrics: [AgentUsageMetric] = []
        var seenBucketIDs: Set<String> = []
        var seenMetricIDs: Set<String> = Set(summaryBuckets.map(\.pool.id))
        var seenModelIDs: Set<String> = []

        for group in groups {
            let groupLabel = formattedGroupLabel(AgentUsageParse.string(group["name"]))
            let buckets = (group["buckets"] as? [[String: Any]]) ?? []
            var groupExtra: [(rank: Int, metric: AgentUsageMetric)] = []
            var groupHadUsableBucket = false

            for bucket in buckets {
                guard let rawID = AgentUsageParse.string(bucket["id"]),
                      seenBucketIDs.insert(rawID).inserted
                else { continue }
                guard let fraction = AgentUsageParse.number(bucket["remaining_fraction"]),
                      fraction.isFinite
                else { continue }
                let rawReset = AgentUsageISO8601.date(fromAny: bucket["reset_time"])
                let resetTime = rawReset.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                groupHadUsableBucket = true

                if summaryBuckets.contains(where: { $0.bucketID == rawID }) {
                    knownPooled[rawID] = (fraction, resetTime)
                } else {
                    let window = AgentUsageParse.string(bucket["window"])?.lowercased()
                    let windowSeconds: Int?
                    let rank: Int
                    switch window {
                    case "5h":
                        windowSeconds = sessionWindowSeconds
                        rank = 0
                    case "weekly":
                        windowSeconds = weeklyWindowSeconds
                        rank = 1
                    default:
                        windowSeconds = nil
                        rank = 2
                    }
                    let id = uniqueID("bucket-\(slug(rawID))", used: &seenMetricIDs)
                    let title = dynamicBucketTitle(
                        groupLabel: groupLabel,
                        window: window,
                        bucketName: AgentUsageParse.string(bucket["name"]),
                        fallbackID: rawID)
                    groupExtra.append((
                        rank,
                        progressMetric(
                            id: id,
                            title: title,
                            fraction: fraction,
                            resetTime: resetTime,
                            windowSeconds: windowSeconds)
                    ))
                }
            }

            extraMetrics += groupExtra.sorted { $0.rank < $1.rank }.map(\.metric)

            if groupHadUsableBucket,
               let groupLabel,
               let models = groupModels(from: AgentUsageParse.string(group["description"]))
            {
                let id = uniqueID("models-\(slug(groupLabel))", used: &seenModelIDs)
                modelMetrics.append(AgentUsageMetric(
                    id: id,
                    title: localized("\(groupLabel) Models"),
                    section: .perModel,
                    value: .text(models)))
            }
        }

        let knownMetrics = summaryBuckets.compactMap { spec -> AgentUsageMetric? in
            guard let entry = knownPooled[spec.bucketID] else { return nil }
            return metric(pool: spec.pool, fraction: entry.fraction, resetTime: entry.resetTime)
        }
        return knownMetrics + extraMetrics + modelMetrics
    }

    /// `"Gemini Models"` → `"Gemini"`; `"Claude and GPT models"` → `"Claude & GPT"`.
    static func formattedGroupLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmedCredentialValue.nilIfEmpty else { return nil }
        var label = trimmed.replacingOccurrences(
            of: #"\s+models$"#, with: "", options: [.regularExpression, .caseInsensitive])
        label = label.replacingOccurrences(
            of: #"\s+and\s+"#, with: " & ", options: [.regularExpression, .caseInsensitive])
        return label.trimmedCredentialValue.nilIfEmpty ?? trimmed
    }

    /// Extracts the comma-separated model list from `agy usage`'s
    /// `"Models within this group: …"` group description.
    static func groupModels(from description: String?) -> String? {
        guard let trimmed = description?.trimmedCredentialValue.nilIfEmpty else { return nil }
        let prefix = "models within this group:"
        guard trimmed.lowercased().hasPrefix(prefix) else { return nil }
        return String(trimmed.dropFirst(prefix.count)).trimmedCredentialValue.nilIfEmpty
    }

    private static func dynamicBucketTitle(
        groupLabel: String?,
        window: String?,
        bucketName: String?,
        fallbackID: String
    ) -> String {
        switch window {
        case "5h":
            return groupLabel.map { localized("\($0) 5h") } ?? localized("5h Limit")
        case "weekly":
            return groupLabel.map { localized("\($0) Weekly") } ?? localized("Weekly Limit")
        default:
            let cleanedBucket = bucketName?.replacingOccurrences(
                of: #"\s+(?:limit\s+)?remaining$"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            ).trimmedCredentialValue.nilIfEmpty
            if let groupLabel, let cleanedBucket {
                return "\(groupLabel) — \(cleanedBucket)"
            }
            return cleanedBucket ?? groupLabel ?? fallbackID
        }
    }

    private static func uniqueID(_ base: String, used: inout Set<String>) -> String {
        if used.insert(base).inserted { return base }
        var suffix = 2
        while !used.insert("\(base)-\(suffix)").inserted { suffix += 1 }
        return "\(base)-\(suffix)"
    }

    private static func slug(_ value: String) -> String {
        var result = ""
        var previousWasDash = false
        for ch in value.lowercased() {
            if ch.isLetter || ch.isNumber {
                result.append(ch)
                previousWasDash = false
            } else if !result.isEmpty && !previousWasDash {
                result.append("-")
                previousWasDash = true
            }
        }
        while result.last == "-" { result.removeLast() }
        return result.isEmpty ? "other" : result
    }

    // MARK: - Language-server endpoints

    /// LS `GetUserStatus` → plan name + account email + model quotas. Nil when
    /// the body has no `userStatus`. Google's own `userTier` wins over the
    /// Windsurf-inherited `planInfo.planName` (which reads "Pro" for every
    /// paid tier); `planInfo`'s display-name fields are the next fallback.
    static func userStatus(_ data: Data) -> (plan: String?, email: String?, quotas: [AntigravityModelQuota])? {
        guard let root = AgentUsageParse.jsonObject(data),
              let status = root["userStatus"] as? [String: Any]
        else { return nil }
        let tierName = AgentUsageParse.string((status["userTier"] as? [String: Any])?["name"])
        let planInfo = (status["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any]
        let planName = ["planDisplayName", "displayName", "productName", "planName", "planShortName"]
            .lazy.compactMap { AgentUsageParse.string(planInfo?[$0]) }.first
        let configs = ((status["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"]
            as? [[String: Any]]) ?? []
        return (
            formatPlan(tierName ?? planName),
            AgentUsageParse.string(status["email"]),
            configs.compactMap(quota(fromLS:)))
    }

    /// Combines authoritative `retrieveUserQuotaSummary` metrics with 5-hour
    /// pool metrics from `GetUserStatus` when the summary omits a pool,
    /// preserving the canonical pool order.
    static func mergeSummaryMetrics(
        _ summary: [AgentUsageMetric],
        fallback: [AgentUsageMetric]
    ) -> [AgentUsageMetric] {
        guard !fallback.isEmpty else { return summary }
        var byID: [String: AgentUsageMetric] = [:]
        for metric in summary { byID[metric.id] = metric }
        for metric in fallback where byID[metric.id] == nil { byID[metric.id] = metric }
        return summaryBuckets.compactMap { byID[$0.pool.id] }
    }

    /// LS `GetCommandModelConfigs` fallback → model quotas only (no plan).
    static func commandModelConfigs(_ data: Data) -> [AntigravityModelQuota]? {
        guard let root = AgentUsageParse.jsonObject(data),
              let configs = root["clientModelConfigs"] as? [[String: Any]]
        else { return nil }
        return configs.compactMap(quota(fromLS:))
    }

    private static func quota(fromLS model: [String: Any]) -> AntigravityModelQuota? {
        guard let label = AgentUsageParse.string(model["label"]) else { return nil }
        let quota = model["quotaInfo"] as? [String: Any]
        let explicitFraction = AgentUsageParse.number(quota?["remainingFraction"])
            .flatMap { $0.isFinite ? $0 : nil }
        return AntigravityModelQuota(
            label: label,
            modelID: AgentUsageParse.string((model["modelOrAlias"] as? [String: Any])?["model"]),
            remainingFraction: explicitFraction ?? 0,
            resetTime: AgentUsageISO8601.date(fromAny: quota?["resetTime"]),
            hasExplicitFraction: explicitFraction != nil)
    }

    // MARK: - Pooling

    /// Collapse per-model quotas into the two 5-hour pool meters, keeping the
    /// worst fraction per pool and ordering the Gemini pool ("Session") first.
    /// The legacy endpoints only know the 5-hour windows.
    static func pooledMetrics(_ quotas: [AntigravityModelQuota]) -> [AgentUsageMetric] {
        var pooled: [Pool: (fraction: Double, resetTime: Date?)] = [:]
        for quota in quotas {
            let label = quota.label.trimmedCredentialValue
            guard !label.isEmpty else { continue }
            if let id = quota.modelID, modelBlacklist.contains(id) { continue }

            let pool: Pool = pool(for: label)
            if let existing = pooled[pool] {
                // Worst-case wins; ties keep the first seen.
                if quota.remainingFraction < existing.fraction {
                    pooled[pool] = (quota.remainingFraction, quota.resetTime)
                }
            } else {
                pooled[pool] = (quota.remainingFraction, quota.resetTime)
            }
        }
        return [Pool.session, .claude].compactMap { pool in
            guard let entry = pooled[pool] else { return nil }
            return metric(pool: pool, fraction: entry.fraction, resetTime: entry.resetTime)
        }
    }

    static func metric(pool: Pool, fraction: Double, resetTime: Date?) -> AgentUsageMetric {
        progressMetric(
            id: pool.id,
            title: pool.title,
            fraction: fraction,
            resetTime: resetTime,
            windowSeconds: pool.windowSeconds)
    }

    private static func progressMetric(
        id: String,
        title: String,
        fraction: Double,
        resetTime: Date?,
        windowSeconds: Int?
    ) -> AgentUsageMetric {
        let clamped = min(max(fraction, 0), 1)
        return AgentUsageMetric(
            id: id,
            title: title,
            section: .limits,
            value: .progress(
                // Whole percents keep a fresh window at 0 so "not started" reads
                // the same as the provider's own client.
                used: ((1 - clamped) * 100).rounded(),
                limit: 100,
                format: .percent,
                resetsAt: resetTime,
                windowSeconds: windowSeconds))
    }

    /// "Gemini 3 Pro (High)" → the Gemini pool; every other model shares the
    /// Claude pool since the 2026-05 quota merge.
    static func pool(for label: String) -> Pool {
        let normalized = label
            .replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
            .trimmedCredentialValue
        return normalized.lowercased().contains("gemini") ? .session : .claude
    }

    /// "Google AI Pro" → "Pro"; "Gemini Code Assist in Google One AI Pro" →
    /// "Pro"; anything else title-cased.
    static func formatPlan(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmedCredentialValue.nilIfEmpty else { return nil }
        if let range = trimmed.range(of: "Google AI "), range.lowerBound == trimmed.startIndex {
            return String(trimmed[range.upperBound...]).capitalized
        }
        for keyword in ["Ultra", "Pro", "Free"] where trimmed.lowercased().contains(keyword.lowercased()) {
            return keyword
        }
        return trimmed.capitalized
    }
}
