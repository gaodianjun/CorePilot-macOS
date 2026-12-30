import SwiftUI
import CorePilotShared

struct MainView: View {
    @EnvironmentObject private var model: AppModel
    @State private var section: SidebarSection = .installed

    var body: some View {
        NavigationSplitView {
            List(selection: $section) {
                Section("管理") {
                    Label("本机应用", systemImage: "square.grid.2x2.fill")
                        .tag(SidebarSection.installed)
                    Label("正在运行", systemImage: "square.stack.3d.up.fill")
                        .tag(SidebarSection.applications)
                    Label("核心监控", systemImage: "waveform.path.ecg.rectangle.fill")
                        .tag(SidebarSection.coreMonitor)
                    Label("自动规则", systemImage: "wand.and.stars")
                        .tag(SidebarSection.rules)
                    Label("占用统计", systemImage: "chart.xyaxis.line")
                        .tag(SidebarSection.insights)
                }
                Section("系统") {
                    Label("偏好设置", systemImage: "gearshape.fill")
                        .tag(SidebarSection.settings)
                    Label("使用说明", systemImage: "questionmark.circle.fill")
                        .tag(SidebarSection.help)
                }
            }
            .navigationTitle("芯控")
            .navigationSplitViewColumnWidth(min: 180, ideal: 210)
        } detail: {
            switch section {
            case .installed: InstalledApplicationsView()
            case .applications: ProcessManagementView()
            case .coreMonitor: CoreMonitorView()
            case .rules: RulesView()
            case .insights: InsightsView()
            case .settings: SettingsView()
            case .help: HelpView()
            }
        }
        .alert(
            model.operationIsError ? "操作未完成" : "操作成功",
            isPresented: Binding(
                get: { model.operationMessage != nil },
                set: { if !$0 { model.operationMessage = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { model.operationMessage = nil }
        } message: {
            Text(model.operationMessage ?? "")
        }
    }
}

private enum SidebarSection: Hashable {
    case installed, applications, coreMonitor, rules, insights, settings, help
}

struct ProcessManagementView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                PageHeader(
                    "正在运行",
                    subtitle: "右侧依次显示 CPU 占用率和内存；选择应用可查看详情。"
                ) {
                    if model.isRefreshing { ProgressView().controlSize(.small) }
                    Menu {
                        ForEach(ProcessSortField.allCases) { field in
                            Button {
                                model.processSortField = field
                            } label: {
                                if model.processSortField == field {
                                    Label(field.title, systemImage: "checkmark")
                                } else {
                                    Text(field.title)
                                }
                            }
                        }
                    } label: {
                        Label(model.processSortField.title, systemImage: "arrow.up.arrow.down")
                    }
                    Button {
                        model.processSortDirection = model.processSortDirection == .ascending
                            ? .descending
                            : .ascending
                    } label: {
                        Image(systemName: model.processSortDirection.symbol)
                    }
                    .help(model.processSortDirection.title)
                    Button { Task { await model.refresh() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("立即刷新")
                }

                ListColumnHeader {
                    Text("应用")
                    Spacer()
                    Text("CPU / 15 分钟均值").frame(width: 132, alignment: .trailing)
                    Text("内存").frame(width: 84, alignment: .trailing)
                }
                List(model.filteredProcesses, selection: $model.selectedPID) { process in
                    ProcessRow(
                        process: process,
                        averageCPUPercent: process.bundleIdentifier.flatMap {
                            model.usageReport?.windowStats[$0]?.averageCPUPercent
                        },
                        isPinned: process.bundleIdentifier.map(model.pinnedBundleIdentifiers.contains) ?? false,
                        recommendation: process.bundleIdentifier.flatMap {
                            model.usageReport?.windowStats[$0]
                        }.map(UsageInsightEngine.recommend)
                    )
                        .tag(process.pid)
                        .contextMenu {
                            if let bundleIdentifier = process.bundleIdentifier {
                                Button {
                                    model.togglePinned(bundleIdentifier: bundleIdentifier)
                                } label: {
                                    Label(
                                        model.pinnedBundleIdentifiers.contains(bundleIdentifier) ? "取消置顶" : "置顶",
                                        systemImage: model.pinnedBundleIdentifiers.contains(bundleIdentifier) ? "pin.slash" : "pin"
                                    )
                                }
                            }
                        }
                }
                .searchable(text: $model.searchText, prompt: "搜索应用、标识或 PID")
            }
            .frame(minWidth: 370, idealWidth: 430)
            .onHover { hovering in
                if hovering { model.freezeProcessOrderingBriefly() }
            }

            if let process = model.selectedProcess {
                ProcessDetailView(process: process)
                    .id(process.pid)
                    .frame(minWidth: 430)
            } else {
                ContentUnavailableView("请选择一个应用", systemImage: "cursorarrow.click.2")
                    .frame(minWidth: 430)
            }
        }
        .task { await model.loadUsageHistory() }
    }
}

private struct ProcessRow: View {
    let process: ManagedProcess
    let averageCPUPercent: Double?
    let isPinned: Bool
    let recommendation: UsageRecommendation?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: process.mode.symbol)
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if isPinned { Image(systemName: "pin.fill").foregroundStyle(.orange) }
                    Text(process.name).lineLimit(1)
                    if let recommendation, recommendation != .insufficientData {
                        Text("建议")
                            .font(.caption2.bold())
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.12), in: Capsule())
                    }
                }
                Text("PID \(process.pid) · 实际 NI \(process.niceValue)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                if let averageCPUPercent {
                    Text(averageCPUPercent, format: .number.precision(.fractionLength(1))) + Text("% CPU 均值")
                } else {
                    Text(process.cpuPercent, format: .number.precision(.fractionLength(1))) + Text("% CPU")
                }
                Text("\(Int(process.memoryMB)) MB 内存")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 132, alignment: .trailing)
        }
        .padding(.vertical, 4)
    }

    private var color: Color {
        switch process.mode {
        case .efficiency: .green
        case .backgroundPause: .orange
        case .automatic: .blue
        }
    }
}

private struct ProcessDetailView: View {
    @EnvironmentObject private var model: AppModel
    let process: ManagedProcess
    @State private var selectedMode: SchedulingMode

    init(process: ManagedProcess) {
        self.process = process
        _selectedMode = State(initialValue: process.mode)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.page) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(process.name).font(.title2.bold())
                    Text(process.bundleIdentifier ?? process.executablePath)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(process.executablePath)
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if let owner = ApplicationOwnership.bundlePath(forExecutable: process.executablePath) {
                        Label("所属应用：\(URL(fileURLWithPath: owner).deletingPathExtension().lastPathComponent)", systemImage: "app.connected.to.app.below.fill")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 12) {
                    MetricCard(title: "处理器", value: String(format: "%.1f%%", process.cpuPercent), symbol: "cpu")
                    MetricCard(title: "内存", value: "\(Int(process.memoryMB)) MB", symbol: "memorychip")
                    MetricCard(title: "实际优先级", value: "NI \(process.niceValue)", symbol: "gauge.with.dots.needle.50percent")
                }

                if VMwareProcessPolicy.isVirtualMachineExecutable(process.executablePath) {
                    Label("虚拟机持续高占用时，优先在 VMware Fusion 设置里减少 vCPU；外部限流会降低响应速度，但不会减少虚拟机配置的并行核心数。", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(14)
                        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                }

                VStack(alignment: .leading, spacing: 14) {
                    Text("处理器调度").font(.title3.bold())
                    if let rule = model.rules.first(where: { $0.bundleIdentifier == process.bundleIdentifier }) {
                        Label(rule.mode == .backgroundPause
                            ? "自动规则：退到后台暂停，回到前台自动恢复"
                            : (rule.restoreWhenFrontmost ? "自动规则：仅在后台降速，前台恢复正常" : "自动规则：始终降速运行（前台也生效）"), systemImage: "arrow.triangle.branch")
                            .font(.callout)
                        Text("\(model.backgroundRulesStatusTitle)。规则覆盖同一应用的已识别子进程；立即应用可能被自动规则重新覆盖。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("尚无自动规则。保存后可到“自动规则”调整运行方式、CPU 上限和生效条件。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("调度模式", selection: $selectedMode) {
                        ForEach(SchedulingMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.symbol).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Label(selectedMode.explanation, systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    HStack {
                        Button("立即应用") {
                            Task { await model.apply(selectedMode, toPID: process.pid) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isRuleOperationInProgress || immediateActionDisabled)
                        .help(immediateActionHelp)

                        Button("保存为自动规则") {
                            Task { await model.saveRule(for: process, mode: selectedMode) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.isRuleOperationInProgress)
                    }

                    if selectedMode == .backgroundPause {
                        Label("后台暂停依赖前后台状态自动恢复，请使用“保存为自动规则”。", systemImage: "arrow.triangle.branch")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if immediateEfficiencyRequiresHelper {
                        Label("立即降速需要先启用后台服务，以便之后安全恢复原始优先级。", systemImage: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(AppSpacing.card)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))

                Label("macOS 不开放任意应用硬绑定 P 核或 E 核的公共接口。芯控通过优先级和后台策略影响系统调度，实际运行核心由 macOS 决定。", systemImage: "exclamationmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .background(.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(AppSpacing.page)
        }
    }

    private var immediateEfficiencyRequiresHelper: Bool {
        selectedMode == .efficiency && !model.privilegedHelper.isEnabled
    }

    private var immediateActionDisabled: Bool {
        selectedMode == .backgroundPause || immediateEfficiencyRequiresHelper
    }

    private var immediateActionHelp: String {
        if selectedMode == .backgroundPause {
            return "后台暂停必须保存为自动规则，才能在回到前台时安全恢复。"
        }
        if immediateEfficiencyRequiresHelper {
            return "请先启用后台服务，再立即应用降速运行。"
        }
        return "立即对当前进程应用所选运行方式。"
    }
}

private struct MetricCard: View {
    let title: String
    let value: String
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value).font(.title3.bold()).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}
