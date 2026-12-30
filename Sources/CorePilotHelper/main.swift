import CorePilotShared
import CoreGraphics
import Darwin
import Foundation
import Security
import SystemConfiguration

struct RunningUserProcess {
    let pid: Int32
    let bundleIdentifier: String?
    let startTimeSeconds: UInt64
    let parentPID: Int32
    let processGroupID: Int32
    let niceValue: Int32
    /// 累计 CPU 时间（秒）+ 进程存活开始时间，二者用于跨 tick 差分。
    let cpuTimeSeconds: Double
    let sampleDate: Date
    let threadCount: Int
    let memoryMB: Double
}

private struct ProcessAssociation: Equatable {
    let bundleIdentifier: String
    let originalNice: Int32
    let inheritedManagedPolicy: Bool
}

final class HelperService: NSObject, CorePilotHelperProtocol {
    private let rulesQueue = DispatchQueue(label: "com.tansuo.CorePilot.helper.rules")
    private var rules: [String: BackgroundRule] = [:]
    private var appliedModes: [Int32: String] = [:]
    private var lastAppliedDates: [Int32: Date] = [:]
    private var pendingRestoreBundleIDs: Set<String> = []
    private var managedProcesses: [Int32: BackgroundManagedProcess] = [:]
    private var legacyRuleBundleIDsNeedingDefaultBaseline: Set<String> = []
    private var legacyPendingRestoreBundleIDs: Set<String> = []
    private var lastKnownFrontmostBundleID: String?
    private var lastKnownFrontmostDate: Date?
    /// 前台检测缓存：30 秒内复用结果，避免每个 tick 跑两次 launchctl 子进程。
    private var frontmostCache: (bundleID: String?, detectedAt: Date)?
    /// 前台缓存查询时刻（节流判断用）。
    private var lastFrontmostQueryDate = Date.distantPast
    private var rulesTimer: DispatchSourceTimer?
    private var throttleTimer: DispatchSourceTimer?
    private let rulesURL = URL(fileURLWithPath: "/Library/Application Support/芯控/rules.json")
    private let settingsURL = URL(fileURLWithPath: "/Library/Application Support/芯控/settings.json")
    private let historyURL = URL(fileURLWithPath: "/Library/Application Support/芯控/history.json")
    private var globalSettings = BackgroundGlobalSettings()
    private var highLoadBeganAt: Date?
    private var previousSystemCPUTicks: (busy: UInt64, total: UInt64)?
    private var appReportedIdle = false
    private var throttlePlans: [Int32: BackgroundThrottlePlan] = [:]
    private var throttleDutyCycleStates: [String: ThrottleDutyCycleState] = [:]
    private var lastThrottleTickUptimeNanoseconds: UInt64?
    /// 当前受管 bundle（= rules 的键），历史采集与内存 syscall 只对它们生效。
    private var trackedBundleIDs: Set<String> = []
    /// 历史采集：分钟桶 + CPU 差分基线 + 上次落盘时刻（全部在 rulesQueue 上操作）。
    private var historyBuckets: [UsageBucket] = []
    private var cpuSnapshots: [Int32: CPUSnapshot] = [:]
    private var lastHistoryWriteDate = Date.distantPast
    private var lastHistorySampleDate = Date.distantPast
    /// 被限流 SIGSTOP 的进程（第 4 步限流引擎使用），随规则状态落盘，重启后先 SIGCONT 清残留。
    private var throttleStoppedPIDs: [Int32] = []
    private var currentlyStoppedPIDs: Set<Int32> = []
    fileprivate let authorizedClientRequirementURL = URL(
        fileURLWithPath: "/Library/Application Support/芯控/client.requirement"
    )

    override init() {
        super.init()
        loadRules()
        loadGlobalSettings()
        restorePersistedThrottleStops()
        loadHistory()
        startRuleMonitor()
    }

    func ping(reply: @escaping (Bool) -> Void) {
        reply(true)
    }

    func sampleCoreUsage(
        processIDs: [NSNumber],
        intervalMilliseconds: Int,
        reply: @escaping (Data?, String?) -> Void
    ) {
        let pids = validatedUserProcessIDs(processIDs)
        guard !pids.isEmpty else {
            reply(nil, "没有可采样的用户进程。")
            return
        }

        DispatchQueue.global(qos: .utility).async {
            do {
                let interval = max(500, min(intervalMilliseconds, 5_000))
                let output = try self.run(
                    executable: "/usr/bin/powermetrics",
                    arguments: [
                        "-n", "1", "-i", String(interval),
                        "--samplers", "tasks",
                        "--show-process-amp",
                        "--show-process-ipc",
                        "--format", "plist"
                    ]
                )
                let samples = try PowerMetricsParser.parse(output, filtering: Set(pids))
                reply(try JSONEncoder().encode(samples), nil)
            } catch {
                reply(nil, "核心采样失败：\(error.localizedDescription)")
            }
        }
    }

    func applyPolicy(mode: String, processIDs: [NSNumber], reply: @escaping (String?) -> Void) {
        let requested = processIDs.map(\.int32Value).compactMap { processIdentity(for: $0) }
        guard !requested.isEmpty else {
            reply("没有可配置的用户进程。")
            return
        }

        rulesQueue.async {
            guard mode == "efficiency" || mode == "automatic" else {
                reply("无效的调度模式。")
                return
            }
            var failures: [String] = []
            let current = requested.compactMap { requestedProcess -> RunningUserProcess? in
                guard let process = self.processIdentity(for: requestedProcess.pid),
                      process.startTimeSeconds == requestedProcess.startTimeSeconds else {
                    failures.append("PID \(requestedProcess.pid)：进程已经退出")
                    return nil
                }
                return process
            }
            if mode == "efficiency" {
                let previousManagedProcesses = self.managedProcesses
                for process in current {
                    let existing = self.validManagedProcess(for: process)
                    self.managedProcesses[process.pid] = self.managedProcess(
                        from: process,
                        bundleIdentifier: existing?.bundleIdentifier ?? process.bundleIdentifier,
                        originalNice: existing?.originalNice ?? process.niceValue
                    )
                }
                do {
                    try self.persistCurrentRuleState()
                } catch {
                    self.managedProcesses = previousManagedProcesses
                    reply("无法记录受管进程，未应用策略：\(error.localizedDescription)")
                    return
                }
            }

            for process in current {
                do {
                    if mode == "automatic",
                       let tracked = self.validManagedProcess(for: process) {
                        try self.restoreManagedProcess(tracked, pid: process.pid)
                    } else {
                        try self.applyMode(mode, to: process.pid)
                    }
                    self.appliedModes[process.pid] = mode
                    self.lastAppliedDates[process.pid] = Date()
                    if mode == "automatic" {
                        self.managedProcesses.removeValue(forKey: process.pid)
                    }
                } catch {
                    failures.append("PID \(process.pid)：\(error.localizedDescription)")
                }
            }
            if mode == "automatic" {
                try? self.persistCurrentRuleState()
            }
            let details = failures.joined(separator: "；")
            reply(failures.isEmpty ? nil : "策略应用失败：\(details)")
        }
    }

    func updateRules(encodedRules: Data, reply: @escaping (String?) -> Void) {
        rulesQueue.async {
            do {
                let decoded = try JSONDecoder().decode([BackgroundRule].self, from: encodedRules)
                    .filter {
                        $0.mode == BackgroundRule.efficiencyMode
                            || $0.mode == BackgroundRule.backgroundPauseMode
                    }
                    .filter { !$0.bundleIdentifier.isEmpty }
                self.resumeAllThrottledProcesses()
                let newRules = decoded.reduce(into: [String: BackgroundRule]()) {
                    $0[$1.bundleIdentifier] = $1
                }
                let removedBundleIDs = Set(self.rules.keys).subtracting(newRules.keys)
                var newPendingRestoreBundleIDs = self.pendingRestoreBundleIDs
                newPendingRestoreBundleIDs.formUnion(removedBundleIDs)
                newPendingRestoreBundleIDs.subtract(newRules.keys)
                var newLegacyPendingRestoreBundleIDs = self.legacyPendingRestoreBundleIDs
                newLegacyPendingRestoreBundleIDs.formUnion(
                    removedBundleIDs.intersection(self.legacyRuleBundleIDsNeedingDefaultBaseline)
                )
                newLegacyPendingRestoreBundleIDs.subtract(newRules.keys)
                let newLegacyRuleBundleIDs = self.legacyRuleBundleIDsNeedingDefaultBaseline
                    .intersection(newRules.keys)
                try self.writeRuleState(
                    rules: Array(newRules.values),
                    pendingRestoreBundleIDs: newPendingRestoreBundleIDs,
                    managedProcesses: Array(self.managedProcesses.values),
                    legacyRuleBundleIDs: newLegacyRuleBundleIDs,
                    legacyPendingRestoreBundleIDs: newLegacyPendingRestoreBundleIDs
                )
                self.rules = newRules
                self.appliedModes.removeAll()
                self.lastAppliedDates.removeAll()
                self.pendingRestoreBundleIDs = newPendingRestoreBundleIDs
                self.legacyPendingRestoreBundleIDs = newLegacyPendingRestoreBundleIDs
                self.legacyRuleBundleIDsNeedingDefaultBaseline = newLegacyRuleBundleIDs
                self.lastKnownFrontmostBundleID = nil
                self.lastKnownFrontmostDate = nil
                self.trackedBundleIDs = Set(newRules.keys)
                self.applySavedRules(running: self.runningUserProcesses())
                reply(nil)
            } catch {
                reply("保存后台规则失败：\(error.localizedDescription)")
            }
        }
    }

    func updateGlobalSettings(encodedSettings: Data, reply: @escaping (String?) -> Void) {
        rulesQueue.async {
            do {
                let decoded = try JSONDecoder().decode(BackgroundGlobalSettings.self, from: encodedSettings)
                try FileManager.default.createDirectory(
                    at: self.settingsURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try JSONEncoder().encode(decoded).write(to: self.settingsURL, options: .atomic)
                self.globalSettings = decoded
                self.highLoadBeganAt = nil
                reply(nil)
            } catch {
                reply("保存全局设置失败：\(error.localizedDescription)")
            }
        }
    }

    func fetchGlobalSettings(reply: @escaping (Data?, String?) -> Void) {
        rulesQueue.async {
            do {
                reply(try JSONEncoder().encode(self.globalSettings), nil)
            } catch {
                reply(nil, "读取全局设置失败：\(error.localizedDescription)")
            }
        }
    }

    func updateIdleState(isIdle: Bool, reply: @escaping (String?) -> Void) {
        rulesQueue.async {
            self.appReportedIdle = isIdle
            if !isIdle {
                self.resumeAllThrottledProcesses()
            }
            self.applySavedRules(running: self.runningUserProcesses())
            reply(nil)
        }
    }

    func sampleSensors(encodedRequest: Data, reply: @escaping (Data?, String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            do {
                let request = try JSONDecoder().decode(SensorSamplingRequest.self, from: encodedRequest)
                guard request.needsPowerMetrics else {
                    reply(try JSONEncoder().encode(SensorMetrics(sampledAt: Date())), nil)
                    return
                }
                var samplers: [String] = []
                if request.temperature { samplers.append("thermal") }
                if request.power { samplers.append("cpu_power") }
                let output = try self.run(
                    executable: "/usr/bin/powermetrics",
                    arguments: [
                        "-n", "1", "-i", "1000",
                        "--samplers", samplers.joined(separator: ","),
                        "--format", "plist",
                        "--handle-invalid-values"
                    ]
                )
                let parsed = try PowerMetricsSensorParser.parse(output)
                reply(try JSONEncoder().encode(SensorMetrics(
                    sampledAt: parsed.sampledAt,
                    cpuPowerMilliwatts: parsed.cpuPowerMilliwatts,
                    dieTemperatureCelsius: parsed.dieTemperatureCelsius,
                    thermalPressure: parsed.thermalPressure,
                    batteryDischargeWatts: parsed.batteryDischargeWatts
                )), nil)
            } catch {
                reply(nil, "传感器采样失败：\(error.localizedDescription)")
            }
        }
    }

    func clearRulesAndRestore(reply: @escaping (String?) -> Void) {
        rulesQueue.async {
            self.resumeAllThrottledProcesses()
            let running = self.runningUserProcesses()
            let untrackedRestoreBundleIDs = Set(self.rules.keys)
                .union(self.pendingRestoreBundleIDs)
                .union(self.legacyRuleBundleIDsNeedingDefaultBaseline)
                .union(self.legacyPendingRestoreBundleIDs)
            let associations = self.processAssociations(
                in: running,
                bundleIdentifiers: untrackedRestoreBundleIDs
            )

            var newlyTrackedPIDs: [Int32] = []
            for process in running {
                guard self.validManagedProcess(for: process) == nil,
                      let association = associations[process.pid],
                      association.inheritedManagedPolicy else { continue }
                self.managedProcesses[process.pid] = self.managedProcess(
                    from: process,
                    bundleIdentifier: association.bundleIdentifier,
                    originalNice: association.originalNice
                )
                newlyTrackedPIDs.append(process.pid)
            }
            if !newlyTrackedPIDs.isEmpty {
                do {
                    try self.persistCurrentRuleState()
                } catch {
                    for pid in newlyTrackedPIDs { self.managedProcesses.removeValue(forKey: pid) }
                    reply("无法记录待恢复的子进程，后台服务保持运行：\(error.localizedDescription)")
                    return
                }
            }

            var failures: [String] = []
            for process in running {
                let tracked = self.validManagedProcess(for: process)
                let association = associations[process.pid]
                let needsInheritedRestore = association?.inheritedManagedPolicy == true
                let needsLegacyRestore = association.map {
                    self.legacyRuleBundleIDsNeedingDefaultBaseline.contains($0.bundleIdentifier)
                        || self.legacyPendingRestoreBundleIDs.contains($0.bundleIdentifier)
                } == true
                guard tracked != nil || needsInheritedRestore || needsLegacyRestore else { continue }
                do {
                    if let tracked {
                        try self.restoreManagedProcess(tracked, pid: process.pid)
                    } else if let association, needsInheritedRestore {
                        try self.restoreProcessPolicy(
                            pid: process.pid,
                            originalNice: association.originalNice
                        )
                    } else {
                        try self.applyMode("automatic", to: process.pid)
                    }
                } catch {
                    failures.append("PID \(process.pid)：\(error.localizedDescription)")
                }
            }
            guard failures.isEmpty else {
                let details = failures.joined(separator: "；")
                reply("仍有进程未能恢复系统自动，后台服务保持运行：\(details)")
                return
            }

            do {
                try self.writeRuleState(
                    rules: [],
                    pendingRestoreBundleIDs: [],
                    managedProcesses: [],
                    legacyRuleBundleIDs: [],
                    legacyPendingRestoreBundleIDs: []
                )
                self.rules.removeAll()
                self.appliedModes.removeAll()
                self.lastAppliedDates.removeAll()
                self.pendingRestoreBundleIDs.removeAll()
                self.managedProcesses.removeAll()
                self.legacyRuleBundleIDsNeedingDefaultBaseline.removeAll()
                self.legacyPendingRestoreBundleIDs.removeAll()
                self.lastKnownFrontmostBundleID = nil
                self.lastKnownFrontmostDate = nil
                self.trackedBundleIDs.removeAll()
                reply(nil)
            } catch {
                reply("清除后台规则失败：\(error.localizedDescription)")
            }
        }
    }

    func fetchHistory(reply: @escaping (Data?, String?) -> Void) {
        rulesQueue.async {
            do {
                let nowSeconds = Int64(Date().timeIntervalSince1970)
                self.historyBuckets = UsageHistoryCodec.pruning(
                    buckets: self.historyBuckets,
                    nowSeconds: nowSeconds
                )
                let report = UsageReport(
                    buckets: self.historyBuckets,
                    windowStats: UsageHistoryCodec.windowStats(
                        buckets: self.historyBuckets,
                        windowMinutes: 15,
                        nowSeconds: nowSeconds
                    )
                )
                let payload = try JSONEncoder().encode(
                    FetchHistoryPayload(
                        formatVersion: 1,
                        report: report,
                        retrievedAt: Date()
                    )
                )
                reply(payload, nil)
            } catch {
                reply(nil, "读取用量历史失败：\(error.localizedDescription)")
            }
        }
    }

    private func loadRules() {
        guard let data = try? Data(contentsOf: rulesURL),
              let result = try? BackgroundRuleStateCodec.decode(data) else { return }
        rules = result.state.rules.reduce(into: [String: BackgroundRule]()) {
            $0[$1.bundleIdentifier] = $1
        }
        pendingRestoreBundleIDs = Set(result.state.pendingRestoreBundleIdentifiers)
        managedProcesses = Dictionary(
            result.state.managedProcesses.map { ($0.pid, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        legacyRuleBundleIDsNeedingDefaultBaseline = Set(
            result.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline
        )
        legacyPendingRestoreBundleIDs = Set(
            result.state.legacyPendingRestoreBundleIdentifiers
        )
        throttleStoppedPIDs = result.state.throttleStoppedPIDs
        trackedBundleIDs = Set(rules.keys)
        if result.migratedLegacyFormat {
            try? persistCurrentRuleState()
        }
    }

    private func loadGlobalSettings() {
        guard let data = try? Data(contentsOf: settingsURL),
              let settings = try? JSONDecoder().decode(BackgroundGlobalSettings.self, from: data) else { return }
        globalSettings = settings
    }

    private func restorePersistedThrottleStops() {
        guard !throttleStoppedPIDs.isEmpty else { return }
        currentlyStoppedPIDs = Set(throttleStoppedPIDs)
        let previous = throttleStoppedPIDs
        for pid in previous {
            if isCurrentManagedIdentity(pid), kill(pid, SIGCONT) != 0, errno != ESRCH {
                continue
            }
            currentlyStoppedPIDs.remove(pid)
            throttleStoppedPIDs.removeAll { $0 == pid }
        }
        if throttleStoppedPIDs != previous { try? persistCurrentRuleState() }
    }

    /// 启动时恢复 24h 历史（幂等：解码→裁剪→按 key 去重合并，重启不重复计数）。
    private func loadHistory() {
        guard let data = try? Data(contentsOf: historyURL),
              let file = try? UsageHistoryCodec.decode(data) else { return }
        let nowSeconds = Int64(Date().timeIntervalSince1970)
        let pruned = UsageHistoryCodec.pruning(buckets: file.buckets, nowSeconds: nowSeconds)
        let unique = Dictionary(
            grouping: pruned,
            by: { "\($0.bundleIdentifier)#\($0.minuteTimestampSeconds)" }
        ).map { pair in
            let merged = pair.value.reduce(UsageBucket(
                bundleIdentifier: pair.value[0].bundleIdentifier,
                minuteTimestampSeconds: pair.value[0].minuteTimestampSeconds,
                averageCPUPercent: 0,
                maximumCPUPercent: 0,
                averageThreadCount: 0,
                maximumThreadCount: 0,
                averageMemoryMB: 0,
                sampleCount: 0,
                foregroundSampleCount: 0
            )) { current, other in
                let totalCount = current.sampleCount + other.sampleCount
                guard totalCount > 0 else { return current }
                return UsageBucket(
                    bundleIdentifier: current.bundleIdentifier,
                    minuteTimestampSeconds: current.minuteTimestampSeconds,
                    averageCPUPercent: (current.averageCPUPercent * Double(current.sampleCount)
                        + other.averageCPUPercent * Double(other.sampleCount)) / Double(totalCount),
                    maximumCPUPercent: max(current.maximumCPUPercent, other.maximumCPUPercent),
                    averageThreadCount: (current.averageThreadCount * Double(current.sampleCount)
                        + other.averageThreadCount * Double(other.sampleCount)) / Double(totalCount),
                    maximumThreadCount: max(current.maximumThreadCount, other.maximumThreadCount),
                    averageMemoryMB: (current.averageMemoryMB * Double(current.sampleCount)
                        + other.averageMemoryMB * Double(other.sampleCount)) / Double(totalCount),
                    sampleCount: totalCount,
                    foregroundSampleCount: current.foregroundSampleCount + other.foregroundSampleCount
                )
            }
            return merged
        }
        historyBuckets = unique.sorted {
            if $0.bundleIdentifier != $1.bundleIdentifier { return $0.bundleIdentifier < $1.bundleIdentifier }
            return $0.minuteTimestampSeconds < $1.minuteTimestampSeconds
        }
    }

    private func writeRuleState(
        rules: [BackgroundRule],
        pendingRestoreBundleIDs: Set<String>,
        managedProcesses: [BackgroundManagedProcess],
        legacyRuleBundleIDs: Set<String>? = nil,
        legacyPendingRestoreBundleIDs: Set<String>? = nil,
        throttleStoppedPIDs: [Int32]? = nil
    ) throws {
        try FileManager.default.createDirectory(
            at: rulesURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let state = BackgroundRuleState(
            rules: rules.sorted { $0.bundleIdentifier < $1.bundleIdentifier },
            pendingRestoreBundleIdentifiers: pendingRestoreBundleIDs.sorted(),
            managedProcesses: managedProcesses.sorted { $0.pid < $1.pid },
            legacyRuleBundleIdentifiersNeedingDefaultBaseline:
                (legacyRuleBundleIDs ?? legacyRuleBundleIDsNeedingDefaultBaseline).sorted(),
            legacyPendingRestoreBundleIdentifiers:
                (legacyPendingRestoreBundleIDs ?? self.legacyPendingRestoreBundleIDs).sorted(),
            throttleStoppedPIDs: Array(
                Set((throttleStoppedPIDs ?? self.throttleStoppedPIDs).filter { $0 > 0 })
            ).sorted()
        )
        try JSONEncoder().encode(state).write(to: rulesURL, options: .atomic)
    }

    private func persistCurrentRuleState() throws {
        try writeRuleState(
            rules: Array(rules.values),
            pendingRestoreBundleIDs: pendingRestoreBundleIDs,
            managedProcesses: Array(managedProcesses.values)
        )
    }

    private func startRuleMonitor() {
        let timer = DispatchSource.makeTimerSource(queue: rulesQueue)
        timer.schedule(deadline: .now() + 1, repeating: 5)
        timer.setEventHandler { [weak self] in self?.runTick() }
        timer.resume()
        rulesTimer = timer
    }

    private func updateThrottleMonitor() {
        if throttlePlans.isEmpty {
            throttleTimer?.cancel()
            throttleTimer = nil
            throttleDutyCycleStates.removeAll(keepingCapacity: true)
            lastThrottleTickUptimeNanoseconds = nil
            resumeAllThrottledProcesses()
            return
        }
        guard throttleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: rulesQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.runThrottleTick() }
        timer.resume()
        throttleTimer = timer
    }

    /// 每个 5 秒 tick：规则轮询 + 历史采集共用一次进程枚举（不多枚举、不新增计时器）。
    private func runTick() {
        guard !rules.isEmpty || !pendingRestoreBundleIDs.isEmpty || !managedProcesses.isEmpty else {
            cpuSnapshots.removeAll(keepingCapacity: true)
            throttlePlans.removeAll()
            updateThrottleMonitor()
            return
        }
        let running = runningUserProcesses()
        applySavedRules(running: running)
        let now = Date()
        if now.timeIntervalSince(lastHistorySampleDate)
            >= Double(globalSettings.historySampleIntervalSeconds) {
            collectHistory(running: running, now: now)
            lastHistorySampleDate = now
        }
    }

    private func collectHistory(running: [RunningUserProcess], now: Date) {
        guard !trackedBundleIDs.isEmpty else {
            cpuSnapshots.removeAll(keepingCapacity: true)
            return
        }
        let timestamp = Int64(now.timeIntervalSince1970)
        let activePIDs = Set(running.map(\.pid))
        cpuSnapshots = cpuSnapshots.filter { activePIDs.contains($0.key) }

        let perProcess = running.compactMap { process -> PerProcessUsageSample? in
            guard let bundleID = process.bundleIdentifier,
                  trackedBundleIDs.contains(bundleID) else { return nil }
            let previous = cpuSnapshots[process.pid]
            let cpuPercent = HistoryCollector.cpuPercent(process: process, last: previous)
            cpuSnapshots[process.pid] = CPUSnapshot(
                pid: process.pid,
                startTimeSeconds: process.startTimeSeconds,
                cpuTimeSeconds: process.cpuTimeSeconds,
                sampleDate: process.sampleDate
            )
            return PerProcessUsageSample(
                pid: process.pid,
                bundleIdentifier: bundleID,
                timestampSeconds: timestamp,
                cpuPercent: cpuPercent,
                threadCount: process.threadCount,
                memoryMB: process.memoryMB
            )
        }
        guard !perProcess.isEmpty else { return }
        let frontmost = cachedFrontmostBundleIdentifier(now: now)
        let samples = UsageHistoryCodec.aggregated(
            perProcess: perProcess,
            frontmostBundleIdentifier: frontmost
        )
        historyBuckets = UsageHistoryCodec.merging(samples: samples, into: historyBuckets)
        historyBuckets = UsageHistoryCodec.pruning(buckets: historyBuckets, nowSeconds: timestamp)

        guard now.timeIntervalSince(lastHistoryWriteDate)
            >= Double(globalSettings.historyPersistIntervalSeconds) else { return }
        do {
            try FileManager.default.createDirectory(
                at: historyURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try UsageHistoryCodec.encode(UsageHistoryFile(buckets: historyBuckets))
            try data.write(to: historyURL, options: .atomic)
            lastHistoryWriteDate = now
        } catch {
            // 历史统计失败不能阻断规则应用；下一分钟自动重试。
        }
    }

    private func updateHighLoadState(now: Date) -> Bool {
        guard let percent = sampleSystemCPUPercent() else {
            highLoadBeganAt = nil
            return false
        }
        guard percent >= Double(globalSettings.highLoadCPUPercentThreshold) else {
            highLoadBeganAt = nil
            return false
        }
        if highLoadBeganAt == nil {
            highLoadBeganAt = now
        }
        return now.timeIntervalSince(highLoadBeganAt ?? now)
            >= Double(globalSettings.highLoadDurationSeconds)
    }

    private func sampleSystemCPUPercent() -> Double? {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = load.cpu_ticks
        let busy = UInt64(ticks.0) + UInt64(ticks.1) + UInt64(ticks.3)
        let total = busy + UInt64(ticks.2)
        defer { previousSystemCPUTicks = (busy, total) }
        guard let previous = previousSystemCPUTicks,
              busy >= previous.busy,
              total > previous.total else { return nil }
        return Double(busy - previous.busy) / Double(total - previous.total) * 100
    }

    private func isSessionIdle() -> Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool == true
    }

    private func runThrottleTick() {
        guard !throttlePlans.isEmpty else {
            resumeAllThrottledProcesses()
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedMilliseconds = lastThrottleTickUptimeNanoseconds.map {
            Int((now - $0) / 1_000_000)
        } ?? 100
        lastThrottleTickUptimeNanoseconds = now
        var stalePIDs: [Int32] = []
        var shouldStopByBundle: [String: Bool] = [:]
        for (pid, plan) in throttlePlans {
            guard let tracked = managedProcesses[pid],
                  let current = processIdentity(for: pid),
                  current.startTimeSeconds == tracked.startTimeSeconds else {
                continueThrottledProcess(pid)
                stalePIDs.append(pid)
                continue
            }
            let throttleKey = tracked.bundleIdentifier ?? "pid:\(pid)"
            let shouldStop: Bool
            if plan.shouldPause {
                shouldStop = true
                throttleDutyCycleStates.removeValue(forKey: throttleKey)
            } else if let limit = plan.cpuLimitPercent {
                if let sharedDecision = shouldStopByBundle[throttleKey] {
                    shouldStop = sharedDecision
                } else {
                    var state = throttleDutyCycleStates[throttleKey] ?? ThrottleDutyCycleState()
                    shouldStop = !state.shouldRun(
                        limitPercent: limit,
                        elapsedMilliseconds: elapsedMilliseconds
                    )
                    throttleDutyCycleStates[throttleKey] = state
                    shouldStopByBundle[throttleKey] = shouldStop
                }
            } else {
                shouldStop = false
                throttleDutyCycleStates.removeValue(forKey: throttleKey)
            }
            if shouldStop {
                stopThrottledProcess(pid)
            } else {
                continueThrottledProcess(pid)
            }
        }
        for pid in stalePIDs {
            throttlePlans.removeValue(forKey: pid)
        }
        let activeThrottleKeys = Set(throttlePlans.keys.compactMap { pid in
            managedProcesses[pid]?.bundleIdentifier ?? "pid:\(pid)"
        })
        throttleDutyCycleStates = throttleDutyCycleStates.filter { activeThrottleKeys.contains($0.key) }
        reconcileStoppedProcesses()
    }

    private func stopThrottledProcess(_ pid: Int32) {
        guard !currentlyStoppedPIDs.contains(pid) else { return }
        if !throttleStoppedPIDs.contains(pid) {
            throttleStoppedPIDs.append(pid)
            do {
                try persistCurrentRuleState()
            } catch {
                throttleStoppedPIDs.removeAll { $0 == pid }
                return
            }
        }
        guard kill(pid, SIGSTOP) == 0 else {
            if errno == ESRCH {
                throttleStoppedPIDs.removeAll { $0 == pid }
                try? persistCurrentRuleState()
            }
            return
        }
        currentlyStoppedPIDs.insert(pid)
    }

    private func continueThrottledProcess(_ pid: Int32) {
        guard throttleStoppedPIDs.contains(pid) else { return }
        if isCurrentManagedIdentity(pid) {
            if currentlyStoppedPIDs.contains(pid), kill(pid, SIGCONT) != 0, errno != ESRCH {
                return
            }
        }
        currentlyStoppedPIDs.remove(pid)
        if throttlePlans[pid] == nil {
            throttleStoppedPIDs.removeAll { $0 == pid }
            try? persistCurrentRuleState()
        }
    }

    private func reconcileStoppedProcesses() {
        let desiredPIDs = Set(throttlePlans.keys)
        for pid in throttleStoppedPIDs where !desiredPIDs.contains(pid) {
            continueThrottledProcess(pid)
        }
    }

    private func resumeAllThrottledProcesses() {
        let previous = throttleStoppedPIDs
        for pid in previous {
            if isCurrentManagedIdentity(pid),
               currentlyStoppedPIDs.contains(pid),
               kill(pid, SIGCONT) != 0,
               errno != ESRCH {
                continue
            }
            currentlyStoppedPIDs.remove(pid)
            throttleStoppedPIDs.removeAll { $0 == pid }
        }
        if throttleStoppedPIDs != previous { try? persistCurrentRuleState() }
    }

    private func isCurrentManagedIdentity(_ pid: Int32) -> Bool {
        guard let tracked = managedProcesses[pid],
              let current = processIdentity(for: pid) else { return false }
        return current.startTimeSeconds == tracked.startTimeSeconds
    }

    private func cachedFrontmostBundleIdentifier(now: Date) -> String? {
        if now.timeIntervalSince(lastFrontmostQueryDate) < 30 {
            return frontmostCache?.bundleID
        }
        lastFrontmostQueryDate = now
        let detected = frontmostBundleIdentifier()
        frontmostCache = (detected, now)
        return detected
    }

    private func applySavedRules(running: [RunningUserProcess]) {
        guard !rules.isEmpty || !pendingRestoreBundleIDs.isEmpty || !managedProcesses.isEmpty else { return }
        if rules.isEmpty && pendingRestoreBundleIDs.isEmpty {
            let stalePIDs = managedProcesses.compactMap { pid, tracked -> Int32? in
                guard let current = processIdentity(for: pid),
                      current.startTimeSeconds == tracked.startTimeSeconds else { return pid }
                return nil
            }
            if !stalePIDs.isEmpty {
                for pid in stalePIDs {
                    managedProcesses.removeValue(forKey: pid)
                    appliedModes.removeValue(forKey: pid)
                    lastAppliedDates.removeValue(forKey: pid)
                }
                try? persistCurrentRuleState()
            }
            return
        }
        let runningByPID = Dictionary(uniqueKeysWithValues: running.map { ($0.pid, $0) })
        let activePIDs = Set(running.map(\.pid))
        appliedModes = appliedModes.filter { activePIDs.contains($0.key) }
        lastAppliedDates = lastAppliedDates.filter { activePIDs.contains($0.key) }
        let staleManagedPIDs = managedProcesses.compactMap { pid, tracked -> Int32? in
            guard let runningProcess = runningByPID[pid],
                  runningProcess.startTimeSeconds == tracked.startTimeSeconds else { return pid }
            return nil
        }
        if !staleManagedPIDs.isEmpty {
            for pid in staleManagedPIDs {
                managedProcesses.removeValue(forKey: pid)
            }
            try? persistCurrentRuleState()
        }

        let relevantBundleIDs = Set(rules.keys).union(pendingRestoreBundleIDs)
        let associations = processAssociations(
            in: running,
            bundleIdentifiers: relevantBundleIDs
        )
        retryPendingRestores(in: running, associations: associations)
        guard !rules.isEmpty else {
            throttlePlans.removeAll()
            updateThrottleMonitor()
            return
        }

        let hasForegroundSensitiveRules = rules.values.contains {
            $0.restoreWhenFrontmost || $0.mode == BackgroundRule.backgroundPauseMode
        }
        if hasForegroundSensitiveRules {
            if let detected = frontmostBundleIdentifier() {
                lastKnownFrontmostBundleID = detected
                lastKnownFrontmostDate = Date()
                frontmostCache = (detected, Date())
                lastFrontmostQueryDate = Date()
            } else {
                lastKnownFrontmostBundleID = nil
                lastKnownFrontmostDate = nil
                frontmostCache = (nil, Date())
                lastFrontmostQueryDate = Date()
            }
        } else {
            lastKnownFrontmostBundleID = nil
            lastKnownFrontmostDate = nil
        }

        let highLoadActive = updateHighLoadState(now: Date())
        let thermalPressureActive = globalSettings.thermalLinkageEnabled
            && ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let idleDeepLimitActive = globalSettings.idleDeepLimitEnabled
            && (appReportedIdle || isSessionIdle())
        var newThrottlePlans: [Int32: BackgroundThrottlePlan] = [:]

        for process in running {
            guard let association = associations[process.pid],
                  let rule = rules[association.bundleIdentifier] else { continue }
            let plannedMode = BackgroundRulePlanner.desiredMode(
                for: rule,
                context: BackgroundRulePlanner.Context(
                    frontmostBundleIdentifier: lastKnownFrontmostBundleID,
                    highLoadActive: highLoadActive
                )
            )
            let desiredMode = idleDeepLimitActive ? BackgroundRule.efficiencyMode : plannedMode
            let tracked = validManagedProcess(for: process)

            if desiredMode == "automatic" {
                // 从未被芯控修改过的前台进程保持原样，避免把用户原有 NI 强制改成 0。
                guard tracked != nil || association.inheritedManagedPolicy else { continue }
                let originalNice = tracked?.originalNice ?? association.originalNice
                let needsRestore = appliedModes[process.pid] != desiredMode
                    || process.niceValue != originalNice
                    || Date().timeIntervalSince(lastAppliedDates[process.pid] ?? .distantPast) >= 60
                guard needsRestore else { continue }
                var restoreState = tracked
                if restoreState == nil {
                    let inheritedState = managedProcess(
                        from: process,
                        bundleIdentifier: association.bundleIdentifier,
                        originalNice: association.originalNice
                    )
                    managedProcesses[process.pid] = inheritedState
                    do {
                        try persistCurrentRuleState()
                        restoreState = inheritedState
                    } catch {
                        managedProcesses.removeValue(forKey: process.pid)
                        continue
                    }
                }
                guard let restoreState else { continue }
                do {
                    try restoreManagedProcess(restoreState, pid: process.pid)
                    appliedModes[process.pid] = desiredMode
                    lastAppliedDates[process.pid] = Date()
                    managedProcesses.removeValue(forKey: process.pid)
                    try? persistCurrentRuleState()
                } catch {
                    // 进程可能在枚举后立即退出，下一轮会自动清理。
                }
                continue
            }

            let throttlePlan = BackgroundThrottlePlanner.plan(
                mode: desiredMode,
                cpuLimitPercent: rule.cpuLimitPercent,
                thermalPressureActive: thermalPressureActive,
                idleDeepLimitActive: idleDeepLimitActive
            )
            if throttlePlan.shouldPause || throttlePlan.cpuLimitPercent != nil {
                newThrottlePlans[process.pid] = throttlePlan
            }

            let identity = managedProcess(
                from: process,
                bundleIdentifier: association.bundleIdentifier,
                originalNice: tracked?.originalNice ?? association.originalNice
            )
            let targetNice: Int32 = thermalPressureActive ? 15 : 10
            let needsRepair = appliedModes[process.pid] != desiredMode
                || process.niceValue != targetNice
                || tracked != identity
                || Date().timeIntervalSince(lastAppliedDates[process.pid] ?? .distantPast) >= 60
            guard needsRepair else { continue }

            if tracked != identity {
                managedProcesses[process.pid] = identity
                do {
                    // 先落盘原始状态，再修改进程；即使服务或电脑随后异常退出也能恢复。
                    try persistCurrentRuleState()
                } catch {
                    managedProcesses[process.pid] = tracked
                    continue
                }
            }
            do {
                try applyMode(desiredMode, to: process.pid, efficiencyNice: targetNice)
                appliedModes[process.pid] = desiredMode
                lastAppliedDates[process.pid] = Date()
            } catch {
                // 进程可能在枚举后立即退出，下一轮会自动清理。
            }
        }

        let completedLegacyBundleIDs = legacyRuleBundleIDsNeedingDefaultBaseline.filter { bundleID in
            let matching = running.filter {
                associations[$0.pid]?.bundleIdentifier == bundleID
            }
            return !matching.isEmpty && matching.allSatisfy {
                validManagedProcess(for: $0) != nil
            }
        }
        if !completedLegacyBundleIDs.isEmpty {
            legacyRuleBundleIDsNeedingDefaultBaseline.subtract(completedLegacyBundleIDs)
            try? persistCurrentRuleState()
        }
        throttlePlans = newThrottlePlans
        let activeThrottleKeys = Set(newThrottlePlans.keys.compactMap { pid in
            managedProcesses[pid]?.bundleIdentifier ?? "pid:\(pid)"
        })
        throttleDutyCycleStates = throttleDutyCycleStates.filter { activeThrottleKeys.contains($0.key) }
        updateThrottleMonitor()
        reconcileStoppedProcesses()
    }

    private func retryPendingRestores(
        in running: [RunningUserProcess],
        associations: [Int32: ProcessAssociation]
    ) {
        var stateChanged = false
        for bundleID in Array(pendingRestoreBundleIDs) {
            let matching = running.filter { process in
                associations[process.pid]?.bundleIdentifier == bundleID
            }
            guard !matching.isEmpty else {
                pendingRestoreBundleIDs.remove(bundleID)
                legacyPendingRestoreBundleIDs.remove(bundleID)
                stateChanged = true
                continue
            }
            var newlyTrackedPIDs: [Int32] = []
            for process in matching {
                guard validManagedProcess(for: process) == nil,
                      let association = associations[process.pid],
                      association.inheritedManagedPolicy else { continue }
                managedProcesses[process.pid] = managedProcess(
                    from: process,
                    bundleIdentifier: association.bundleIdentifier,
                    originalNice: association.originalNice
                )
                newlyTrackedPIDs.append(process.pid)
            }
            if !newlyTrackedPIDs.isEmpty {
                do {
                    try persistCurrentRuleState()
                } catch {
                    for pid in newlyTrackedPIDs { managedProcesses.removeValue(forKey: pid) }
                    continue
                }
            }
            var allRestored = true
            var restoredPIDs: [Int32] = []
            for process in matching {
                do {
                    if let tracked = validManagedProcess(for: process) {
                        try restoreManagedProcess(tracked, pid: process.pid)
                    } else if let association = associations[process.pid],
                              association.inheritedManagedPolicy {
                        try restoreProcessPolicy(
                            pid: process.pid,
                            originalNice: association.originalNice
                        )
                    } else if legacyPendingRestoreBundleIDs.contains(bundleID) {
                        // 旧版状态没有原始 NI，只能恢复为系统常用基线 0。
                        try applyMode("automatic", to: process.pid)
                    }
                    appliedModes.removeValue(forKey: process.pid)
                    lastAppliedDates.removeValue(forKey: process.pid)
                    restoredPIDs.append(process.pid)
                } catch {
                    allRestored = false
                }
            }
            if allRestored {
                for pid in restoredPIDs {
                    managedProcesses.removeValue(forKey: pid)
                }
                pendingRestoreBundleIDs.remove(bundleID)
                legacyPendingRestoreBundleIDs.remove(bundleID)
                stateChanged = true
            }
        }
        if stateChanged {
            try? persistCurrentRuleState()
        }
    }

    private func validManagedProcess(for process: RunningUserProcess) -> BackgroundManagedProcess? {
        guard let tracked = managedProcesses[process.pid],
              tracked.startTimeSeconds == process.startTimeSeconds else { return nil }
        return tracked
    }

    private func managedProcess(
        from process: RunningUserProcess,
        bundleIdentifier: String?,
        originalNice: Int32
    ) -> BackgroundManagedProcess {
        BackgroundManagedProcess(
            pid: process.pid,
            bundleIdentifier: bundleIdentifier,
            startTimeSeconds: process.startTimeSeconds,
            parentPID: process.parentPID,
            processGroupID: process.processGroupID,
            originalNice: originalNice
        )
    }

    private func restoreManagedProcess(_ process: BackgroundManagedProcess, pid: Int32) throws {
        try restoreProcessPolicy(pid: pid, originalNice: process.originalNice)
    }

    private func restoreProcessPolicy(pid: Int32, originalNice: Int32) throws {
        continueThrottledProcess(pid)
        _ = try run(executable: "/usr/sbin/taskpolicy", arguments: ["-B", "-p", String(pid)])
        _ = try run(
            executable: "/usr/bin/renice",
            arguments: [String(originalNice), "-p", String(pid)]
        )
    }

    private func processAssociations(
        in running: [RunningUserProcess],
        bundleIdentifiers: Set<String>
    ) -> [Int32: ProcessAssociation] {
        guard !bundleIdentifiers.isEmpty else { return [:] }
        var associations: [Int32: ProcessAssociation] = [:]
        let runningByPID = Dictionary(uniqueKeysWithValues: running.map { ($0.pid, $0) })

        // 已记录的 PID + 启动时间是最可靠的身份；它也覆盖已脱离 .app 路径的子进程。
        for process in running {
            if let tracked = validManagedProcess(for: process),
               let bundleID = tracked.bundleIdentifier,
               bundleIdentifiers.contains(bundleID) {
                associations[process.pid] = ProcessAssociation(
                    bundleIdentifier: bundleID,
                    originalNice: tracked.originalNice,
                    inheritedManagedPolicy: true
                )
            }
        }

        func propagateKnownAssociations() {
            // 先沿父子关系传播，再用无歧义进程组补足已经 reparent 的后台子进程。
            var changed = true
            while changed {
                changed = false
                let groupCandidates = Dictionary(grouping: associations.keys.compactMap { pid -> (Int32, Int32, ProcessAssociation)? in
                    guard let process = runningByPID[pid],
                          process.processGroupID > 1,
                          let association = associations[pid] else { return nil }
                    return (process.processGroupID, pid, association)
                }, by: { $0.0 })

                for process in running where associations[process.pid] == nil {
                    if let parent = associations[process.parentPID],
                       process.bundleIdentifier == nil
                        || process.bundleIdentifier == parent.bundleIdentifier {
                        associations[process.pid] = ProcessAssociation(
                            bundleIdentifier: parent.bundleIdentifier,
                            originalNice: parent.inheritedManagedPolicy
                                ? parent.originalNice
                                : process.niceValue,
                            inheritedManagedPolicy: parent.inheritedManagedPolicy
                        )
                        changed = true
                        continue
                    }
                    guard process.processGroupID > 1,
                          let candidates = groupCandidates[process.processGroupID] else { continue }
                    let bundleIDs = Set(candidates.map { $0.2.bundleIdentifier })
                    guard bundleIDs.count == 1,
                          let bundleID = bundleIDs.first,
                          process.bundleIdentifier == nil
                            || process.bundleIdentifier == bundleID else { continue }
                    let managedCandidates = candidates.filter { $0.2.inheritedManagedPolicy }
                    let preferredPool = managedCandidates.isEmpty ? candidates : managedCandidates
                    let preferred = preferredPool.first(where: { $0.1 == process.processGroupID })
                        ?? preferredPool.min(by: { $0.1 < $1.1 })
                    if let preferred {
                        associations[process.pid] = ProcessAssociation(
                            bundleIdentifier: preferred.2.bundleIdentifier,
                            originalNice: preferred.2.inheritedManagedPolicy
                                ? preferred.2.originalNice
                                : process.niceValue,
                            inheritedManagedPolicy: preferred.2.inheritedManagedPolicy
                        )
                        changed = true
                    }
                }
            }
        }

        // 先从已管理根传播，捕获尚未来得及落盘、但已继承节能状态的子进程。
        propagateKnownAssociations()

        // 剩余直接位于目标 .app 内的进程作为尚未修改的根节点。
        for process in running {
            guard associations[process.pid] == nil,
                  let bundleID = process.bundleIdentifier,
                  bundleIdentifiers.contains(bundleID) else { continue }
            let needsLegacyBaseline = legacyRuleBundleIDsNeedingDefaultBaseline.contains(bundleID)
                || legacyPendingRestoreBundleIDs.contains(bundleID)
            associations[process.pid] = ProcessAssociation(
                bundleIdentifier: bundleID,
                originalNice: needsLegacyBaseline ? 0 : process.niceValue,
                inheritedManagedPolicy: needsLegacyBaseline
            )
        }
        propagateKnownAssociations()
        return associations
    }

    private func frontmostBundleIdentifier() -> String? {
        let uid = consoleUserID()
        guard uid != 0,
              let frontData = try? run(
                executable: "/bin/launchctl",
                arguments: ["asuser", String(uid), "/usr/bin/lsappinfo", "front"]
              ),
              let asn = String(data: frontData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              asn.hasPrefix("ASN:") else { return nil }

        guard let infoData = try? run(
            executable: "/bin/launchctl",
            arguments: ["asuser", String(uid), "/usr/bin/lsappinfo", "info", "-only", "bundleid", asn]
        ), let info = String(data: infoData, encoding: .utf8) else { return nil }

        let marker = "\"CFBundleIdentifier\"=\""
        guard let start = info.range(of: marker)?.upperBound,
              let end = info[start...].firstIndex(of: "\"") else { return nil }
        return String(info[start..<end])
    }

    private func runningUserProcesses() -> [RunningUserProcess] {
        let consoleUID = consoleUserID()
        let capacity = max(1, Int(proc_listallpids(nil, 0)))
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { return [] }

        return pids.prefix(Int(count)).compactMap {
            processIdentity(for: $0, expectedUserID: consoleUID)
        }
    }

    private func processIdentity(
        for pid: Int32,
        expectedUserID: uid_t? = nil
    ) -> RunningUserProcess? {
        guard pid > 1, kill(pid, 0) == 0 else { return nil }
        var info = proc_bsdinfo()
        let infoSize = MemoryLayout<proc_bsdinfo>.stride
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(infoSize)) == infoSize else { return nil }

        var pathBuffer = [CChar](repeating: 0, count: 4 * 1024)
        let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        let path = pathLength > 0 ? String(cString: pathBuffer) : ""
        let trustedVM = VMwareProcessPolicy.isVirtualMachineExecutable(path)
            && VMwareProcessPolicy.isTrustedVirtualMachine(pid: pid, path: path)
        guard info.pbi_uid == (expectedUserID ?? consoleUserID())
            || (info.pbi_uid == 0 && trustedVM) else { return nil }
        let bundleID: String?
        if trustedVM {
            bundleID = VMwareProcessPolicy.bundleIdentifier
        } else if pathLength > 0 {
            bundleID = bundleIdentifier(forExecutablePath: path)
        } else {
            bundleID = nil
        }
        // 只有规则命中的受管 bundle 才读取 PROC_PIDTASKINFO；无规则时保持原有枚举成本。
        let now = Date()
        var cpuTime = 0.0
        var threadCount = 0
        var memoryMB = 0.0
        if let bundleID, trackedBundleIDs.contains(bundleID) {
            var taskInfo = proc_taskinfo()
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, Int32(MemoryLayout<proc_taskinfo>.stride))
                == MemoryLayout<proc_taskinfo>.stride {
                cpuTime = Double(taskInfo.pti_total_user + taskInfo.pti_total_system) / 1_000_000_000
                threadCount = Int(taskInfo.pti_threadnum)
                memoryMB = Double(taskInfo.pti_resident_size) / 1_048_576
            }
        }
        return RunningUserProcess(
            pid: pid,
            bundleIdentifier: bundleID,
            startTimeSeconds: UInt64(info.pbi_start_tvsec),
            parentPID: Int32(info.pbi_ppid),
            processGroupID: Int32(info.pbi_pgid),
            niceValue: Int32(info.pbi_nice),
            cpuTimeSeconds: cpuTime,
            sampleDate: now,
            threadCount: threadCount,
            memoryMB: memoryMB
        )
    }

    private func bundleIdentifier(forExecutablePath path: String) -> String? {
        ApplicationOwnership.bundleIdentifier(forExecutable: path)
    }

    private func applyMode(_ mode: String, to pid: Int32, efficiencyNice: Int32 = 10) throws {
        switch mode {
        case BackgroundRule.efficiencyMode, BackgroundRule.backgroundPauseMode:
            _ = try run(executable: "/usr/sbin/taskpolicy", arguments: ["-b", "-p", String(pid)])
            _ = try run(
                executable: "/usr/bin/renice",
                arguments: [String(efficiencyNice), "-p", String(pid)]
            )
        case "automatic", "performance":
            continueThrottledProcess(pid)
            _ = try run(executable: "/usr/sbin/taskpolicy", arguments: ["-B", "-p", String(pid)])
            _ = try run(executable: "/usr/bin/renice", arguments: ["0", "-p", String(pid)])
        default:
            throw HelperError.invalidMode
        }
    }

    private func validatedUserProcessIDs(_ values: [NSNumber]) -> [Int32] {
        values.map(\.int32Value).filter { processIdentity(for: $0) != nil }
    }

    private func consoleUserID() -> uid_t {
        var uid: uid_t = 0
        var gid: gid_t = 0
        if let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) {
            _ = name
        }
        return uid
    }

    private func run(executable: String, arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errorData = errors.fileHandleForReading.readDataToEndOfFile()
            let detail = String(data: errorData, encoding: .utf8) ?? "未知错误"
            throw HelperError.commandFailed(detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }
}

private enum HelperError: LocalizedError {
    case invalidMode
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidMode: "无效的调度模式。"
        case .commandFailed(let detail): detail
        }
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service = HelperService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard isTrustedClient(connection) else { return false }
        connection.exportedInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }

    private func isTrustedClient(_ connection: NSXPCConnection) -> Bool {
        var pathBuffer = [CChar](repeating: 0, count: 4 * 1024)
        guard proc_pidpath(
            connection.processIdentifier,
            &pathBuffer,
            UInt32(pathBuffer.count)
        ) > 0 else { return false }
        let clientPath = URL(fileURLWithPath: String(cString: pathBuffer)).standardizedFileURL.path
        guard clientPath == "/Applications/芯控.app/Contents/MacOS/CorePilot" else { return false }
        guard let expectedRequirement = try? String(
            contentsOf: service.authorizedClientRequirementURL,
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines) else { return false }

        let attributes = [
            kSecGuestAttributePid as String: NSNumber(value: connection.processIdentifier)
        ] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return false }

        var identifierRequirement: SecRequirement?
        guard SecRequirementCreateWithString(
            "identifier \"com.tansuo.CorePilot\"" as CFString,
            [],
            &identifierRequirement
        ) == errSecSuccess,
              let identifierRequirement,
              SecCodeCheckValidity(code, [], identifierRequirement) == errSecSuccess else { return false }

        var installedRequirement: SecRequirement?
        guard SecRequirementCreateWithString(
            expectedRequirement as CFString,
            [],
            &installedRequirement
        ) == errSecSuccess,
              let installedRequirement else { return false }
        return SecCodeCheckValidity(code, [], installedRequirement) == errSecSuccess
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: corePilotHelperMachService)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
