import Foundation
import CorePilotShared

enum SchedulingMode: String, CaseIterable, Codable, Identifiable {
    case efficiency
    case backgroundPause
    case automatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .efficiency: "降速运行"
        case .backgroundPause: "退到后台暂停"
        case .automatic: "不限制（系统默认）"
        }
    }

    var shortTitle: String {
        switch self {
        case .efficiency: "降速"
        case .backgroundPause: "后台暂停"
        case .automatic: "默认"
        }
    }

    var symbol: String {
        switch self {
        case .efficiency: "leaf.fill"
        case .backgroundPause: "pause.circle.fill"
        case .automatic: "cpu"
        }
    }

    var explanation: String {
        switch self {
        case .efficiency:
            "应用继续运行，但降低调度优先级；可另设 CPU 上限。不能保证固定使用能效核。"
        case .backgroundPause:
            "应用在前台时正常运行，退到后台后完全暂停，回到前台自动恢复。网络连接和后台任务可能中断。"
        case .automatic:
            "删除芯控对该应用的自动规则，并恢复由 macOS 自主管理。"
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        // 0.3.x 的“性能”模式无法保证绑定性能核，升级后安全地恢复为系统自动。
        self = Self(rawValue: value) ?? .automatic
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct ManagedProcess: Identifiable, Hashable {
    let pid: Int32
    let name: String
    let bundleIdentifier: String?
    let executablePath: String
    let cpuPercent: Double
    let memoryMB: Double
    let niceValue: Int32
    var mode: SchedulingMode

    var id: Int32 { pid }
}

enum ProcessSortField: String, CaseIterable, Identifiable {
    case name
    case currentCPU
    case averageCPU
    case memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "名称"
        case .currentCPU: "当前 CPU"
        case .averageCPU: "15 分钟平均 CPU"
        case .memory: "内存"
        }
    }
}

enum SortDirection: String, CaseIterable, Identifiable {
    case ascending
    case descending

    var id: String { rawValue }
    var symbol: String { self == .ascending ? "arrow.up" : "arrow.down" }
    var title: String { self == .ascending ? "升序" : "降序" }
}

struct AppRule: Codable, Hashable, Identifiable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    let appName: String
    var mode: SchedulingMode
    var restoreWhenFrontmost: Bool
    var cpuLimitPercent: Int?
    var triggerMode: RuleTriggerMode

    var behaviorTitle: String {
        if mode == .backgroundPause { return "退到后台完全暂停" }
        return restoreWhenFrontmost ? "仅在后台降速" : "始终降速运行"
    }

    var behaviorDetail: String {
        if mode == .backgroundPause {
            return "前台正常运行；退到后台后 CPU 归零，回到前台自动恢复。"
        }
        let scope = restoreWhenFrontmost
            ? "前台恢复正常，只有退到后台后才降低调度优先级"
            : "前台和后台都会降低调度优先级"
        let limit = cpuLimitPercent.map { "，并将应用共享运行配额设为 \($0)%" } ?? "，不设置应用运行配额"
        return scope + limit + "。"
    }

    var triggerDetail: String {
        triggerMode == .onHighLoad
            ? "仅当系统总 CPU 持续超过全局阈值后生效"
            : "条件满足时持续生效"
    }

    init(
        bundleIdentifier: String,
        appName: String,
        mode: SchedulingMode,
        restoreWhenFrontmost: Bool = true,
        cpuLimitPercent: Int? = nil,
        triggerMode: RuleTriggerMode = .always
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.mode = mode
        self.restoreWhenFrontmost = restoreWhenFrontmost
        self.cpuLimitPercent = cpuLimitPercent.map(BackgroundRule.clampedCPULimit)
        self.triggerMode = triggerMode
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier, appName, mode, restoreWhenFrontmost, cpuLimitPercent, triggerMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        appName = try container.decode(String.self, forKey: .appName)
        mode = try container.decode(SchedulingMode.self, forKey: .mode)
        restoreWhenFrontmost = try container.decodeIfPresent(Bool.self, forKey: .restoreWhenFrontmost) ?? false
        cpuLimitPercent = try container.decodeIfPresent(Int.self, forKey: .cpuLimitPercent)
            .map(BackgroundRule.clampedCPULimit)
        triggerMode = try container.decodeIfPresent(RuleTriggerMode.self, forKey: .triggerMode) ?? .always
    }
}

enum RuleTriggerMode: String, CaseIterable, Codable, Identifiable {
    case always
    case onHighLoad

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: "始终生效"
        case .onHighLoad: "系统高负载时生效"
        }
    }
}

enum RuleBehavior: String, CaseIterable, Identifiable {
    case backgroundSlowdown
    case alwaysSlowdown
    case backgroundPause

    var id: String { rawValue }

    var title: String {
        switch self {
        case .backgroundSlowdown: "仅后台降速"
        case .alwaysSlowdown: "始终降速"
        case .backgroundPause: "后台暂停"
        }
    }

    init(rule: AppRule) {
        if rule.mode == .backgroundPause {
            self = .backgroundPause
        } else {
            self = rule.restoreWhenFrontmost ? .backgroundSlowdown : .alwaysSlowdown
        }
    }

    func applying(to rule: AppRule) -> AppRule {
        var updated = rule
        switch self {
        case .backgroundSlowdown:
            updated.mode = .efficiency
            updated.restoreWhenFrontmost = true
        case .alwaysSlowdown:
            updated.mode = .efficiency
            updated.restoreWhenFrontmost = false
        case .backgroundPause:
            updated.mode = .backgroundPause
            updated.restoreWhenFrontmost = true
        }
        return updated
    }
}

enum RecommendationAdoptionStrategy {
    case suggestedFieldsOnly
    case replaceEntireRule
}

enum BulkRecommendationMode {
    case newRulesOnly
    case updateExistingPreservingFields
}

struct BulkRecommendationSummary: Equatable {
    let availableCount: Int
    let newRuleCount: Int
    let existingRuleCount: Int
    let alreadyAdoptedCount: Int
    let skippedCount: Int
}

struct RuleProfile: Codable, Hashable, Identifiable {
    let id: UUID
    var name: String
    let createdAt: Date
    var rules: [AppRule]

    init(id: UUID = UUID(), name: String, createdAt: Date = Date(), rules: [AppRule]) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.rules = rules
    }
}

struct InstalledApplication: Identifiable, Hashable, Sendable {
    let bundleIdentifier: String
    let name: String
    let path: String
    let version: String
    var runningPIDs: [Int32]
    var cpuPercent: Double
    var memoryMB: Double
    var niceValues: [Int32]
    var mode: SchedulingMode

    var id: String { bundleIdentifier }
    var isRunning: Bool { !runningPIDs.isEmpty }
    var niceDescription: String {
        let values = Array(Set(niceValues)).sorted()
        return values.isEmpty ? "—" : values.map(String.init).joined(separator: ", ")
    }
}

enum PolicyError: LocalizedError {
    case processEnded
    case commandFailed(String)
    case authorizationCancelled

    var errorDescription: String? {
        switch self {
        case .processEnded:
            "目标应用已经退出。"
        case .commandFailed(let detail):
            detail.isEmpty ? "无法应用调度策略。" : detail
        case .authorizationCancelled:
            "管理员授权已取消。"
        }
    }
}

struct UsageRow: Identifiable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    let appName: String
    let stats: UsageWindowStats
    let recommendation: UsageRecommendation
    let buckets: [UsageBucket]
    let isPinned: Bool
}

struct MenuBarMetrics {
    var memoryPercent: Double?
    var networkBytesPerSecond: Double?
    var temperatureCelsius: Double?
    var cpuPowerMilliwatts: Double?
    var batteryDischargeWatts: Double?
}
