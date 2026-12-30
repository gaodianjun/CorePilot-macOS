import CorePilotShared
import AppKit
import SwiftUI

struct InsightsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingVerificationHelp = false
    @State private var showingBulkRecommendations = false
    @State private var showingRecommendationStatus = false
    @AppStorage("usagePageRefreshSeconds") private var pageRefreshSeconds = 60

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(
                "占用统计",
                subtitle: "按最近 15 分钟 CPU 均值排序；建议只在确认后应用。"
            ) {
                if model.isLoadingHistory { ProgressView().controlSize(.small) }
                Button("一键设置所有建议…") {
                    if model.bulkRecommendationSummary(for: model.usageRows).availableCount > 0 {
                        showingBulkRecommendations = true
                    } else {
                        showingRecommendationStatus = true
                    }
                }
                .disabled(model.isRuleOperationInProgress)
                .help(recommendationButtonHelp)
                Button {
                    Task { await model.loadUsageHistory() }
                } label: {
                    Label("刷新历史", systemImage: "arrow.clockwise")
                }
            }

            InfoCard {
                HStack(spacing: AppSpacing.row) {
                    Label("这里展示实测占用，不把 CPU 变化直接冒充电量节省", systemImage: "checkmark.shield")
                        .font(.callout.bold())
                    Spacer()
                    Button("如何验证节能效果") {
                        showingVerificationHelp = true
                    }
                    .buttonStyle(.link)
                    .popover(isPresented: $showingVerificationHelp, arrowEdge: .bottom) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: AppSpacing.row) {
                                Text("如何验证节能效果").font(.headline)
                                Text("先保持应用正常使用至少 15 分钟记录基线，再设置应用共享运行配额；随后使用相同时长和相近工作负载，对比 15 分钟均值、分钟峰值 P95 与曲线。")
                                Text("运行配额按应用的所有进程共享，但多线程会并行使用多个核心，因此不等同于活动监视器中的 CPU 硬上限。电池效果还需在相同亮度、供电状态和相近负载下，对比更长时间的放电率趋势。")
                            }
                            .font(.callout)
                            .padding(AppSpacing.card)
                        }
                        .frame(width: 400, height: 190)
                    }
                }
                Text("15 分钟均值、P95 和曲线来自受管应用。整机放电率还受屏幕、网络、GPU 和其他应用影响。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, AppSpacing.page)
            .padding(.bottom, AppSpacing.section)

            Divider()

            if let message = model.historyMessage {
                ContentUnavailableView("暂时无法读取历史", systemImage: "clock.badge.exclamationmark", description: Text(message))
            } else if model.usageRows.isEmpty {
                ContentUnavailableView("暂无占用历史", systemImage: "chart.xyaxis.line", description: Text("后台服务只统计已配置规则的应用；积累样本后再刷新。"))
            } else {
                VStack(spacing: 0) {
                    ListColumnHeader {
                        Text("应用")
                        Spacer()
                        Text("15 分钟均值").frame(width: 82, alignment: .trailing)
                        Text("分钟峰值 P95").frame(width: 82, alignment: .trailing)
                        Text("内存").frame(width: 82, alignment: .trailing)
                        Text("操作").frame(width: 108, alignment: .trailing)
                    }
                    List(model.usageRows) { row in
                        UsageInsightRow(row: row)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let retrievedAt = model.historyRetrievedAt {
                        Text("读取于 \(retrievedAt.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding()
                    }
                }
            }
        }
        .task { await model.loadUsageHistory() }
        .task(id: pageRefreshSeconds) {
            guard pageRefreshSeconds > 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pageRefreshSeconds))
                guard !Task.isCancelled, NSApplication.shared.isActive else { continue }
                await model.loadUsageHistory()
            }
        }
        .confirmationDialog(
            "一键设置所有建议",
            isPresented: $showingBulkRecommendations,
            titleVisibility: .visible
        ) {
            Button("仅为未配置应用创建规则") {
                Task { await model.adoptRecommendations(model.usageRows, mode: .newRulesOnly) }
            }
            Button("新增并更新已有规则（保留其他设置）") {
                Task { await model.adoptRecommendations(model.usageRows, mode: .updateExistingPreservingFields) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            let summary = model.bulkRecommendationSummary(for: model.usageRows)
            Text("可执行 \(summary.availableCount) 条：新增 \(summary.newRuleCount) 条、已有规则 \(summary.existingRuleCount) 条；已采用 \(summary.alreadyAdoptedCount) 条，其余 \(summary.skippedCount) 条不会参与。不会整条覆盖已有规则。")
        }
        .alert("当前没有可设置的建议", isPresented: $showingRecommendationStatus) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(recommendationStatusMessage)
        }
    }

    private var recommendationButtonHelp: String {
        model.bulkRecommendationSummary(for: model.usageRows).availableCount > 0
            ? "批量预览并应用当前有效建议"
            : "点击查看为什么当前没有可设置的建议"
    }

    private var recommendationStatusMessage: String {
        let summary = model.bulkRecommendationSummary(for: model.usageRows)
        if model.usageRows.isEmpty {
            return "当前没有占用历史。后台服务只统计已经添加规则的应用；请先让受管应用运行一段时间，再刷新历史。"
        }
        if summary.alreadyAdoptedCount > 0 && summary.skippedCount == 0 {
            return "当前 \(summary.alreadyAdoptedCount) 条有效建议都已经采用，无需重复设置。"
        }
        return "当前没有新的可执行建议：\(summary.alreadyAdoptedCount) 条已经采用，\(summary.skippedCount) 条因样本不足、前台重度使用、突发占用或线程异常而不会自动应用。"
    }
}

private struct UsageInsightRow: View {
    @EnvironmentObject private var model: AppModel
    let row: UsageRow
    @State private var showingAdoptionOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: AppSpacing.row) {
                Button {
                    model.togglePinned(bundleIdentifier: row.bundleIdentifier)
                } label: {
                    Image(systemName: row.isPinned ? "pin.fill" : "pin")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(row.isPinned ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.appName).fontWeight(.medium)
                    Text(row.bundleIdentifier).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                MetricValue(title: "15 分钟均值", value: String(format: "%.1f%%", row.stats.averageCPUPercent))
                MetricValue(title: "分钟峰值 P95", value: String(format: "%.1f%%", row.stats.p95CPUPercent))
                MetricValue(title: "内存", value: row.buckets.last.map { String(format: "%.0f MB", $0.averageMemoryMB) } ?? "—")
                adoptionControl
            }
            HStack(spacing: AppSpacing.section) {
                MiniHistoryChart(buckets: row.buckets)
                    .frame(width: 150, height: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.recommendation.title).font(.callout.weight(.medium))
                    Text(recommendationDetail).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(effectTitle).font(.callout.weight(.medium))
                    Text(effectDetail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 8)
        .confirmationDialog(
            adoptionTitle,
            isPresented: $showingAdoptionOptions,
            titleVisibility: .visible
        ) {
            if existingRule == nil {
                Button("创建建议规则") {
                    Task {
                        await model.adoptRecommendation(row, strategy: .replaceEntireRule)
                    }
                }
            } else {
                Button("仅应用建议项") {
                    Task {
                        await model.adoptRecommendation(row, strategy: .suggestedFieldsOnly)
                    }
                }
                Button("用建议替换整条规则", role: .destructive) {
                    Task {
                        await model.adoptRecommendation(row, strategy: .replaceEntireRule)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(adoptionMessage)
        }
    }

    @ViewBuilder
    private var adoptionControl: some View {
        if recommendationAlreadyAdopted {
            Label("已采用", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        } else if canAdopt {
            Button(existingRule == nil ? "采纳…" : "采纳并选择…") {
                showingAdoptionOptions = true
            }
            .disabled(model.isRuleOperationInProgress)
        }
    }

    private var existingRule: AppRule? {
        model.rules.first { $0.bundleIdentifier == row.bundleIdentifier }
    }

    private var recommendationAlreadyAdopted: Bool {
        guard let existingRule,
              let suggested = model.recommendedRule(
                for: row,
                strategy: .suggestedFieldsOnly
              ) else { return false }
        return existingRule == suggested
    }

    private var adoptionTitle: String {
        existingRule == nil ? "创建建议规则？" : "如何处理已有规则？"
    }

    private var adoptionMessage: String {
        guard existingRule != nil else {
            return "将为“\(row.appName)”创建：\(recommendationDetail)。创建后仍可在“自动规则”中调整。"
        }
        return "“仅应用建议项”会保留现有触发条件和其他设置；“用建议替换整条规则”会覆盖该应用的现有规则，不影响其他应用。"
    }

    private var canAdopt: Bool {
        switch row.recommendation {
        case .backgroundSaver, .cpuLimit: true
        default: false
        }
    }

    private var recommendationDetail: String {
        switch row.recommendation {
        case .insufficientData: "继续积累样本"
        case .frontmostHeavy: "前台占比较高，暂不限制"
        case .bursty: "峰值短促，避免误限"
        case .threadSpike(let maximum): "最大线程数 \(maximum)"
        case .backgroundSaver: "启用仅后台降速"
        case .cpuLimit(let percent): "CPU 上限 \(percent)%"
        }
    }

    private var effectTitle: String {
        guard let rule = model.rules.first(where: { $0.bundleIdentifier == row.bundleIdentifier }) else {
            return "未配置规则"
        }
        if rule.mode == .backgroundPause { return "后台暂停已配置" }
        if rule.cpuLimitPercent != nil { return "应用共享运行配额已配置" }
        return "降速规则已配置"
    }

    private var effectDetail: String {
        guard let rule = model.rules.first(where: { $0.bundleIdentifier == row.bundleIdentifier }) else {
            return "添加规则后继续观察"
        }
        if rule.mode == .backgroundPause {
            return "需结合后台时段曲线判断；前台会自动恢复"
        }
        if let limit = rule.cpuLimitPercent {
            return String(format: "应用汇总均值 %.1f%%；共享运行配额 %d%%", row.stats.averageCPUPercent, limit)
        }
        return "已降低优先级；尚无硬性 CPU 上限"
    }
}

private struct MetricValue: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(value).monospacedDigit()
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(width: 82, alignment: .trailing)
    }
}

private struct MiniHistoryChart: View {
    let buckets: [UsageBucket]

    var body: some View {
        GeometryReader { geometry in
            let values = Array(buckets.suffix(24)).map(\.averageCPUPercent)
            let maximum = max(values.max() ?? 1, 1)
            Path { path in
                for index in values.indices {
                    let x = values.count > 1
                        ? geometry.size.width * CGFloat(index) / CGFloat(values.count - 1)
                        : 0
                    let y = geometry.size.height * (1 - CGFloat(values[index] / maximum))
                    if index == values.startIndex { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(.blue, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
    }
}
