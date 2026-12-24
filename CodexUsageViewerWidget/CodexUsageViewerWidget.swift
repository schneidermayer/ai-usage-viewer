import SwiftUI
import WidgetKit

struct CodexUsageViewerUsageEntry: TimelineEntry {
    let date: Date
    let snapshot: UsageSnapshot
    var creative: [MediaServiceAccount] = []
}

struct CodexUsageViewerUsageProvider: TimelineProvider {
    var includesCreative = false

    private func loadCreative() -> [MediaServiceAccount] {
        includesCreative ? SharedSnapshotStore.loadCreative() : []
    }

    func placeholder(in context: Context) -> CodexUsageViewerUsageEntry {
        CodexUsageViewerUsageEntry(date: .now, snapshot: .empty, creative: includesCreative ? MediaServiceAccount.defaults : [])
    }

    func getSnapshot(in context: Context, completion: @escaping (CodexUsageViewerUsageEntry) -> Void) {
        completion(CodexUsageViewerUsageEntry(date: .now, snapshot: SharedSnapshotStore.load(), creative: loadCreative()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodexUsageViewerUsageEntry>) -> Void) {
        let now = Date.now
        let snapshot = SharedSnapshotStore.load()
        let creative = loadCreative()
        let nextReload = now.addingTimeInterval(15 * 60)
        let entries = WeeklyWidgetTimeline.dates(snapshot: snapshot, creative: creative, now: now, reloadAt: nextReload)
            .map { CodexUsageViewerUsageEntry(date: $0, snapshot: snapshot, creative: creative) }
        completion(Timeline(entries: entries, policy: .after(nextReload)))
    }
}

@main
struct CodexUsageViewerWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodexUsageViewerSmallWidget()
        CodexUsageViewerUsageWidget()
        CodexUsageViewerDashboardWidget()
        CodexUsageViewerOverviewWidget()
    }
}

enum CodexUsageViewerWidgetSize {
    case small, large, dashboard, overview

    var name: String {
        switch self {
        case .small: return "Small"
        case .large: return "Large"
        case .dashboard: return "Dashboard"
        case .overview: return "Overview"
        }
    }
    var kind: String {
        switch self {
        case .small: return CodexUsageViewerConstants.smallWidgetKind
        case .large: return CodexUsageViewerConstants.widgetKind
        case .dashboard: return CodexUsageViewerConstants.dashboardWidgetKind
        case .overview: return CodexUsageViewerConstants.overviewWidgetKind
        }
    }
    // Large uses WidgetKit's wide systemMedium family.
    var family: WidgetFamily {
        switch self {
        case .small: return .systemSmall
        case .large: return .systemMedium
        case .dashboard: return .systemLarge
        case .overview: return .systemExtraLarge
        }
    }
    var summary: String {
        switch self {
        case .small, .large:
            return "Five-hour and weekly usage with reset countdowns for one to three Claude, Codex, or Gemini accounts, plus Claude Fable limits, credits, and earned resets."
        case .dashboard:
            return "Detailed account cards with five-hour and weekly usage, reset countdowns, Claude Fable limits, credits, and earned resets."
        case .overview:
            return "Everything in the main window: all account limits, resets, and credits, plus Higgsfield, Runway, Suno, and Mureka balances and billing dates."
        }
    }
}

struct CodexUsageViewerUsageWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(size: .large) }
}

struct CodexUsageViewerSmallWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(size: .small) }
}

struct CodexUsageViewerDashboardWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(size: .dashboard) }
}

struct CodexUsageViewerOverviewWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(size: .overview) }
}

@MainActor
private func usageConfiguration(size: CodexUsageViewerWidgetSize) -> some WidgetConfiguration {
    StaticConfiguration(kind: size.kind, provider: CodexUsageViewerUsageProvider(includesCreative: size == .overview)) { entry in
        Group {
            switch size {
            case .small, .large:
                CodexUsageViewerWidgetContent(snapshot: entry.snapshot, family: nil, referenceDate: entry.date)
            case .dashboard:
                CodexUsageViewerDashboardWidgetContent(snapshot: entry.snapshot, referenceDate: entry.date)
            case .overview:
                CodexUsageViewerOverviewWidgetContent(snapshot: entry.snapshot, creative: entry.creative, referenceDate: entry.date)
            }
        }
        .containerBackground(for: .widget) { Color.clear }
        .widgetURL(URL(string: "codexusageviewer://dashboard"))
    }
    .configurationDisplayName(size.name)
    .description(size.summary)
    .supportedFamilies([size.family])
    .contentMarginsDisabled()
}

#Preview("Small", as: .systemSmall) {
    CodexUsageViewerSmallWidget()
} timeline: {
    CodexUsageViewerUsageEntry(date: .now, snapshot: .preview)
}

#Preview("Large", as: .systemMedium) {
    CodexUsageViewerUsageWidget()
} timeline: {
    CodexUsageViewerUsageEntry(date: .now, snapshot: .preview)
    CodexUsageViewerUsageEntry(date: .now, snapshot: .empty)
}

#Preview("Dashboard", as: .systemLarge) {
    CodexUsageViewerDashboardWidget()
} timeline: {
    CodexUsageViewerUsageEntry(date: .now, snapshot: .preview)
    CodexUsageViewerUsageEntry(date: .now, snapshot: .empty)
}

#Preview("Overview", as: .systemExtraLarge) {
    CodexUsageViewerOverviewWidget()
} timeline: {
    CodexUsageViewerUsageEntry(date: .now, snapshot: .preview, creative: MediaServiceAccount.preview)
    CodexUsageViewerUsageEntry(date: .now, snapshot: .empty, creative: MediaServiceAccount.defaults)
}
