import AppKit
import CorePilotShared
import Foundation

enum BackgroundServiceStatus: Equatable {
    case synced
    case syncedWithoutRules
    case pendingSync
    case requiresUpdate
    case disabled

    var title: String {
        switch self {
        case .synced: "规则已同步，后台服务运行中"
        case .syncedWithoutRules: "后台服务运行中（无当前规则）"
        case .pendingSync: "服务运行中，规则待同步"
        case .requiresUpdate: "规则已保存，后台服务需要更新"
        case .disabled: "规则已保存，后台服务未启用"
        }
    }

    var symbol: String {
        switch self {
        case .synced, .syncedWithoutRules: "checkmark.circle.fill"
        case .pendingSync: "arrow.triangle.2.circlepath.circle.fill"
        case .requiresUpdate: "exclamationmark.triangle.fill"
        case .disabled: "pause.circle"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var processes: [ManagedProcess] = []
    @Published var selectedPID: Int32?
    @Published var searchText = ""
    @Published var isRefreshing = false
    @Published var operationMessage: String?
    @Published var operationIsError = false
    @Published var rules: [AppRule] = []
    @Published var profiles: [RuleProfile] = []
    @Published var installedApplications: [InstalledApplication] = []
    @Published var selectedApplicationIDs: Set<String> = []
    @Published var isLoadingApplications = false
    @Published var coreSamples: [Int32: CoreUsageSample] = [:]
    @Published var isSamplingCores = false
    @Published var coreMonitorMessage: String?
    @Published var selectedCorePID: Int32?
    @Published private(set) var usageReport: UsageReport?
    @Published private(set) var historyRetrievedAt: Date?
    @Published private(set) var historyMessage: String?
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var pinnedBundleIdentifiers: Set<String> = []
    @Published private(set) var menuBarMetrics = MenuBarMetrics()
    @Published var globalSettings = BackgroundGlobalSettings()
    @Published private(set) var areRulesSynced = false
    @Published private(set) var isRuleOperationInProgress = false
    @Published var processSortField: ProcessSortField = .averageCPU {
        didSet { rebuildProcessOrder() }
    }
    @Published var processSortDirection: SortDirection = .descending {
        didSet { rebuildProcessOrder() }
    }

    let launchAtLogin = LaunchAtLoginManager()
    let privilegedHelper = PrivilegedHelperManager()
    private var refreshTask: Task<Void, Never>?
    private let rulesKey = "appRules"
    private let profilesKey = "ruleProfiles"
    private let pinnedApplicationsKey = "pinnedApplications"
    private var processOrder: [Int32] = []
    private var processOrderingFrozenUntil = Date.distantPast
    private var lastNetworkSample: (bytes: UInt64, date: Date)?
    private var lastSensorSampleDate = Date.distantPast
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        loadRules()
        loadProfiles()
        loadPinnedApplications()
        startIdleObservation()
        startRefreshing()
        Task { await loadInstalledApplications() }
        Task { [weak self] in
            for delay in [1, 2, 4] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                guard self.beginRuleOperation(reportBusy: false) else { continue }
                await self.privilegedHelper.verify()
                if self.privilegedHelper.isEnabled {
                    do {
                        try await self.syncRulesToHelper()
                        self.endRuleOperation()
                        return
                    } catch {
                        self.areRulesSynced = false
                        self.coreMonitorMessage = "后台规则同步失败：\(error.localizedDescription)"
                    }
                } else {
                    self.areRulesSynced = false
                }
                let shouldRetry = LegacyHelperInstaller.isInstalled
                self.endRuleOperation()
                if !shouldRetry { return }
            }
        }
    }

    deinit {
        refreshTask?.cancel()
        workspaceObservers.forEach(NotificationCenter.default.removeObserver)
    }

    var filteredProcesses: [ManagedProcess] {
        let ordered = sortedProcesses
        guard !searchText.isEmpty else { return ordered }
        return ordered.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.bundleIdentifier?.localizedCaseInsensitiveContains(searchText) == true ||
            String($0.pid).contains(searchText)
        }
    }

    var usageRows: [UsageRow] {
        guard let report = usageReport else { return [] }
        let names = Dictionary(uniqueKeysWithValues: rules.map { ($0.bundleIdentifier, $0.appName) })
        return report.windowStats.map { bundleIdentifier, stats in
            UsageRow(
                bundleIdentifier: bundleIdentifier,
                appName: names[bundleIdentifier]
                    ?? installedApplications.first { $0.bundleIdentifier == bundleIdentifier }?.name
                    ?? bundleIdentifier,
                stats: stats,
                recommendation: UsageInsightEngine.recommend(stats: stats),
                buckets: report.buckets.filter { $0.bundleIdentifier == bundleIdentifier },
                isPinned: pinnedBundleIdentifiers.contains(bundleIdentifier)
            )
        }.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            if $0.stats.averageCPUPercent != $1.stats.averageCPUPercent {
                return $0.stats.averageCPUPercent > $1.stats.averageCPUPercent
            }
            return $0.appName.localizedCompare($1.appName) == .orderedAscending
        }
    }

    func usageStats(for bundleIdentifier: String) -> UsageWindowStats? {
        usageReport?.windowStats[bundleIdentifier]
    }

    func sampledMinuteCount(for bundleIdentifier: String) -> Int {
        Set(
            usageReport?.buckets
                .filter { $0.bundleIdentifier == bundleIdentifier }
                .suffix(15)
                .map(\.minuteTimestampSeconds) ?? []
        ).count
    }

    var selectedProcess: ManagedProcess? {
        processes.first { $0.pid == selectedPID }
    }

    var backgroundRulesStatusTitle: String {
        backgroundServiceStatus.title
    }

    var backgroundServiceStatus: BackgroundServiceStatus {
        if privilegedHelper.isEnabled && areRulesSynced {
            return rules.isEmpty ? .syncedWithoutRules : .synced
        }
        if privilegedHelper.isEnabled { return .pendingSync }
        if privilegedHelper.requiresUpdate { return .requiresUpdate }
        return .disabled
    }

    var filteredInstalledApplications: [InstalledApplication] {
        guard !searchText.isEmpty else { return installedApplications }
        return installedApplications.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.bundleIdentifier.localizedCaseInsensitiveContains(searchText)
        }
    }

    func startRefreshing() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let interval = NSApplication.shared.isActive ? 5 : 20
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        let fresh = await ProcessService.loadProcesses()
        processes = fresh
        updateProcessOrder(with: fresh)
        mergeRunningStateIntoInstalledApplications()
        if selectedPID == nil || !fresh.contains(where: { $0.pid == selectedPID }) {
            selectedPID = fresh.first?.pid
        }
        isRefreshing = false
    }

    func freezeProcessOrderingBriefly() {
        processOrderingFrozenUntil = Date().addingTimeInterval(3)
    }

    func togglePinned(bundleIdentifier: String) {
        if pinnedBundleIdentifiers.contains(bundleIdentifier) {
            pinnedBundleIdentifiers.remove(bundleIdentifier)
        } else {
            pinnedBundleIdentifiers.insert(bundleIdentifier)
        }
        UserDefaults.standard.set(Array(pinnedBundleIdentifiers).sorted(), forKey: pinnedApplicationsKey)
        processOrder = []
        updateProcessOrder(with: processes)
    }

    func loadUsageHistory() async {
        guard !isLoadingHistory else { return }
        isLoadingHistory = true
        historyMessage = nil
        do {
            let payload = try await CoreMonitorService.fetchHistory()
            usageReport = payload.report
            historyRetrievedAt = payload.retrievedAt
            rebuildProcessOrder()
        } catch {
            historyMessage = privilegedHelper.requiresUpdate
                ? "当前后台服务不支持历史读取，请先到偏好设置更新后台服务。"
                : "历史读取失败：\(error.localizedDescription)"
        }
        isLoadingHistory = false
    }

    func refreshMenuBarMetrics(
        memory: Bool,
        network: Bool,
        temperature: Bool,
        power: Bool,
        battery: Bool
    ) async {
        var updated = menuBarMetrics
        updated.memoryPercent = memory ? SystemMetricService.memoryUsedPercent() : nil
        if network, let bytes = SystemMetricService.networkBytes() {
            let now = Date()
            if let previous = lastNetworkSample {
                let interval = now.timeIntervalSince(previous.date)
                if interval > 0, bytes >= previous.bytes {
                    updated.networkBytesPerSecond = Double(bytes - previous.bytes) / interval
                }
            }
            lastNetworkSample = (bytes, now)
        } else {
            updated.networkBytesPerSecond = nil
            lastNetworkSample = nil
        }
        updated.batteryDischargeWatts = battery ? SystemMetricService.batteryDischargeWatts() : nil
        let needsSensors = temperature || power
        if needsSensors, Date().timeIntervalSince(lastSensorSampleDate) >= 30 {
            do {
                let sensors = try await CoreMonitorService.sampleSensors(
                    SensorSamplingRequest(
                        temperature: temperature,
                        power: power
                    )
                )
                updated.temperatureCelsius = temperature ? sensors.dieTemperatureCelsius : nil
                updated.cpuPowerMilliwatts = power ? sensors.cpuPowerMilliwatts : nil
                lastSensorSampleDate = Date()
            } catch {
                updated.temperatureCelsius = nil
                updated.cpuPowerMilliwatts = nil
            }
        } else if !needsSensors {
            updated.temperatureCelsius = nil
            updated.cpuPowerMilliwatts = nil
        }
        menuBarMetrics = updated
    }

    func saveGlobalSettings() async {
        do {
            try await CoreMonitorService.updateGlobalSettings(globalSettings)
            operationMessage = "全局节能设置已保存并生效。"
            operationIsError = false
        } catch {
            operationMessage = "全局节能设置同步失败：\(error.localizedDescription)"
            operationIsError = true
        }
    }

    func refreshGlobalSettings() async {
        guard privilegedHelper.isEnabled else { return }
        do {
            globalSettings = try await CoreMonitorService.fetchGlobalSettings()
        } catch {
            operationMessage = "读取全局节能设置失败，请更新后台服务：\(error.localizedDescription)"
            operationIsError = true
        }
    }

    func recommendedRule(
        for row: UsageRow,
        strategy: RecommendationAdoptionStrategy
    ) -> AppRule? {
        let existing = rules.first { $0.bundleIdentifier == row.bundleIdentifier }
        switch row.recommendation {
        case .backgroundSaver:
            if strategy == .suggestedFieldsOnly, var existing {
                existing.mode = .efficiency
                existing.restoreWhenFrontmost = true
                return existing
            }
            return AppRule(
                bundleIdentifier: row.bundleIdentifier,
                appName: row.appName,
                mode: .efficiency,
                restoreWhenFrontmost: true,
                cpuLimitPercent: nil,
                triggerMode: .always
            )
        case .cpuLimit(let percent):
            if strategy == .suggestedFieldsOnly, var existing {
                existing.mode = .efficiency
                existing.cpuLimitPercent = percent
                return existing
            }
            return AppRule(
                bundleIdentifier: row.bundleIdentifier,
                appName: row.appName,
                mode: .efficiency,
                restoreWhenFrontmost: true,
                cpuLimitPercent: percent,
                triggerMode: .always
            )
        default:
            return nil
        }
    }

    func adoptRecommendation(
        _ row: UsageRow,
        strategy: RecommendationAdoptionStrategy
    ) async {
        guard let rule = recommendedRule(for: row, strategy: strategy) else {
            operationMessage = "该项目没有可自动采纳的建议。"
            operationIsError = false
            return
        }
        await updateRule(rule)
    }

    func bulkRecommendationSummary(for rows: [UsageRow]) -> BulkRecommendationSummary {
        var newCount = 0
        var existingCount = 0
        var alreadyAdoptedCount = 0
        var skippedCount = 0
        for row in rows {
            guard let suggested = recommendedRule(for: row, strategy: .suggestedFieldsOnly) else {
                skippedCount += 1
                continue
            }
            if let existing = rules.first(where: { $0.bundleIdentifier == row.bundleIdentifier }) {
                if existing == suggested {
                    alreadyAdoptedCount += 1
                } else {
                    existingCount += 1
                }
            } else {
                newCount += 1
            }
        }
        return BulkRecommendationSummary(
            availableCount: newCount + existingCount,
            newRuleCount: newCount,
            existingRuleCount: existingCount,
            alreadyAdoptedCount: alreadyAdoptedCount,
            skippedCount: skippedCount
        )
    }

    func adoptRecommendations(_ rows: [UsageRow], mode: BulkRecommendationMode) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        var candidate = rules
        var created = 0
        var updated = 0
        var skipped = 0
        var handledBundleIDs: Set<String> = []

        for row in rows {
            guard handledBundleIDs.insert(row.bundleIdentifier).inserted else {
                skipped += 1
                continue
            }
            let existingIndex = candidate.firstIndex { $0.bundleIdentifier == row.bundleIdentifier }
            if existingIndex != nil && mode == .newRulesOnly {
                skipped += 1
                continue
            }
            let strategy: RecommendationAdoptionStrategy = existingIndex == nil
                ? .replaceEntireRule
                : .suggestedFieldsOnly
            guard let suggested = recommendedRule(for: row, strategy: strategy) else {
                skipped += 1
                continue
            }
            if let existingIndex {
                guard candidate[existingIndex] != suggested else {
                    skipped += 1
                    continue
                }
                candidate[existingIndex] = suggested
                updated += 1
            } else {
                candidate.append(suggested)
                created += 1
            }
        }

        guard created + updated > 0 else {
            operationMessage = "没有需要应用的有效建议。"
            operationIsError = false
            return
        }
        candidate = sanitizedRules(candidate)
        do {
            try await validateInstalledHelperIfPresent()
            guard privilegedHelper.isEnabled else {
                throw MonitorError.helperMessage("批量应用建议前请先启用后台服务。")
            }
            try await syncRulesToHelper(candidate)
            commitRules(candidate)
            operationMessage = "已新增 \(created) 条、更新 \(updated) 条建议规则，跳过 \(skipped) 条。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func loadInstalledApplications() async {
        guard !isLoadingApplications else { return }
        isLoadingApplications = true
        var applications = await ApplicationCatalogService.loadInstalledApplications()
        for index in applications.indices {
            if let rule = rules.first(where: { $0.bundleIdentifier == applications[index].bundleIdentifier }) {
                applications[index].mode = rule.mode
            }
        }
        installedApplications = applications
        mergeRunningStateIntoInstalledApplications()
        isLoadingApplications = false
    }

    func configureSelectedApplications(_ mode: SchedulingMode) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        let selected = installedApplications.filter { selectedApplicationIDs.contains($0.id) }
        guard !selected.isEmpty else {
            operationMessage = "请先选择至少一个应用。"
            operationIsError = true
            return
        }

        let pids = selected.flatMap(\.runningPIDs)
        var candidate = rules
        for app in selected {
            candidate.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
            if mode != .automatic {
                candidate.append(AppRule(
                    bundleIdentifier: app.bundleIdentifier,
                    appName: app.name,
                    mode: mode,
                    restoreWhenFrontmost: rules.first {
                        $0.bundleIdentifier == app.bundleIdentifier
                    }?.restoreWhenFrontmost ?? true
                ))
            }
        }
        candidate = sanitizedRules(candidate)

        do {
            try await validateInstalledHelperIfPresent()
            if mode != .automatic && !privilegedHelper.isEnabled {
                throw MonitorError.helperMessage("保存批量节能规则前请先启用后台服务，以保证所有应用一致生效。")
            }
            if privilegedHelper.isEnabled {
                try await syncRulesToHelper(candidate)
            } else {
                try await PolicyService.apply(mode, to: pids)
            }
            commitRules(candidate)
            let runningCount = selected.filter(\.isRunning).count
            if privilegedHelper.isEnabled {
                operationMessage = mode == .automatic
                    ? "已删除 \(selected.count) 个应用的自动规则，后台服务将持续确认其恢复为系统自动。"
                    : "已保存 \(selected.count) 个应用的节能规则，后台服务将自动应用；可在实际 NI 中确认结果。"
            } else {
                let baseMessage = mode == .automatic
                    ? "已将 \(selected.count) 个应用恢复为系统自动，并删除对应自动规则。"
                    : "已为 \(selected.count) 个应用设置“\(mode.title)”；其中 \(runningCount) 个正在运行的应用已立即生效。"
                operationMessage = baseMessage + " 后台服务未启用，规则会保留，但自动执行需先安装后台服务。"
            }
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func sampleCoreUsage(allowAdministratorFallback: Bool = false) async {
        guard !isSamplingCores else { return }
        guard privilegedHelper.isEnabled || allowAdministratorFallback else {
            coreMonitorMessage = "请先启用高级监控，或使用单次管理员授权采样。"
            return
        }
        let pids = processes.prefix(120).map(\.pid)
        guard !pids.isEmpty else {
            coreMonitorMessage = "当前没有可采样的应用进程。"
            return
        }

        isSamplingCores = true
        coreMonitorMessage = nil
        do {
            let samples: [CoreUsageSample]
            if privilegedHelper.isEnabled {
                samples = try await CoreMonitorService.sample(processIDs: pids)
            } else {
                samples = try await CoreMonitorService.sampleWithAdministratorAuthorization(processIDs: pids)
            }
            coreSamples = Dictionary(uniqueKeysWithValues: samples.map { ($0.pid, $0) })
            if selectedCorePID == nil || coreSamples[selectedCorePID ?? -1] == nil {
                selectedCorePID = samples.max(by: { $0.totalCPUTimeNanoseconds < $1.totalCPUTimeNanoseconds })?.pid
            }
        } catch {
            coreMonitorMessage = error.localizedDescription
        }
        await privilegedHelper.verify()
        isSamplingCores = false
    }

    func apply(_ mode: SchedulingMode, toPID pid: Int32, showMessage: Bool = true) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        guard let index = processes.firstIndex(where: { $0.pid == pid }) else { return }
        let name = processes[index].name
        do {
            if mode == .backgroundPause {
                throw MonitorError.helperMessage("“仅后台暂停”必须保存为应用规则，不能作为一次性立即操作，以免进程失去自动恢复条件。")
            }
            try await validateInstalledHelperIfPresent()
            if mode == .efficiency && !privilegedHelper.isEnabled {
                throw MonitorError.helperMessage("立即应用节能前请先启用后台服务，以记录原始优先级并确保之后可以安全恢复。")
            }
            if privilegedHelper.isEnabled {
                try await CoreMonitorService.applyPolicy(mode, processIDs: [pid])
            } else {
                try await PolicyService.apply(mode, to: pid)
            }
            if let currentIndex = processes.firstIndex(where: { $0.pid == pid }) {
                processes[currentIndex].mode = mode
            }
            if showMessage {
                operationMessage = "已将“\(name)”设为\(mode.title)。"
                operationIsError = false
            }
        } catch {
            if showMessage {
                operationMessage = error.localizedDescription
                operationIsError = true
            }
        }
    }

    func saveRule(for process: ManagedProcess, mode: SchedulingMode) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        guard let bundleID = process.bundleIdentifier else {
            operationMessage = "该进程没有应用标识，暂时无法保存自动规则。"
            operationIsError = true
            return
        }
        var candidate = rules
        candidate.removeAll { $0.bundleIdentifier == bundleID }
        if mode != .automatic {
            candidate.append(AppRule(
                bundleIdentifier: bundleID,
                appName: ApplicationOwnership.bundlePath(forExecutable: process.executablePath)
                    .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? process.name,
                mode: mode,
                restoreWhenFrontmost: rules.first {
                    $0.bundleIdentifier == bundleID
                }?.restoreWhenFrontmost ?? true
            ))
        }
        candidate = sanitizedRules(candidate)

        do {
            try await validateInstalledHelperIfPresent()
            if mode != .automatic && !privilegedHelper.isEnabled {
                throw MonitorError.helperMessage("保存自动节能规则前请先启用后台服务，以记录原始优先级并确保之后可以安全恢复。")
            }
            if privilegedHelper.isEnabled {
                try await syncRulesToHelper(candidate)
            } else {
                try await PolicyService.apply(mode, to: process.pid)
            }
            commitRules(candidate)
            if privilegedHelper.isEnabled {
                operationMessage = mode == .automatic
                    ? "已删除“\(process.name)”的自动规则，后台服务将持续确认其恢复为系统自动。"
                    : "已保存“\(process.name)”的自动规则，后台服务将自动应用。"
            } else {
                let baseMessage = mode == .automatic
                    ? "已删除“\(process.name)”的自动规则并恢复系统自动。"
                    : "已保存“\(process.name)”的自动规则。"
                operationMessage = baseMessage + " 后台服务未启用，退出芯控后不会自动执行。"
            }
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func setRestoreWhenFrontmost(_ enabled: Bool, for ruleID: String) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        guard let index = rules.firstIndex(where: { $0.id == ruleID }) else { return }
        var candidate = rules
        candidate[index].restoreWhenFrontmost = enabled
        do {
            try await validateInstalledHelperIfPresent()
            if privilegedHelper.isEnabled {
                try await syncRulesToHelper(candidate)
            }
            commitRules(candidate)
            operationMessage = privilegedHelper.isEnabled
                ? "已更新“\(candidate[index].appName)”的节能时机。"
                : "节能时机已保存；启用后台服务后才会自动执行前台恢复。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func updateRule(_ rule: AppRule) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        var candidate = rules.filter { $0.id != rule.id }
        candidate.append(rule)
        candidate = sanitizedRules(candidate)
        do {
            try await validateInstalledHelperIfPresent()
            guard privilegedHelper.isEnabled else {
                throw MonitorError.helperMessage("保存规则 v3 配置前请先启用后台服务。")
            }
            try await syncRulesToHelper(candidate)
            commitRules(candidate)
            operationMessage = "已更新“\(rule.appName)”的规则。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func removeRule(_ rule: AppRule) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        let candidate = rules.filter { $0.id != rule.id }
        do {
            try await validateInstalledHelperIfPresent()
            if privilegedHelper.isEnabled {
                try await syncRulesToHelper(candidate)
            } else {
                let pids = processes.filter { $0.bundleIdentifier == rule.bundleIdentifier }.map(\.pid)
                try await PolicyService.apply(.automatic, to: pids)
            }
            commitRules(candidate)
            operationMessage = privilegedHelper.isEnabled
                ? "已删除“\(rule.appName)”的自动规则，后台服务将持续确认其恢复为系统自动。"
                : "已删除“\(rule.appName)”的自动规则。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func saveCurrentProfile(named rawName: String) {
        guard !isRuleOperationInProgress else { return }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            operationMessage = "请先输入配置名称。"
            operationIsError = true
            return
        }
        profiles.removeAll { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        profiles.append(RuleProfile(name: name, rules: rules))
        profiles.sort { $0.createdAt > $1.createdAt }
        persistProfiles()
        operationMessage = "已保存配置“\(name)”，包含 \(rules.count) 条规则。"
        operationIsError = false
    }

    func loadProfile(_ profile: RuleProfile) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        let candidate = sanitizedRules(profile.rules)
        do {
            try await validateInstalledHelperIfPresent()
            guard privilegedHelper.isEnabled else {
                throw MonitorError.helperMessage("加载配置方案前请先启用后台服务，避免界面规则与实际调度状态不一致。")
            }
            try await syncRulesToHelper(candidate)
            commitRules(candidate)
            operationMessage = "已加载配置“\(profile.name)”，后台规则已同步。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func deleteProfile(_ profile: RuleProfile) {
        profiles.removeAll { $0.id == profile.id }
        persistProfiles()
    }

    func restoreSystemDefaults() async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        let previousRules = rules
        do {
            await privilegedHelper.verify()
            if LegacyHelperInstaller.isInstalled && !privilegedHelper.isEnabled {
                guard await privilegedHelper.register() else {
                    throw MonitorError.helperMessage(
                        privilegedHelper.lastError ?? "无法修复后台服务，因此没有移除规则。"
                    )
                }
            }
            if privilegedHelper.isEnabled {
                try await CoreMonitorService.clearRulesAndRestore()
                areRulesSynced = true
            } else {
                let managedIDs = Set(previousRules.map(\.bundleIdentifier))
                let pids = processes.filter {
                    $0.bundleIdentifier.map(managedIDs.contains) == true
                }.map(\.pid)
                try await PolicyService.apply(.automatic, to: pids)
            }
            commitRules([])
            operationMessage = "已清除当前规则，并将相关运行中应用恢复为系统自动。保存的配置方案仍然保留。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func disableBackgroundService() async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        var clearedThroughHelper = false
        do {
            await privilegedHelper.verify()
            guard LegacyHelperInstaller.hasInstalledArtifacts else {
                operationMessage = "后台规则服务尚未安装。"
                operationIsError = false
                return
            }
            if !privilegedHelper.isEnabled {
                guard await privilegedHelper.register() else {
                    throw MonitorError.helperMessage(
                        privilegedHelper.lastError ?? "无法修复后台服务；为避免遗留节能策略，已取消移除。"
                    )
                }
            }
            try await CoreMonitorService.clearRulesAndRestore()
            clearedThroughHelper = true
            areRulesSynced = false
            guard await privilegedHelper.unregister() else {
                if clearedThroughHelper {
                    await privilegedHelper.verify()
                    if privilegedHelper.isEnabled {
                        try? await syncRulesToHelper()
                    }
                }
                throw MonitorError.helperMessage(
                    privilegedHelper.lastError ?? "后台服务未能完整移除。"
                )
            }
            operationMessage = "后台规则服务已停止并移除；当前规则和保存的配置仍保留。"
            operationIsError = false
        } catch {
            operationMessage = error.localizedDescription
            operationIsError = true
        }
    }

    func installOrUpdateBackgroundService() async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        guard await privilegedHelper.register() else {
            operationMessage = privilegedHelper.lastError ?? "后台服务未能启动。"
            operationIsError = true
            return
        }
        do {
            try await syncRulesToHelper()
            operationMessage = "后台规则服务已启动，当前 \(rules.count) 条规则已同步。"
            operationIsError = false
        } catch {
            operationMessage = "后台服务已安装，但规则同步失败：\(error.localizedDescription)"
            operationIsError = true
        }
    }

    func refreshBackgroundServiceStatus() async {
        guard beginRuleOperation(reportBusy: false) else { return }
        defer { endRuleOperation() }
        await privilegedHelper.verify()
        guard privilegedHelper.isEnabled else {
            areRulesSynced = false
            return
        }
        do {
            try await syncRulesToHelper()
        } catch {
            coreMonitorMessage = "后台规则同步失败：\(error.localizedDescription)"
        }
    }

    func syncRulesToHelper() async throws {
        try await syncRulesToHelper(rules)
    }

    private func syncRulesToHelper(_ candidate: [AppRule]) async throws {
        await privilegedHelper.verify()
        guard privilegedHelper.isEnabled else {
            areRulesSynced = false
            throw MonitorError.helperUnavailable
        }
        let backgroundRules = sanitizedRules(candidate).map {
            BackgroundRule(
                bundleIdentifier: $0.bundleIdentifier,
                mode: $0.mode.rawValue,
                restoreWhenFrontmost: $0.restoreWhenFrontmost,
                cpuLimitPercent: $0.cpuLimitPercent,
                triggerMode: $0.triggerMode.rawValue
            )
        }
        do {
            try await CoreMonitorService.updateRules(backgroundRules)
            areRulesSynced = true
            coreMonitorMessage = nil
        } catch {
            areRulesSynced = false
            throw error
        }
    }

    private func loadRules() {
        guard let data = UserDefaults.standard.data(forKey: rulesKey),
              let decoded = try? JSONDecoder().decode([AppRule].self, from: data) else { return }
        rules = sanitizedRules(decoded)
        if rules != decoded { persistRules() }
    }

    private func loadProfiles() {
        guard let data = UserDefaults.standard.data(forKey: profilesKey),
              let decoded = try? JSONDecoder().decode([RuleProfile].self, from: data) else { return }
        profiles = decoded.map {
            RuleProfile(
                id: $0.id,
                name: $0.name,
                createdAt: $0.createdAt,
                rules: sanitizedRules($0.rules)
            )
        }
        if profiles != decoded { persistProfiles() }
    }

    private func loadPinnedApplications() {
        pinnedBundleIdentifiers = Set(UserDefaults.standard.stringArray(forKey: pinnedApplicationsKey) ?? [])
    }

    private func persistRules() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        UserDefaults.standard.set(data, forKey: rulesKey)
    }

    private func persistProfiles() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        UserDefaults.standard.set(data, forKey: profilesKey)
    }

    private func commitRules(_ candidate: [AppRule]) {
        rules = sanitizedRules(candidate)
        persistRules()
        updateConfiguredModes()
        if !privilegedHelper.isEnabled {
            areRulesSynced = false
        }
    }

    private func validateInstalledHelperIfPresent() async throws {
        await privilegedHelper.verify()
        if LegacyHelperInstaller.isInstalled && !privilegedHelper.isEnabled {
            areRulesSynced = false
            throw MonitorError.helperUnavailable
        }
    }

    private func beginRuleOperation(reportBusy: Bool = true) -> Bool {
        guard !isRuleOperationInProgress else {
            if reportBusy {
                operationMessage = "另一项规则操作正在进行，请稍候。"
                operationIsError = true
            }
            return false
        }
        isRuleOperationInProgress = true
        return true
    }

    private func endRuleOperation() {
        isRuleOperationInProgress = false
    }

    private func sanitizedRules(_ source: [AppRule]) -> [AppRule] {
        var order: [String] = []
        var byBundleID: [String: AppRule] = [:]
        for rule in source where rule.mode != .automatic && !rule.bundleIdentifier.isEmpty {
            if byBundleID[rule.bundleIdentifier] == nil {
                order.append(rule.bundleIdentifier)
            }
            byBundleID[rule.bundleIdentifier] = rule
        }
        return order.compactMap { byBundleID[$0] }
    }

    private var sortedProcesses: [ManagedProcess] {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        let ordered = processOrder.compactMap { byPID[$0] }
        let missing = processes.filter { !processOrder.contains($0.pid) }
        return ordered + missing
    }

    private func updateProcessOrder(with fresh: [ManagedProcess]) {
        guard Date() >= processOrderingFrozenUntil || processOrder.isEmpty else { return }
        processOrder = Self.sortedProcesses(
            fresh,
            pinnedBundleIdentifiers: pinnedBundleIdentifiers,
            usageReport: usageReport,
            field: processSortField,
            direction: processSortDirection
        ).map(\.pid)
    }

    private func rebuildProcessOrder() {
        processOrderingFrozenUntil = .distantPast
        updateProcessOrder(with: processes)
    }

    static func sortedProcesses(
        _ processes: [ManagedProcess],
        pinnedBundleIdentifiers: Set<String>,
        usageReport: UsageReport?,
        field: ProcessSortField,
        direction: SortDirection
    ) -> [ManagedProcess] {
        processes.sorted { left, right in
            let leftPinned = left.bundleIdentifier.map(pinnedBundleIdentifiers.contains) ?? false
            let rightPinned = right.bundleIdentifier.map(pinnedBundleIdentifiers.contains) ?? false
            if leftPinned != rightPinned { return leftPinned }
            let comparison: ComparisonResult
            switch field {
            case .name:
                comparison = left.name.localizedStandardCompare(right.name)
            case .currentCPU:
                comparison = Self.compare(left.cpuPercent, right.cpuPercent)
            case .averageCPU:
                let leftValue = left.bundleIdentifier.flatMap { usageReport?.windowStats[$0]?.averageCPUPercent }
                    ?? left.cpuPercent
                let rightValue = right.bundleIdentifier.flatMap { usageReport?.windowStats[$0]?.averageCPUPercent }
                    ?? right.cpuPercent
                comparison = Self.compare(leftValue, rightValue)
            case .memory:
                comparison = Self.compare(left.memoryMB, right.memoryMB)
            }
            if comparison != .orderedSame {
                return direction == .ascending
                    ? comparison == .orderedAscending
                    : comparison == .orderedDescending
            }
            let nameComparison = left.name.localizedStandardCompare(right.name)
            if nameComparison != .orderedSame { return nameComparison == .orderedAscending }
            return left.pid < right.pid
        }
    }

    private static func compare(_ left: Double, _ right: Double) -> ComparisonResult {
        if left < right { return .orderedAscending }
        if left > right { return .orderedDescending }
        return .orderedSame
    }

    private func startIdleObservation() {
        let center = NSWorkspace.shared.notificationCenter
        let idleNames: [Notification.Name] = [
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.screensDidSleepNotification
        ]
        let activeNames: [Notification.Name] = [
            NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification
        ]
        for name in idleNames {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { try? await CoreMonitorService.updateIdleState(true) }
            })
        }
        for name in activeNames {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { try? await CoreMonitorService.updateIdleState(false) }
            })
        }
    }

    private func updateConfiguredModes() {
        for index in installedApplications.indices {
            installedApplications[index].mode = rules.contains {
                $0.bundleIdentifier == installedApplications[index].bundleIdentifier
            } ? .efficiency : .automatic
        }
    }

    private func mergeRunningStateIntoInstalledApplications() {
        let grouped = Dictionary(grouping: processes.compactMap { process -> (String, ManagedProcess)? in
            guard let bundleID = process.bundleIdentifier else { return nil }
            return (bundleID, process)
        }, by: { $0.0 })

        for index in installedApplications.indices {
            let running = grouped[installedApplications[index].bundleIdentifier]?.map(\.1) ?? []
            installedApplications[index].runningPIDs = running.map(\.pid)
            installedApplications[index].cpuPercent = running.reduce(0) { $0 + $1.cpuPercent }
            installedApplications[index].memoryMB = running.reduce(0) { $0 + $1.memoryMB }
            installedApplications[index].niceValues = running.map(\.niceValue)
        }
    }

    // MARK: - Import / Export

    /// Preview of an import operation, shown to the user before committing.
    struct ImportPreview {
        let newRules: [AppRule]
        let newProfiles: [RuleProfile]
        let isLegacyFormat: Bool
        let overwrittenRuleCount: Int
        let totalImportedRuleCount: Int
        let totalImportedProfileCount: Int
    }

    /// Exports the current rules and all profiles into a JSON `Data` blob.
    func exportRulesAndProfiles() -> Data {
        let exportedRules = rules.map {
            ExportedAppRule(
                bundleIdentifier: $0.bundleIdentifier,
                appName: $0.appName,
                mode: $0.mode.rawValue,
                restoreWhenFrontmost: $0.restoreWhenFrontmost,
                cpuLimitPercent: $0.cpuLimitPercent,
                triggerMode: $0.triggerMode.rawValue
            )
        }
        let exportedProfiles = profiles.map { profile in
            ExportedRuleProfile(
                id: profile.id,
                name: profile.name,
                createdAt: profile.createdAt,
                rules: profile.rules.map {
                    ExportedAppRule(
                        bundleIdentifier: $0.bundleIdentifier,
                        appName: $0.appName,
                        mode: $0.mode.rawValue,
                        restoreWhenFrontmost: $0.restoreWhenFrontmost,
                        cpuLimitPercent: $0.cpuLimitPercent,
                        triggerMode: $0.triggerMode.rawValue
                    )
                }
            )
        }
        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "开发版"
        return RuleExportCodec.encode(
            rules: exportedRules,
            profiles: exportedProfiles,
            appVersion: appVersion
        )
    }

    /// Decodes import data and produces a preview. Throws if the data is invalid.
    func prepareImport(from data: Data) throws -> ImportPreview {
        let payload = try RuleExportCodec.decode(data)
        let isLegacy = payload.appVersion == "legacy"

        let importedRules: [AppRule] = payload.rules.map {
            AppRule(
                bundleIdentifier: $0.bundleIdentifier,
                appName: $0.appName,
                mode: SchedulingMode(rawValue: $0.mode) ?? .automatic,
                restoreWhenFrontmost: $0.restoreWhenFrontmost,
                cpuLimitPercent: $0.cpuLimitPercent,
                triggerMode: RuleTriggerMode(rawValue: $0.triggerMode) ?? .always
            )
        }

        let importedProfiles: [RuleProfile] = payload.profiles.map { profile in
            RuleProfile(
                id: profile.id,
                name: profile.name,
                createdAt: profile.createdAt,
                rules: profile.rules.map {
                    AppRule(
                        bundleIdentifier: $0.bundleIdentifier,
                        appName: $0.appName,
                        mode: SchedulingMode(rawValue: $0.mode) ?? .automatic,
                        restoreWhenFrontmost: $0.restoreWhenFrontmost,
                        cpuLimitPercent: $0.cpuLimitPercent,
                        triggerMode: RuleTriggerMode(rawValue: $0.triggerMode) ?? .always
                    )
                }
            )
        }

        let sanitized = sanitizedRules(importedRules)
        let overwritten = sanitized.filter { existing in
            rules.contains { $0.bundleIdentifier == existing.bundleIdentifier }
        }.count

        return ImportPreview(
            newRules: sanitized,
            newProfiles: importedProfiles.map { p in
                RuleProfile(id: p.id, name: p.name, createdAt: p.createdAt, rules: sanitizedRules(p.rules))
            },
            isLegacyFormat: isLegacy,
            overwrittenRuleCount: overwritten,
            totalImportedRuleCount: sanitized.count,
            totalImportedProfileCount: importedProfiles.count
        )
    }

    /// Commits a previously previewed import. Replaces current rules and profiles.
    func commitImport(_ preview: ImportPreview) async {
        guard beginRuleOperation() else { return }
        defer { endRuleOperation() }
        do {
            if privilegedHelper.isEnabled {
                try await syncRulesToHelper(preview.newRules)
            }
            commitRules(preview.newRules)
            profiles = preview.newProfiles
            persistProfiles()
            operationMessage = "导入成功：\(preview.totalImportedRuleCount) 条规则，\(preview.totalImportedProfileCount) 个配置方案。"
            operationIsError = false
        } catch {
            operationMessage = "导入提交失败：\(error.localizedDescription)"
            operationIsError = true
        }
    }
}
