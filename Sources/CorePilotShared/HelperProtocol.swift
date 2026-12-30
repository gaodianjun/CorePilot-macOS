import Foundation

public let corePilotHelperMachService = "com.tansuo.CorePilot.helper"
public let corePilotHelperPlistName = "com.tansuo.CorePilot.helper.plist"

@objc public protocol CorePilotHelperProtocol {
    func ping(reply: @escaping (Bool) -> Void)

    func sampleCoreUsage(
        processIDs: [NSNumber],
        intervalMilliseconds: Int,
        reply: @escaping (Data?, String?) -> Void
    )

    func applyPolicy(
        mode: String,
        processIDs: [NSNumber],
        reply: @escaping (String?) -> Void
    )

    func updateRules(
        encodedRules: Data,
        reply: @escaping (String?) -> Void
    )

    func updateGlobalSettings(
        encodedSettings: Data,
        reply: @escaping (String?) -> Void
    )

    func fetchGlobalSettings(reply: @escaping (Data?, String?) -> Void)

    func updateIdleState(isIdle: Bool, reply: @escaping (String?) -> Void)

    func sampleSensors(
        encodedRequest: Data,
        reply: @escaping (Data?, String?) -> Void
    )

    func clearRulesAndRestore(reply: @escaping (String?) -> Void)

    /// 返回用量历史（24h 分钟桶 + 15 分钟窗口统计）；旧版 helper 无此方法，
    /// 调用方捕获「method not found」后走降级提示，不会崩溃。
    func fetchHistory(reply: @escaping (Data?, String?) -> Void)
}

public struct BackgroundRule: Codable, Hashable, Sendable {
    public static let efficiencyMode = "efficiency"
    public static let backgroundPauseMode = "backgroundPause"

    public let bundleIdentifier: String
    public let mode: String
    public let restoreWhenFrontmost: Bool
    /// 受管后台进程的 CPU 用量上限（1–70）；nil 表示不限流。
    public let cpuLimitPercent: Int?
    /// 规则触发模式：always 常规生效；onHighLoad 仅系统高负载持续触发后生效。
    public let triggerMode: String

    public init(
        bundleIdentifier: String,
        mode: String,
        restoreWhenFrontmost: Bool = false,
        cpuLimitPercent: Int? = nil,
        triggerMode: String = BackgroundRule.alwaysTrigger
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.mode = mode
        self.restoreWhenFrontmost = restoreWhenFrontmost
        self.cpuLimitPercent = cpuLimitPercent
        self.triggerMode = triggerMode
    }

    public static let alwaysTrigger = "always"
    public static let onHighLoadTrigger = "onHighLoad"
    public static let cpuLimitRange: ClosedRange<Int> = 1...70

    public static func clampedCPULimit(_ value: Int) -> Int {
        min(cpuLimitRange.upperBound, max(cpuLimitRange.lowerBound, value))
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier, mode, restoreWhenFrontmost, cpuLimitPercent, triggerMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        let decodedMode = try container.decode(String.self, forKey: .mode)
        mode = decodedMode == Self.efficiencyMode || decodedMode == Self.backgroundPauseMode
            ? decodedMode
            : "automatic"
        restoreWhenFrontmost = try container.decodeIfPresent(Bool.self, forKey: .restoreWhenFrontmost) ?? false
        if let decodedLimit = try container.decodeIfPresent(Int.self, forKey: .cpuLimitPercent) {
            cpuLimitPercent = Self.clampedCPULimit(decodedLimit)
        } else {
            cpuLimitPercent = nil
        }
        let decodedTrigger = try container.decodeIfPresent(String.self, forKey: .triggerMode)
        triggerMode = decodedTrigger == Self.onHighLoadTrigger ? Self.onHighLoadTrigger : Self.alwaysTrigger
    }
}

public struct BackgroundManagedProcess: Codable, Hashable, Sendable {
    public let pid: Int32
    public let bundleIdentifier: String?
    public let startTimeSeconds: UInt64
    public let parentPID: Int32
    public let processGroupID: Int32
    public let originalNice: Int32

    public init(
        pid: Int32,
        bundleIdentifier: String?,
        startTimeSeconds: UInt64,
        parentPID: Int32 = 0,
        processGroupID: Int32 = 0,
        originalNice: Int32 = 0
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.startTimeSeconds = startTimeSeconds
        self.parentPID = parentPID
        self.processGroupID = processGroupID
        self.originalNice = originalNice
    }

    private enum CodingKeys: String, CodingKey {
        case pid, bundleIdentifier, startTimeSeconds, parentPID, processGroupID, originalNice
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pid = try container.decode(Int32.self, forKey: .pid)
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        startTimeSeconds = try container.decode(UInt64.self, forKey: .startTimeSeconds)
        parentPID = try container.decodeIfPresent(Int32.self, forKey: .parentPID) ?? 0
        processGroupID = try container.decodeIfPresent(Int32.self, forKey: .processGroupID) ?? 0
        originalNice = try container.decodeIfPresent(Int32.self, forKey: .originalNice) ?? 0
    }
}

public struct BackgroundRuleState: Codable, Hashable, Sendable {
    public static let currentFormatVersion = 3
    /// 早于该版本落盘的规则需要补默认基线处理（v1→v2 迁移语义，v3 字段为增量，不重触该逻辑）。
    public static let legacyBaselineMinimumFormatVersion = 2

    public let formatVersion: Int
    public let rules: [BackgroundRule]
    public let pendingRestoreBundleIdentifiers: [String]
    public let managedProcesses: [BackgroundManagedProcess]
    public let legacyRuleBundleIdentifiersNeedingDefaultBaseline: [String]
    public let legacyPendingRestoreBundleIdentifiers: [String]
    /// 当前被 SIGSTOP 限流的进程；随状态落盘，防止 helper 重启后进程被永久冻结。
    public let throttleStoppedPIDs: [Int32]

    public init(
        rules: [BackgroundRule],
        pendingRestoreBundleIdentifiers: [String],
        managedProcesses: [BackgroundManagedProcess] = [],
        legacyRuleBundleIdentifiersNeedingDefaultBaseline: [String] = [],
        legacyPendingRestoreBundleIdentifiers: [String] = [],
        throttleStoppedPIDs: [Int32] = [],
        formatVersion: Int = BackgroundRuleState.currentFormatVersion
    ) {
        self.formatVersion = formatVersion
        self.rules = rules
        self.pendingRestoreBundleIdentifiers = pendingRestoreBundleIdentifiers
        self.managedProcesses = managedProcesses
        self.legacyRuleBundleIdentifiersNeedingDefaultBaseline =
            legacyRuleBundleIdentifiersNeedingDefaultBaseline
        self.legacyPendingRestoreBundleIdentifiers = legacyPendingRestoreBundleIdentifiers
        self.throttleStoppedPIDs = throttleStoppedPIDs
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case rules, pendingRestoreBundleIdentifiers, managedProcesses
        case legacyRuleBundleIdentifiersNeedingDefaultBaseline
        case legacyPendingRestoreBundleIdentifiers
        case throttleStoppedPIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        rules = try container.decode([BackgroundRule].self, forKey: .rules)
        pendingRestoreBundleIdentifiers = try container.decodeIfPresent(
            [String].self,
            forKey: .pendingRestoreBundleIdentifiers
        ) ?? []
        managedProcesses = try container.decodeIfPresent(
            [BackgroundManagedProcess].self,
            forKey: .managedProcesses
        ) ?? []
        legacyRuleBundleIdentifiersNeedingDefaultBaseline = try container.decodeIfPresent(
            [String].self,
            forKey: .legacyRuleBundleIdentifiersNeedingDefaultBaseline
        ) ?? []
        legacyPendingRestoreBundleIdentifiers = try container.decodeIfPresent(
            [String].self,
            forKey: .legacyPendingRestoreBundleIdentifiers
        ) ?? []
        throttleStoppedPIDs = try container.decodeIfPresent(
            [Int32].self,
            forKey: .throttleStoppedPIDs
        ) ?? []
    }
}

public struct BackgroundRuleStateDecodeResult: Sendable {
    public let state: BackgroundRuleState
    public let migratedLegacyFormat: Bool
    public let wasLegacyRuleArray: Bool
}

public enum BackgroundRuleStateCodec {
    private struct LegacyRule: Decodable {
        let bundleIdentifier: String
        let mode: String
        let restoreWhenFrontmost: Bool?
    }

    public static func decode(_ data: Data) throws -> BackgroundRuleStateDecodeResult {
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(BackgroundRuleState.self, from: data) {
            return normalize(state, originallyLegacy: false)
        }

        let legacyRules = try decoder.decode([LegacyRule].self, from: data)
        let efficiencyRules = legacyRules.compactMap { rule -> BackgroundRule? in
            guard rule.mode == "efficiency", !rule.bundleIdentifier.isEmpty else { return nil }
            return BackgroundRule(
                bundleIdentifier: rule.bundleIdentifier,
                mode: "efficiency",
                restoreWhenFrontmost: rule.restoreWhenFrontmost ?? false
            )
        }
        let pending = legacyRules.compactMap { rule in
            rule.mode == "efficiency" || rule.bundleIdentifier.isEmpty
                ? nil
                : rule.bundleIdentifier
        }
        return normalize(
            BackgroundRuleState(
                rules: efficiencyRules,
                pendingRestoreBundleIdentifiers: pending,
                formatVersion: 1
            ),
            originallyLegacy: true
        )
    }

    private static func normalize(
        _ state: BackgroundRuleState,
        originallyLegacy: Bool
    ) -> BackgroundRuleStateDecodeResult {
        var byBundleIdentifier: [String: BackgroundRule] = [:]
        var pending = Set(state.pendingRestoreBundleIdentifiers.filter { !$0.isEmpty })
        for rule in state.rules where !rule.bundleIdentifier.isEmpty {
            if rule.mode == BackgroundRule.efficiencyMode || rule.mode == BackgroundRule.backgroundPauseMode {
                byBundleIdentifier[rule.bundleIdentifier] = rule
            } else {
                pending.insert(rule.bundleIdentifier)
            }
        }
        pending.subtract(byBundleIdentifier.keys)
        var legacyRules = Set(
            state.legacyRuleBundleIdentifiersNeedingDefaultBaseline.filter { !$0.isEmpty }
        )
        var legacyPending = Set(
            state.legacyPendingRestoreBundleIdentifiers.filter { !$0.isEmpty }
        )
        if originallyLegacy
            || state.formatVersion < BackgroundRuleState.legacyBaselineMinimumFormatVersion {
            legacyRules.formUnion(byBundleIdentifier.keys)
            legacyPending.formUnion(pending)
        }
        legacyRules.formIntersection(byBundleIdentifier.keys)
        legacyPending.formIntersection(pending)
        let normalized = BackgroundRuleState(
            rules: byBundleIdentifier.values.sorted {
                $0.bundleIdentifier < $1.bundleIdentifier
            },
            pendingRestoreBundleIdentifiers: pending.sorted(),
            managedProcesses: Dictionary(
                state.managedProcesses
                    .filter { $0.pid > 1 }
                    .map { ($0.pid, $0) },
                uniquingKeysWith: { _, latest in latest }
            ).values.sorted { $0.pid < $1.pid },
            legacyRuleBundleIdentifiersNeedingDefaultBaseline: legacyRules.sorted(),
            legacyPendingRestoreBundleIdentifiers: legacyPending.sorted(),
            throttleStoppedPIDs: Array(
                Set(state.throttleStoppedPIDs.filter { $0 > 0 })
            ).sorted()
        )
        return BackgroundRuleStateDecodeResult(
            state: normalized,
            migratedLegacyFormat: originallyLegacy || normalized != state,
            wasLegacyRuleArray: originallyLegacy
        )
    }
}

public struct BackgroundProcessIdentity: Hashable, Sendable {
    public let pid: Int32
    public let bundleIdentifier: String?

    public init(pid: Int32, bundleIdentifier: String?) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
    }
}

public enum BackgroundRulePlanner {
    /// 规则求值上下文：前台 bundle、系统高负载是否已持续触发。
    public struct Context: Sendable {
        public let frontmostBundleIdentifier: String?
        public let highLoadActive: Bool

        public init(frontmostBundleIdentifier: String?, highLoadActive: Bool = false) {
            self.frontmostBundleIdentifier = frontmostBundleIdentifier
            self.highLoadActive = highLoadActive
        }
    }

    public static func desiredMode(
        for rule: BackgroundRule,
        frontmostBundleIdentifier: String?
    ) -> String {
        desiredMode(
            for: rule,
            context: Context(frontmostBundleIdentifier: frontmostBundleIdentifier)
        )
    }

    public static func desiredMode(for rule: BackgroundRule, context: Context) -> String {
        guard rule.mode == BackgroundRule.efficiencyMode
            || rule.mode == BackgroundRule.backgroundPauseMode else { return "automatic" }
        // backgroundPause 会 SIGSTOP，前台进程绝不停，因此该档位强制带前台恢复语义。
        let restoresFrontmost = rule.mode == BackgroundRule.backgroundPauseMode || rule.restoreWhenFrontmost
        if restoresFrontmost {
            guard let frontmost = context.frontmostBundleIdentifier else { return "automatic" }
            if frontmost == rule.bundleIdentifier { return "automatic" }
        }
        if rule.triggerMode == BackgroundRule.onHighLoadTrigger, !context.highLoadActive {
            return "automatic"
        }
        return rule.mode
    }

    public static func assignments(
        rules: [String: String],
        processes: [BackgroundProcessIdentity],
        alreadyApplied: [Int32: String]
    ) -> [Int32: String] {
        var result: [Int32: String] = [:]
        for process in processes {
            guard let bundleID = process.bundleIdentifier,
                  let mode = rules[bundleID],
                  alreadyApplied[process.pid] != mode else { continue }
            result[process.pid] = mode
        }
        return result
    }
}

public struct BackgroundThrottlePlan: Hashable, Sendable {
    public let shouldPause: Bool
    public let cpuLimitPercent: Int?

    public init(shouldPause: Bool, cpuLimitPercent: Int?) {
        self.shouldPause = shouldPause
        self.cpuLimitPercent = cpuLimitPercent
    }
}

public struct ThrottleDutyCycleState: Hashable, Sendable {
    public private(set) var balancePercentMilliseconds: Int64
    public private(set) var wasRunning: Bool

    public init(balancePercentMilliseconds: Int64 = 0, wasRunning: Bool = false) {
        self.balancePercentMilliseconds = balancePercentMilliseconds
        self.wasRunning = wasRunning
    }

    public mutating func shouldRun(limitPercent: Int, elapsedMilliseconds: Int) -> Bool {
        let elapsed = Int64(max(0, min(elapsedMilliseconds, 60_000)))
        let limit = Int64(BackgroundRule.clampedCPULimit(limitPercent))
        balancePercentMilliseconds += elapsed * limit
        if wasRunning {
            balancePercentMilliseconds -= elapsed * 100
        }
        balancePercentMilliseconds = min(10_000, balancePercentMilliseconds)
        wasRunning = balancePercentMilliseconds > 0
        return wasRunning
    }
}

public enum BackgroundThrottlePlanner {
    public static func plan(
        mode: String,
        cpuLimitPercent: Int?,
        thermalPressureActive: Bool,
        idleDeepLimitActive: Bool
    ) -> BackgroundThrottlePlan {
        if mode == BackgroundRule.backgroundPauseMode {
            return BackgroundThrottlePlan(shouldPause: true, cpuLimitPercent: nil)
        }
        guard mode == BackgroundRule.efficiencyMode else {
            return BackgroundThrottlePlan(shouldPause: false, cpuLimitPercent: nil)
        }
        var candidates: [Int] = []
        if let cpuLimitPercent {
            candidates.append(BackgroundRule.clampedCPULimit(cpuLimitPercent))
        }
        if idleDeepLimitActive {
            candidates.append(15)
        }
        guard var effective = candidates.min() else {
            return BackgroundThrottlePlan(shouldPause: false, cpuLimitPercent: nil)
        }
        if thermalPressureActive {
            effective = max(
                BackgroundRule.cpuLimitRange.lowerBound,
                Int((Double(effective) * 0.75).rounded())
            )
        }
        return BackgroundThrottlePlan(shouldPause: false, cpuLimitPercent: effective)
    }
}

public struct CoreUsageSample: Codable, Hashable, Sendable, Identifiable {
    public let pid: Int32
    public let processName: String
    public let performanceTimeNanoseconds: UInt64
    public let efficiencyTimeNanoseconds: UInt64
    public let totalCPUTimeNanoseconds: UInt64
    public let clusterSwitches: UInt64
    public let timestamp: Date

    public var id: Int32 { pid }

    public var performancePercent: Double {
        guard totalCPUTimeNanoseconds > 0 else { return 0 }
        return min(100, Double(performanceTimeNanoseconds) / Double(totalCPUTimeNanoseconds) * 100)
    }

    public var efficiencyPercent: Double {
        guard totalCPUTimeNanoseconds > 0 else { return 0 }
        return min(100, Double(efficiencyTimeNanoseconds) / Double(totalCPUTimeNanoseconds) * 100)
    }

    public var hasMeaningfulActivity: Bool {
        totalCPUTimeNanoseconds >= 1_000_000
    }

    public init(
        pid: Int32,
        processName: String,
        performanceTimeNanoseconds: UInt64,
        efficiencyTimeNanoseconds: UInt64,
        totalCPUTimeNanoseconds: UInt64,
        clusterSwitches: UInt64,
        timestamp: Date
    ) {
        self.pid = pid
        self.processName = processName
        self.performanceTimeNanoseconds = performanceTimeNanoseconds
        self.efficiencyTimeNanoseconds = efficiencyTimeNanoseconds
        self.totalCPUTimeNanoseconds = totalCPUTimeNanoseconds
        self.clusterSwitches = clusterSwitches
        self.timestamp = timestamp
    }
}

public enum PowerMetricsParser {
    public static func parse(_ data: Data, filtering processIDs: Set<Int32>) throws -> [CoreUsageSample] {
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let root = plist as? [String: Any] else { return [] }
        let timestamp = root["timestamp"] as? Date ?? Date()
        let taskDictionaries = collectTaskDictionaries(in: root)

        return taskDictionaries.compactMap { task in
            guard let pidNumber = task["pid"] as? NSNumber else { return nil }
            let pid = pidNumber.int32Value
            guard processIDs.isEmpty || processIDs.contains(pid) else { return nil }

            let total = unsignedValue(task["cputime_ns"])
            let performance = min(total, unsignedValue(task["ptime_ns"]))
            let efficiency = total - performance
            return CoreUsageSample(
                pid: pid,
                processName: task["name"] as? String ?? "PID \(pid)",
                performanceTimeNanoseconds: performance,
                efficiencyTimeNanoseconds: efficiency,
                totalCPUTimeNanoseconds: total,
                clusterSwitches: unsignedValue(task["epswitches"]),
                timestamp: timestamp
            )
        }
    }

    private static func collectTaskDictionaries(in root: [String: Any]) -> [[String: Any]] {
        if let tasks = root["tasks"] as? [[String: Any]] { return tasks }
        var results: [[String: Any]] = []
        for value in root.values {
            if let dictionary = value as? [String: Any] {
                results.append(contentsOf: collectTaskDictionaries(in: dictionary))
            } else if let array = value as? [Any] {
                for element in array {
                    if let dictionary = element as? [String: Any] {
                        if dictionary["pid"] != nil && dictionary["cputime_ns"] != nil {
                            results.append(dictionary)
                        } else {
                            results.append(contentsOf: collectTaskDictionaries(in: dictionary))
                        }
                    }
                }
            }
        }
        return results
    }

    private static func unsignedValue(_ value: Any?) -> UInt64 {
        (value as? NSNumber)?.uint64Value ?? 0
    }
}
