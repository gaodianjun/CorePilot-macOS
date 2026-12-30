import AppKit
import CorePilotShared
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("showMenuBarItem") private var showMenuBarItem = true
    @AppStorage("menuMetricMemory") private var menuMetricMemory = true
    @AppStorage("menuMetricNetwork") private var menuMetricNetwork = false
    @AppStorage("menuMetricTemperature") private var menuMetricTemperature = false
    @AppStorage("menuMetricPower") private var menuMetricPower = false
    @AppStorage("menuMetricBattery") private var menuMetricBattery = false
    @AppStorage("usagePageRefreshSeconds") private var usagePageRefreshSeconds = 60
    @State private var showDisableConfirmation = false
    @State private var importPreview: AppModel.ImportPreview?
    @State private var showImportConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(
                "偏好设置",
                subtitle: "管理后台服务、资源采样、全局策略和本地规则数据。"
            )
            Divider()
            Form {
            Section("启动与驻留") {
                Toggle("在菜单栏显示芯控", isOn: $showMenuBarItem)
                Toggle(
                    "登录时自动启动",
                    isOn: Binding(
                        get: { model.launchAtLogin.isEnabled },
                        set: { model.launchAtLogin.setEnabled($0) }
                    )
                )
                if let error = model.launchAtLogin.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Text("后台规则服务会随系统自动运行；“登录时自动启动”只控制管理界面是否自动打开。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("后台生效") {
                LabeledContent("后台规则服务", value: model.privilegedHelper.statusTitle)
                LabeledContent("当前规则", value: model.backgroundRulesStatusTitle)
                HStack {
                    Button(model.privilegedHelper.actionTitle) {
                        Task { await model.installOrUpdateBackgroundService() }
                    }
                    .disabled(model.privilegedHelper.isInstalling || model.isRuleOperationInProgress)
                    if LegacyHelperInstaller.hasInstalledArtifacts {
                        Button("停止并移除", role: .destructive) {
                            showDisableConfirmation = true
                        }
                        .disabled(model.privilegedHelper.isInstalling || model.isRuleOperationInProgress)
                    }
                }
                if let error = model.privilegedHelper.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Text("停止后台服务会先恢复系统默认调度；当前规则和保存的配置方案不会删除。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("资源占用") {
                LabeledContent("管理界面刷新", value: "前台 5 秒 / 后台 20 秒")
                LabeledContent("规则检查", value: "每 5 秒（仅有规则时）")
                LabeledContent("占用统计采样") {
                    Picker("", selection: $model.globalSettings.historySampleIntervalSeconds) {
                        Text("5 秒（精细）").tag(5)
                        Text("15 秒（均衡）").tag(15)
                        Text("30 秒（低开销）").tag(30)
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                LabeledContent("历史落盘") {
                    Picker("", selection: $model.globalSettings.historyPersistIntervalSeconds) {
                        Text("1 分钟").tag(60)
                        Text("5 分钟（推荐）").tag(300)
                        Text("15 分钟").tag(900)
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                LabeledContent("统计页面刷新") {
                    Picker("", selection: $usagePageRefreshSeconds) {
                        Text("30 秒").tag(30)
                        Text("60 秒（推荐）").tag(60)
                        Text("2 分钟").tag(120)
                        Text("仅手动").tag(0)
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                Text("未打开核心监控时不会运行 powermetrics；没有规则或待恢复项时，后台服务只轻量核对少量受管 PID。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("菜单栏可见指标") {
                Toggle("内存占用", isOn: $menuMetricMemory)
                Toggle("实时网速", isOn: $menuMetricNetwork)
                Toggle("芯片温度", isOn: $menuMetricTemperature)
                Toggle("CPU 功率", isOn: $menuMetricPower)
                Toggle("电池放电率", isOn: $menuMetricBattery)
                Text("内存和网速由管理界面轻量采样；温度、功率和放电率仅在开启后每 30 秒通过后台服务采样。所有指标关闭时停止采样。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("全局节能策略") {
                Text("仅影响已经添加自动规则的应用，不会管理其他应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("系统温度过高时进一步降低受管应用占用", isOn: $model.globalSettings.thermalLinkageEnabled)
                Toggle("锁屏或屏幕睡眠时将受管应用收紧至 15% 或更低", isOn: $model.globalSettings.idleDeepLimitEnabled)
                LabeledContent("高负载阈值") {
                    Stepper("\(model.globalSettings.highLoadCPUPercentThreshold)%", value: $model.globalSettings.highLoadCPUPercentThreshold, in: BackgroundGlobalSettings.highLoadCPUPercentRange)
                }
                LabeledContent("持续时间") {
                    Stepper("\(model.globalSettings.highLoadDurationSeconds) 秒", value: $model.globalSettings.highLoadDurationSeconds, in: BackgroundGlobalSettings.highLoadDurationSecondsRange, step: 5)
                }
                Text("高负载阈值和持续时间仅供“系统高负载时生效”的应用规则使用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("保存全局节能设置") {
                    Task { await model.saveGlobalSettings() }
                }
                .disabled(!model.privilegedHelper.isEnabled)
            }
            Section("规则与配置方案") {
                HStack(spacing: 12) {
                    Button("导出") {
                        exportToFile()
                    }
                    .disabled(model.isRuleOperationInProgress)
                    Button("导入") {
                        importFromFile()
                    }
                    .disabled(model.isRuleOperationInProgress)
                }
                Text("数据仅保存在本机，不会上传到任何服务器。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
                Section {
                Text("关闭菜单栏图标后，仍可从主窗口的偏好设置中重新开启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.launchAtLogin.refresh()
            Task {
                await model.refreshBackgroundServiceStatus()
                await model.refreshGlobalSettings()
            }
        }
        .confirmationDialog(
            "停止后台规则服务？",
            isPresented: $showDisableConfirmation,
            titleVisibility: .visible
        ) {
            Button("停止并移除后台服务", role: .destructive) {
                Task { await model.disableBackgroundService() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("正在运行的受管应用将恢复系统自动；规则与配置方案会保留。")
        }
        .alert(
            "导入预览",
            isPresented: $showImportConfirmation
        ) {
            if let preview = importPreview {
                VStack(alignment: .leading, spacing: 6) {
                    Text("规则数量：\(preview.totalImportedRuleCount) 条")
                    Text("配置方案：\(preview.totalImportedProfileCount) 个")
                    if preview.overwrittenRuleCount > 0 {
                        Text("将覆盖 \(preview.overwrittenRuleCount) 条现有规则")
                            .foregroundStyle(.orange)
                    }
                    if preview.isLegacyFormat {
                        Text("检测到旧格式，已自动迁移。")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: 260)
                .padding(.vertical, 4)
            }
            Button("确认导入") {
                guard let preview = importPreview else { return }
                Task { await model.commitImport(preview) }
                importPreview = nil
            }
            Button("取消", role: .cancel) {
                importPreview = nil
            }
        } message: {
            Text("导入将替换当前所有规则和配置方案，确认后无法撤销。")
        }
    }

    private func exportToFile() {
        let panel = NSSavePanel()
        panel.title = "导出规则与配置方案"
        panel.nameFieldStringValue = "CorePilot 规则导出.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let data = model.exportRulesAndProfiles()
        do {
            try data.write(to: url, options: .atomic)
            model.operationMessage = "已导出到 \(url.lastPathComponent)"
            model.operationIsError = false
        } catch {
            model.operationMessage = "导出失败：\(error.localizedDescription)"
            model.operationIsError = true
        }
    }

    private func importFromFile() {
        let panel = NSOpenPanel()
        panel.title = "导入规则与配置方案"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let preview = try model.prepareImport(from: data)
            importPreview = preview
            showImportConfirmation = true
        } catch {
            model.operationMessage = "导入失败：\(error.localizedDescription)"
            model.operationIsError = true
        }
    }
}

struct RulesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var profileName = ""
    @State private var showRestoreConfirmation = false
    @State private var ruleSearchText = ""

    private var filteredRules: [AppRule] {
        return model.rules.filter {
            SearchMatcher.matches(
                query: ruleSearchText,
                candidates: [$0.appName, $0.bundleIdentifier]
            )
        }
    }

    private var filteredProfiles: [RuleProfile] {
        return model.profiles.filter { profile in
            SearchMatcher.matches(query: ruleSearchText, candidates: [profile.name])
                || profile.rules.contains {
                    SearchMatcher.matches(
                        query: ruleSearchText,
                        candidates: [$0.appName, $0.bundleIdentifier]
                    )
                }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: AppSpacing.row) {
                PageHeader(
                    "自动规则",
                    subtitle: "选择运行档位和生效条件；退出芯控后仍由后台服务执行。"
                ) {
                    ServiceStatusBadge(status: model.backgroundServiceStatus)
                }
                .padding(.horizontal, -AppSpacing.page)
                .padding(.vertical, -AppSpacing.row)

                InfoCard {
                    Text("三个档位").font(.callout.bold())
                    Text("仅后台降速：前台正常、后台降低优先级；始终降速：前后台都降低优先级；后台暂停：后台完全停止、回到前台自动恢复。")
                        .font(.caption)
                    Text("生效条件").font(.callout.bold())
                    Text("始终生效：满足所选档位条件就执行。系统高负载时生效：整机总 CPU 达到或超过 \(model.globalSettings.highLoadCPUPercentThreshold)% 并持续 \(model.globalSettings.highLoadDurationSeconds) 秒后执行，负载回落后解除。")
                        .font(.caption)
                    Text("旧规则只更新显示名称，不改变原有行为。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(AppSpacing.page)

            List {
                Section("当前规则（\(filteredRules.count)/\(model.rules.count)）") {
                    if model.rules.isEmpty {
                        Text("还没有规则，可在“本机应用”中选择应用并设置运行方式。")
                            .foregroundStyle(.secondary)
                    } else if filteredRules.isEmpty {
                        ContentUnavailableView.search(text: ruleSearchText)
                    } else {
                    ForEach(filteredRules) { rule in
                        HStack(alignment: .top, spacing: 10) {
                            RuleEditorRow(
                                rule: rule,
                                usageStats: model.usageStats(for: rule.bundleIdentifier),
                                sampledMinuteCount: model.sampledMinuteCount(for: rule.bundleIdentifier)
                            )
                            Button(role: .destructive) {
                                Task { await model.removeRule(rule) }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("删除规则")
                            .disabled(model.isRuleOperationInProgress)
                        }
                    }
                    }
                }
                HStack {
                    TextField("配置名称，例如：省电办公", text: $profileName)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                    Button("保存当前配置") {
                        model.saveCurrentProfile(named: profileName)
                        if !profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            profileName = ""
                        }
                    }
                    .disabled(model.isRuleOperationInProgress)
                    Button("一键恢复系统默认", role: .destructive) {
                        showRestoreConfirmation = true
                    }
                    .disabled(model.isRuleOperationInProgress)
                }
                .padding(.vertical, 4)
                Section("已保存配置（\(filteredProfiles.count)/\(model.profiles.count)）") {
                    if model.profiles.isEmpty {
                        Text("保存当前配置后，可在这里一键加载。")
                            .foregroundStyle(.secondary)
                    } else if filteredProfiles.isEmpty {
                        ContentUnavailableView.search(text: ruleSearchText)
                    } else {
                        ForEach(filteredProfiles) { profile in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(profile.name).fontWeight(.medium)
                                    Text("\(profile.rules.count) 条规则 · \(profile.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("加载") {
                                    Task { await model.loadProfile(profile) }
                                }
                                .disabled(model.isRuleOperationInProgress)
                                Button(role: .destructive) {
                                    model.deleteProfile(profile)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            .searchable(text: $ruleSearchText, prompt: "搜索规则、应用标识或配置名称")
        }
        .task { await model.loadUsageHistory() }
        .confirmationDialog(
            "恢复系统默认调度？",
            isPresented: $showRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除当前规则并恢复默认", role: .destructive) {
                Task { await model.restoreSystemDefaults() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前自动规则会清空，运行中的相关应用恢复为系统自动；已保存配置不会删除。")
        }
    }
}

private struct RuleEditorRow: View {
    @EnvironmentObject private var model: AppModel
    let rule: AppRule
    let usageStats: UsageWindowStats?
    let sampledMinuteCount: Int
    @State private var draft: AppRule
    @State private var limitEnabled: Bool
    @State private var behavior: RuleBehavior

    init(rule: AppRule, usageStats: UsageWindowStats?, sampledMinuteCount: Int) {
        self.rule = rule
        self.usageStats = usageStats
        self.sampledMinuteCount = sampledMinuteCount
        _draft = State(initialValue: rule)
        _limitEnabled = State(initialValue: rule.cpuLimitPercent != nil)
        _behavior = State(initialValue: RuleBehavior(rule: rule))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.row) {
            HStack(spacing: 12) {
                Image(systemName: draft.mode.symbol).frame(width: 28)
                VStack(alignment: .leading) {
                    Text(draft.appName)
                    Text(draft.bundleIdentifier).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("档位", selection: $behavior) {
                    ForEach(RuleBehavior.allCases) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                }
                .frame(width: 145)
                Picker("生效条件", selection: $draft.triggerMode) {
                    ForEach(RuleTriggerMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .frame(width: 215)
                Button("保存") { Task { await model.updateRule(draft) } }
                    .disabled(model.isRuleOperationInProgress || draft == rule)
            }
            HStack(spacing: AppSpacing.row) {
                if behavior != .backgroundPause {
                    Toggle("设置应用共享运行配额", isOn: $limitEnabled)
                        .onChange(of: limitEnabled) { _, enabled in
                            draft.cpuLimitPercent = enabled ? (draft.cpuLimitPercent ?? suggestedLimit ?? 40) : nil
                        }
                    if limitEnabled {
                        TextField(
                            "CPU 上限",
                            value: Binding(
                                get: { draft.cpuLimitPercent ?? 40 },
                                set: { draft.cpuLimitPercent = BackgroundRule.clampedCPULimit($0) }
                            ),
                            format: .number
                        )
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 58)
                        Stepper(
                            "%",
                            value: Binding(
                                get: { draft.cpuLimitPercent ?? 40 },
                                set: { draft.cpuLimitPercent = BackgroundRule.clampedCPULimit($0) }
                            ),
                            in: BackgroundRule.cpuLimitRange,
                            step: 1
                        )
                        .fixedSize()
                        Text("可输入 1–70 的整数；瞬时值可能高于目标").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if behavior == .backgroundPause {
                    Label("后台时完全停止运行，可能断开网络或中断下载、同步等任务", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let limit = draft.cpuLimitPercent, limit < 5 {
                    Label("1–4% 属于极强限流，应用可能响应很慢、超时或断开连接", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .font(.callout)
            if behavior != .backgroundPause, limitEnabled {
                limitGuidance
            }
        }
        .padding(.vertical, 8)
        .onChange(of: behavior) { _, newBehavior in
            draft = newBehavior.applying(to: draft)
        }
        .onChange(of: rule) { _, newRule in
            draft = newRule
            limitEnabled = newRule.cpuLimitPercent != nil
            behavior = RuleBehavior(rule: newRule)
        }
    }

    @ViewBuilder
    private var limitGuidance: some View {
        if let stats = usageStats, stats.sampleCount >= UsageInsightEngine.minimumSampleCount {
            let suggestion = UsageInsightEngine.suggestedCPULimit(
                averageCPUPercent: stats.averageCPUPercent
            )
            HStack(spacing: 10) {
                Text(
                    String(
                        format: "最近 %d 分钟：应用汇总 CPU 均值 %.1f%%，分钟峰值 P95 %.1f%%；建议共享运行配额 %d%%。",
                        sampledMinuteCount,
                        stats.averageCPUPercent,
                        stats.p95CPUPercent,
                        suggestion
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(draft.cpuLimitPercent == suggestion ? "已自动填入建议值，保存后生效" : "可按建议值重新调整")
                    .font(.caption)
                    .foregroundStyle(.blue)
                if let limit = draft.cpuLimitPercent, Double(limit) >= stats.averageCPUPercent {
                    Text("当前上限不低于近期应用汇总均值，限制可能很少触发。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Text("配额由同一应用的所有进程共享；多线程仍可并行使用多个核心，因此不等同于活动监视器中的 CPU 硬上限。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else {
            Text("暂无足够的最近 15 分钟样本；先让应用按平常方式运行一段时间，再回来参考建议。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var suggestedLimit: Int? {
        guard let usageStats,
              usageStats.sampleCount >= UsageInsightEngine.minimumSampleCount,
              case .cpuLimit(let percent) = UsageInsightEngine.recommend(stats: usageStats) else {
            return nil
        }
        return percent
    }
}

struct HelpView: View {
    var body: some View {
        VStack(spacing: 0) {
            PageHeader("使用说明", subtitle: "按四步完成应用管理，复杂概念集中在本页说明。")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HelpItem(number: "1", title: "选择应用", detail: "在“正在运行”列表中选择需要管理的应用程序。")
                    HelpItem(number: "2", title: "选择运行方式", detail: "仅后台降速在前台保持正常；始终降速在前后台都降低优先级；后台暂停会在后台完全停止，回到前台自动恢复。")
                    HelpItem(number: "3", title: "选择生效条件", detail: "始终生效会在档位条件满足时执行；系统高负载时生效会等整机总 CPU 达到阈值并持续指定时间后执行。")
                    HelpItem(number: "4", title: "后台自动执行", detail: "启用后台服务后，即使退出芯控界面或重新开机，规则也会继续生效。")
                    Divider()
                    Text("关于处理器核心").font(.title3.bold())
                    Text("Apple Silicon 的核心分配由 macOS 调度器动态决定。芯控使用 Apple 提供的进程优先级和后台策略来表达性能或能效倾向，无法将第三方应用永久锁定到某一颗物理核心。")
                        .foregroundStyle(.secondary)
                }
                .padding(AppSpacing.page)
                .frame(maxWidth: 760, alignment: .leading)
            }
        }
    }
}

private struct HelpItem: View {
    let number: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(number).font(.headline).foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.blue, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }
}

struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage("menuMetricMemory") private var menuMetricMemory = true
    @AppStorage("menuMetricNetwork") private var menuMetricNetwork = false
    @AppStorage("menuMetricTemperature") private var menuMetricTemperature = false
    @AppStorage("menuMetricPower") private var menuMetricPower = false
    @AppStorage("menuMetricBattery") private var menuMetricBattery = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("芯控", systemImage: "cpu").font(.headline)
                Spacer()
                Text("\(model.processes.count) 个进程")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            if menuMetricMemory || menuMetricNetwork || menuMetricTemperature || menuMetricPower || menuMetricBattery {
                HStack(spacing: 14) {
                    if menuMetricMemory {
                        menuMetric(
                            "内存",
                            value: model.menuBarMetrics.memoryPercent.map {
                                String(format: "%.0f%%", $0)
                            } ?? "—",
                            symbol: "memorychip"
                        )
                    }
                    if menuMetricNetwork {
                        menuMetric("网速", value: model.menuBarMetrics.networkBytesPerSecond.map(formatRate) ?? "—", symbol: "arrow.up.arrow.down")
                    }
                    if menuMetricTemperature {
                        menuMetric(
                            "温度",
                            value: model.menuBarMetrics.temperatureCelsius.map {
                                String(format: "%.0f℃", $0)
                            } ?? "—",
                            symbol: "thermometer.medium"
                        )
                    }
                    if menuMetricPower {
                        menuMetric(
                            "功率",
                            value: model.menuBarMetrics.cpuPowerMilliwatts.map {
                                String(format: "%.2f W", $0 / 1000)
                            } ?? "—",
                            symbol: "bolt.fill"
                        )
                    }
                    if menuMetricBattery {
                        menuMetric(
                            "放电",
                            value: model.menuBarMetrics.batteryDischargeWatts.map {
                                String(format: "%.2f W", $0)
                            } ?? "—",
                            symbol: "battery.50percent"
                        )
                    }
                }
                Divider()
            }

            Text("处理器占用较高").font(.caption).foregroundStyle(.secondary)
            ForEach(model.processes.prefix(5)) { process in
                HStack {
                    Image(systemName: process.mode.symbol).frame(width: 18)
                    Text(process.name).lineLimit(1)
                    Spacer()
                    Text(String(format: "%.1f%%", process.cpuPercent)).monospacedDigit()
                }
                .font(.callout)
            }

            Divider()

            HStack {
                Button("打开管理窗口") {
                    openWindow(id: "main")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("退出") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 330)
        .task(id: "\(menuMetricMemory)-\(menuMetricNetwork)-\(menuMetricTemperature)-\(menuMetricPower)-\(menuMetricBattery)") {
            guard menuMetricMemory || menuMetricNetwork || menuMetricTemperature || menuMetricPower || menuMetricBattery else {
                return
            }
            while !Task.isCancelled {
                await model.refreshMenuBarMetrics(
                    memory: menuMetricMemory,
                    network: menuMetricNetwork,
                    temperature: menuMetricTemperature,
                    power: menuMetricPower,
                    battery: menuMetricBattery
                )
                try? await Task.sleep(for: .seconds(menuMetricNetwork ? 5 : 30))
            }
        }
    }

    private func menuMetric(_ title: String, value: String, symbol: String) -> some View {
        VStack(spacing: 3) {
            Label(title, systemImage: symbol).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.bold()).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }

    private func formatRate(_ bytes: Double) -> String {
        if bytes >= 1_048_576 { return String(format: "%.1f MB/s", bytes / 1_048_576) }
        return String(format: "%.0f KB/s", bytes / 1024)
    }
}
