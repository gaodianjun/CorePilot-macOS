import Foundation

/// 一个统计窗口（如 15 分钟环形缓冲）内的用量统计。
public struct UsageWindowStats: Codable, Hashable, Sendable {
    public let sampleCount: Int
    public let averageCPUPercent: Double
    public let p95CPUPercent: Double
    public let maximumCPUPercent: Double
    /// 前台样本占比（0–1）。
    public let foregroundRatio: Double
    public let averageThreadCount: Double
    public let maximumThreadCount: Int

    public init(
        sampleCount: Int,
        averageCPUPercent: Double,
        p95CPUPercent: Double,
        maximumCPUPercent: Double,
        foregroundRatio: Double,
        averageThreadCount: Double,
        maximumThreadCount: Int
    ) {
        self.sampleCount = sampleCount
        self.averageCPUPercent = averageCPUPercent
        self.p95CPUPercent = p95CPUPercent
        self.maximumCPUPercent = maximumCPUPercent
        self.foregroundRatio = foregroundRatio
        self.averageThreadCount = averageThreadCount
        self.maximumThreadCount = maximumThreadCount
    }

    /// 从窗口样本计算统计量；样本为空时返回全零统计。
    public static func compute(samples: [UsageSample]) -> UsageWindowStats {
        guard !samples.isEmpty else {
            return UsageWindowStats(
                sampleCount: 0,
                averageCPUPercent: 0,
                p95CPUPercent: 0,
                maximumCPUPercent: 0,
                foregroundRatio: 0,
                averageThreadCount: 0,
                maximumThreadCount: 0
            )
        }
        let cpuValues = samples.map(\.cpuPercent)
        let sortedCPU = cpuValues.sorted()
        let count = samples.count
        // p95：取 ceil(0.95·n)-1 下标的次序统计量（小样本时退化为最大值）。
        let p95Index = max(0, min(count - 1, Int(ceil(0.95 * Double(count))) - 1))
        return UsageWindowStats(
            sampleCount: count,
            averageCPUPercent: cpuValues.reduce(0, +) / Double(count),
            p95CPUPercent: sortedCPU[p95Index],
            maximumCPUPercent: sortedCPU[count - 1],
            foregroundRatio: Double(samples.filter(\.isFrontmost).count) / Double(count),
            averageThreadCount: samples.reduce(0.0) { $0 + Double($1.threadCount) } / Double(count),
            maximumThreadCount: samples.map(\.threadCount).max() ?? 0
        )
    }
}

/// 建议算法产出的建议类别。
public enum UsageRecommendation: Hashable, Sendable {
    /// 数据不足，不出建议。
    case insufficientData
    /// 前台重度使用，暂不建议限制。
    case frontmostHeavy
    /// 突发型占用（均值低、峰值高），不建议常规限制。
    case bursty
    /// 线程暴涨，建议先排查（带观测到的最大线程数）。
    case threadSpike(maximumThreadCount: Int)
    /// 常驻后台且占用温和，建议启用后台节能（efficiency）。
    case backgroundSaver
    /// 持续高占用，建议设置 CPU 上限（带建议百分比 1–70）。
    case cpuLimit(percent: Int)

    public var title: String {
        switch self {
        case .insufficientData: return "样本不足"
        case .frontmostHeavy: return "前台重度使用"
        case .bursty: return "突发型占用"
        case .threadSpike: return "线程暴涨"
        case .backgroundSaver: return "建议后台节能"
        case .cpuLimit: return "建议 CPU 上限"
        }
    }
}

/// 建议算法纯逻辑：由窗口统计推导五类建议之一。
/// 阈值为设计拍板值（2026-11-17 芯控 1.0.0 计划），可按实测调优。
public enum UsageInsightEngine {
    public static let minimumSampleCount = 30
    public static let backgroundSaverCPUPercentCeiling = 15.0
    public static let frontmostHeavyCPUPercentFloor = 15.0
    public static let frontmostHeavyRatioFloor = 0.5
    public static let burstyP95Ceiling = 2.0
    public static let burstyPeakFloor = 10.0
    public static let burstyPeakToAverageRatio = 3.0
    public static let threadSpikeFloor = 512
    public static let threadSpikeToAverageRatio = 4.0
    public static let lowUsageCPUPercentFloor = 1.0

    public static func recommend(stats: UsageWindowStats) -> UsageRecommendation {
        guard stats.sampleCount >= minimumSampleCount else { return .insufficientData }

        if stats.maximumThreadCount >= threadSpikeFloor,
           Double(stats.maximumThreadCount) >= threadSpikeToAverageRatio * max(1.0, stats.averageThreadCount) {
            return .threadSpike(maximumThreadCount: stats.maximumThreadCount)
        }
        guard stats.averageCPUPercent >= lowUsageCPUPercentFloor else { return .insufficientData }

        if stats.foregroundRatio >= frontmostHeavyRatioFloor,
           stats.averageCPUPercent > frontmostHeavyCPUPercentFloor {
            return .frontmostHeavy
        }
        if stats.p95CPUPercent <= burstyP95Ceiling,
           stats.maximumCPUPercent >= burstyPeakFloor,
           stats.maximumCPUPercent >= burstyPeakToAverageRatio * stats.averageCPUPercent {
            return .bursty
        }

        if stats.averageCPUPercent <= backgroundSaverCPUPercentCeiling {
            return .backgroundSaver
        }
        return .cpuLimit(percent: suggestedCPULimit(averageCPUPercent: stats.averageCPUPercent))
    }

    /// CPU 上限建议 = clamp(avg × 0.75, 1, 70)，目标是温和压低近期持续占用。
    public static func suggestedCPULimit(averageCPUPercent: Double) -> Int {
        BackgroundRule.clampedCPULimit(Int((averageCPUPercent * 0.75).rounded()))
    }
}
