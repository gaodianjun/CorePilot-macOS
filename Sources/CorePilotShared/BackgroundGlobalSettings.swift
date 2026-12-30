import Foundation

/// 全局限流/联动设置，落盘 /Library/Application Support/芯控/settings.json。
public struct BackgroundGlobalSettings: Codable, Hashable, Sendable {
    public static let currentFormatVersion = 2
    public static let highLoadCPUPercentRange = 50...95
    public static let highLoadDurationSecondsRange = 5...300
    public static let historySampleIntervalRange = 5...60
    public static let historyPersistIntervalRange = 60...900

    public var formatVersion: Int
    /// 系统总 CPU 超过该百分比视为高负载（onHighLoad 规则的触发条件）。
    public var highLoadCPUPercentThreshold: Int
    /// 高负载需持续的秒数才触发 onHighLoad 规则。
    public var highLoadDurationSeconds: Int
    /// 热联动：thermalState ≥ serious 时自动加压（NI 加深 + 限流值打折）。
    public var thermalLinkageEnabled: Bool
    /// 空闲时段全限：锁屏/屏幕睡眠时受管规则强制最深节能档。
    public var idleDeepLimitEnabled: Bool
    public var historySampleIntervalSeconds: Int
    public var historyPersistIntervalSeconds: Int

    public init(
        formatVersion: Int = BackgroundGlobalSettings.currentFormatVersion,
        highLoadCPUPercentThreshold: Int = 70,
        highLoadDurationSeconds: Int = 30,
        thermalLinkageEnabled: Bool = true,
        idleDeepLimitEnabled: Bool = true,
        historySampleIntervalSeconds: Int = 15,
        historyPersistIntervalSeconds: Int = 300
    ) {
        self.formatVersion = formatVersion
        self.highLoadCPUPercentThreshold = Self.highLoadCPUPercentRange.clamped(highLoadCPUPercentThreshold)
        self.highLoadDurationSeconds = Self.highLoadDurationSecondsRange.clamped(highLoadDurationSeconds)
        self.thermalLinkageEnabled = thermalLinkageEnabled
        self.idleDeepLimitEnabled = idleDeepLimitEnabled
        self.historySampleIntervalSeconds = Self.historySampleIntervalRange.clamped(historySampleIntervalSeconds)
        self.historyPersistIntervalSeconds = Self.historyPersistIntervalRange.clamped(historyPersistIntervalSeconds)
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case highLoadCPUPercentThreshold, highLoadDurationSeconds
        case thermalLinkageEnabled, idleDeepLimitEnabled
        case historySampleIntervalSeconds, historyPersistIntervalSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decodeIfPresent(Int.self, forKey: .formatVersion)
            ?? Self.currentFormatVersion
        highLoadCPUPercentThreshold = Self.highLoadCPUPercentRange.clamped(try container.decodeIfPresent(
            Int.self, forKey: .highLoadCPUPercentThreshold
        ) ?? 70)
        highLoadDurationSeconds = Self.highLoadDurationSecondsRange.clamped(try container.decodeIfPresent(
            Int.self, forKey: .highLoadDurationSeconds
        ) ?? 30)
        thermalLinkageEnabled = try container.decodeIfPresent(
            Bool.self, forKey: .thermalLinkageEnabled
        ) ?? true
        idleDeepLimitEnabled = try container.decodeIfPresent(
            Bool.self, forKey: .idleDeepLimitEnabled
        ) ?? true
        historySampleIntervalSeconds = Self.historySampleIntervalRange.clamped(
            try container.decodeIfPresent(Int.self, forKey: .historySampleIntervalSeconds) ?? 15
        )
        historyPersistIntervalSeconds = Self.historyPersistIntervalRange.clamped(
            try container.decodeIfPresent(Int.self, forKey: .historyPersistIntervalSeconds) ?? 300
        )
    }
}

private extension ClosedRange where Bound == Int {
    func clamped(_ value: Int) -> Int {
        Swift.min(upperBound, Swift.max(lowerBound, value))
    }
}
