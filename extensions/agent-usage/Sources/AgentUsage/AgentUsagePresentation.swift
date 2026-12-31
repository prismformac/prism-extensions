import Foundation
import PrismExtensionKit

/// Agent Usage rows as protocol values. Pure, so the exact list, detail, and
/// widget content stay covered by tests without a window.
enum AgentUsagePresentation {
    // MARK: - List

    static func list(rows: [AgentUsageRow], showsRemaining: Bool) -> ExtensionList {
        ExtensionList(
            items: rows.map { item(for: $0, showsRemaining: showsRemaining) },
            searchPlaceholder: localized("Filter agents…"),
            emptyMessage: ExtensionListMessage(
                title: localized("No agents enabled"),
                message: localized("Turn your agents on in Settings → Extensions → Agent Usage to see their quotas here."),
                symbol: "gauge.with.needle"
            ),
            showsDetail: true
        )
    }

    static func item(for row: AgentUsageRow, showsRemaining: Bool) -> ExtensionListItem {
        var accessories = [ExtensionListAccessory]()
        // A failed refresh keeps the quota, so its status sits beside it.
        if let failure = row.failure {
            accessories.append(ExtensionListAccessory(
                text: failure.shortStatusText,
                tint: failure.isMissingCredentials ? nil : "orange",
                help: failure.message
            ))
        }
        if let metric = row.report?.primaryMetric, case let .progress(used, limit, _, resetsAt, _) = metric.value {
            accessories.append(ExtensionListAccessory(
                text: AgentUsageFormat.meterPercent(used: used, limit: limit, showsRemaining: showsRemaining),
                meter: meter(used: used, limit: limit, showsRemaining: showsRemaining, resetsAt: resetsAt)
            ))
        }
        var actions = [ExtensionAction(id: AgentUsage.ActionID.refresh, title: localized("Refresh"), symbol: "arrow.clockwise")]
        if let summary = summary(for: row) {
            actions.append(ExtensionAction(
                id: AgentUsage.ActionID.copySummary, title: localized("Copy Usage Summary"), symbol: "doc.on.doc",
                kind: .copy(text: summary), shortcut: ExtensionShortcut("cmd+shift+c")
            ))
        }
        return ExtensionListItem(
            id: row.id.rawValue,
            title: row.displayName,
            icon: row.icon.extensionIcon,
            accessories: accessories,
            keywords: [row.plan, row.id.rawValue].compactMap { $0 },
            detail: detail(for: row, showsRemaining: showsRemaining),
            actions: actions,
            isLoading: row.isRefreshing
        )
    }

    static func detail(for row: AgentUsageRow, showsRemaining: Bool) -> ExtensionDetail {
        let subtitle = [row.plan, row.accountLabel].compactMap { $0 }
        var sections = [ExtensionDetailSection]()
        if let report = row.report {
            if report.showsSectionHeaders {
                sections = report.groups.map { group in
                    ExtensionDetailSection(
                        title: group.section.title,
                        rows: group.metrics.map { self.row(for: $0, showsRemaining: showsRemaining) }
                    )
                }
            } else {
                sections = [ExtensionDetailSection(rows: report.metrics.map { self.row(for: $0, showsRemaining: showsRemaining) })]
            }
        }
        let empty = row.metrics.isEmpty && row.failure == nil
        return ExtensionDetail(
            title: row.displayName,
            subtitle: subtitle.isEmpty ? nil : subtitle.joined(separator: " · "),
            icon: row.icon.extensionIcon,
            updatedAt: row.fetchedAt,
            notice: row.failure.map { failure in
                ExtensionNotice(text: failure.message, symbol: failure.symbol, tone: .warning)
            },
            markdown: empty && !row.isRefreshing ? localized("No usage reported yet.") : nil,
            sections: sections
        )
    }

    static func row(for metric: AgentUsageMetric, showsRemaining: Bool) -> ExtensionMetadataRow {
        switch metric.value {
        case let .progress(used, limit, format, resetsAt, _):
            let text = format == .percent
                ? AgentUsageFormat.meterText(used: used, limit: limit, showsRemaining: showsRemaining)
                : AgentUsageFormat.progressText(used: used, limit: limit, format: format, showsRemaining: showsRemaining)
            return ExtensionMetadataRow(
                label: metric.title, value: text,
                meter: meter(used: used, limit: limit, showsRemaining: showsRemaining, resetsAt: resetsAt)
            )
        case let .text(text):
            return ExtensionMetadataRow(label: metric.title, value: text)
        case let .badge(text):
            return ExtensionMetadataRow(label: metric.title, value: text, style: .badge)
        case let .date(date):
            return ExtensionMetadataRow(label: metric.title, date: date)
        }
    }

    /// Fills with the quantity the text reports; the tone follows what is
    /// left, so "about to run dry" reads the same either way.
    static func meter(used: Double, limit: Double, showsRemaining: Bool, resetsAt: Date?) -> ExtensionMeter {
        ExtensionMeter(
            fraction: AgentUsageFormat.displayedFraction(used: used, limit: limit, showsRemaining: showsRemaining),
            tone: tone(remaining: AgentUsageFormat.remainingFraction(used: used, limit: limit)),
            resetsAt: resetsAt
        )
    }

    static func tone(remaining: Double) -> ExtensionTone {
        if remaining <= 0.1 { return .critical }
        if remaining <= 0.25 { return .warning }
        return .normal
    }

    /// The "Copy Usage Summary" text: absolute times, and a status line while
    /// the numbers are cached from before a failed refresh.
    static func summary(for row: AgentUsageRow) -> String? {
        guard let report = row.report else { return nil }
        var summary = report.summaryText
        if let failure = row.failure {
            let status = failure.shortStatusText
            summary = localized("Status: \(status) — last refresh failed; showing cached usage.") + "\n" + summary
        }
        return summary
    }

    // MARK: - Widgets

    /// Every enabled agent, in the user's order: each card shows as many as fit
    /// and pages through the rest, in the style the user chose for it.
    static func gauges(rows: [AgentUsageRow], showsRemaining: Bool) -> ExtensionGaugesCard {
        let snapshot = AgentUsageWidgetSnapshot.make(rows: rows, showsRemaining: showsRemaining)
        return ExtensionGaugesCard(
            items: snapshot.metrics.map { metric in
                ExtensionGaugesCard.Item(
                    id: metric.id,
                    title: metric.title,
                    // A failure keeps the last number beside its status. Without
                    // one, Prism counts down to the reset here.
                    subtitle: metric.statusText != nil && metric.fraction != nil
                        ? localized("Last \(metric.valueText)") : nil,
                    fraction: metric.fraction,
                    value: metric.displayText,
                    icon: metric.icon.extensionIcon,
                    tint: metric.fraction == nil ? "gray" : nil,
                    tone: metric.remainingFraction.map(tone(remaining:)),
                    resetsAt: metric.statusText == nil ? metric.resetsAt : nil,
                    isStale: metric.statusText != nil
                )
            },
            emptyState: ExtensionWidgetEmptyState(title: localized("No agents enabled"), subtitle: ""),
            actions: [ExtensionAction(
                id: AgentUsage.ActionID.open, title: localized("Open Agent Usage"),
                kind: .command(id: AgentUsage.CommandID.usage)
            )]
        )
    }
}

extension AgentUsageProviderIcon {
    /// Brand marks are SVGs in the extension's `icons/` folder, drawn as templates.
    var extensionIcon: ExtensionIcon {
        switch self {
        case let .asset(name): ExtensionIcon(symbol: "sparkle", tint: "gray", image: name)
        case let .symbol(symbol, tint): ExtensionIcon(symbol: symbol, tint: tint)
        }
    }
}
