import Foundation

/// 单条进程用量采样（helper 每 5 秒 tick 采集一次，按 bundle 聚合后写入）。
public struct UsageSample: Codable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let timestampSeconds: Int64
    /// 该 bundle 全部进程的合计 CPU 百分比（0–100，相对整机）。
    public let cpuPercent: Double
    public let threadCount: Int
    public let memoryMB: Double
    public let isFrontmost: Bool

    public init(
        bundleIdentifier: String,
        timestampSeconds: Int64,
        cpuPercent: Double,
        threadCount: Int,
        memoryMB: Double,
        isFrontmost: Bool
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.timestampSeconds = timestampSeconds
        self.cpuPercent = cpuPercent
        self.threadCount = threadCount
        self.memoryMB = memoryMB
        self.isFrontmost = isFrontmost
    }
}

/// 一分钟聚合桶：history.json 的最小落盘单位。
public struct UsageBucket: Codable, Hashable, Sendable {
    public let bundleIdentifier: String
    /// 该分钟桶起点的 epoch 秒（timestampSeconds / 60 * 60）。
    public let minuteTimestampSeconds: Int64
    public let averageCPUPercent: Double
    public let maximumCPUPercent: Double
    public let averageThreadCount: Double
    public let maximumThreadCount: Int
    public let averageMemoryMB: Double
    public let sampleCount: Int
    public let foregroundSampleCount: Int

    public init(
        bundleIdentifier: String,
        minuteTimestampSeconds: Int64,
        averageCPUPercent: Double,
        maximumCPUPercent: Double,
        averageThreadCount: Double,
        maximumThreadCount: Int,
        averageMemoryMB: Double,
        sampleCount: Int,
        foregroundSampleCount: Int
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.minuteTimestampSeconds = minuteTimestampSeconds
        self.averageCPUPercent = averageCPUPercent
        self.maximumCPUPercent = maximumCPUPercent
        self.averageThreadCount = averageThreadCount
        self.maximumThreadCount = maximumThreadCount
        self.averageMemoryMB = averageMemoryMB
        self.sampleCount = sampleCount
        self.foregroundSampleCount = foregroundSampleCount
    }
}

/// history.json 落盘结构。
public struct UsageHistoryFile: Codable, Sendable {
    public static let currentFormatVersion = 1
    public static let retentionSeconds: Int64 = 24 * 60 * 60

    public let formatVersion: Int
    public let buckets: [UsageBucket]

    public init(buckets: [UsageBucket], formatVersion: Int = UsageHistoryFile.currentFormatVersion) {
        self.formatVersion = formatVersion
        self.buckets = buckets
    }
}

/// 单进程瞬时采样（helper 每 tick 差分计算后、按 bundle 聚合前的中间结构）。
public struct PerProcessUsageSample: Hashable, Sendable {
    public let pid: Int32
    public let bundleIdentifier: String?
    public let timestampSeconds: Int64
    /// 单核基准的 CPU 百分比（100 = 1 个核满载，与 ps 一致）。
    public let cpuPercent: Double
    public let threadCount: Int
    public let memoryMB: Double

    public init(
        pid: Int32,
        bundleIdentifier: String?,
        timestampSeconds: Int64,
        cpuPercent: Double,
        threadCount: Int,
        memoryMB: Double
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.timestampSeconds = timestampSeconds
        self.cpuPercent = cpuPercent
        self.threadCount = threadCount
        self.memoryMB = memoryMB
    }
}

/// 单 bundle 聚合采样 + 24h 桶 + 15 分钟窗口统计的汇总返回（fetchHistory XPC 载荷）。
public struct UsageReport: Codable, Sendable {
    public let buckets: [UsageBucket]
    public let windowStats: [String: UsageWindowStats]

    public init(buckets: [UsageBucket], windowStats: [String: UsageWindowStats]) {
        self.buckets = buckets
        self.windowStats = windowStats
    }
}

/// fetchHistory 的 XPC 传输载荷（Data 编解码）。
public struct FetchHistoryPayload: Codable, Sendable {
    public static let currentFormatVersion = 1
    public let formatVersion: Int
    public let report: UsageReport
    public let retrievedAt: Date

    public init(formatVersion: Int, report: UsageReport, retrievedAt: Date) {
        self.formatVersion = formatVersion
        self.report = report
        self.retrievedAt = retrievedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        report = try container.decode(UsageReport.self, forKey: .report)
        retrievedAt = try container.decode(Date.self, forKey: .retrievedAt)
    }

    enum CodingKeys: String, CodingKey {
        case formatVersion, report, retrievedAt
    }
}

/// 历史桶的聚合、裁剪与编解码纯函数（可单测）。
public enum UsageHistoryCodec {
    public static func cpuPercent(
        previousCPUTimeSeconds: Double,
        currentCPUTimeSeconds: Double,
        intervalSeconds: Double
    ) -> Double {
        guard intervalSeconds >= 1, intervalSeconds <= 120 else { return 0 }
        let delta = currentCPUTimeSeconds - previousCPUTimeSeconds
        guard delta >= 0 else { return 0 }
        return delta / intervalSeconds * 100
    }

    /// 把新采样并入现有桶：同一 (bundle, 分钟) 的样本加权合并，结果按 bundle + 分钟排序。
    /// 纯函数，重复合并（幂等）不产生额外桶；空样本不改动输入。
    public static func merging(samples: [UsageSample], into buckets: [UsageBucket]) -> [UsageBucket] {
        var byKey: [String: UsageBucket] = [:]
        func key(_ bundle: String, _ minute: Int64) -> String { "\(bundle)#\(minute)" }

        for bucket in buckets {
            byKey[key(bucket.bundleIdentifier, bucket.minuteTimestampSeconds)] = bucket
        }

        let grouped = Dictionary(grouping: samples) { sample -> String in
            key(sample.bundleIdentifier, minuteBucket(of: sample.timestampSeconds))
        }
        for (groupKey, groupSamples) in grouped {
            let bundle = groupSamples[0].bundleIdentifier
            let minute = minuteBucket(of: groupSamples[0].timestampSeconds)
            let cpuSum = groupSamples.reduce(0.0) { $0 + $1.cpuPercent }
            let cpuMax = groupSamples.map(\.cpuPercent).max() ?? 0
            let threadSum = groupSamples.reduce(0.0) { $0 + Double($1.threadCount) }
            let threadMax = groupSamples.map(\.threadCount).max() ?? 0
            let memorySum = groupSamples.reduce(0.0) { $0 + $1.memoryMB }
            let foregroundCount = groupSamples.filter(\.isFrontmost).count
            let existing = byKey[groupKey]
            let newCount = groupSamples.count

            if let existing {
                let totalCount = existing.sampleCount + newCount
                byKey[groupKey] = UsageBucket(
                    bundleIdentifier: bundle,
                    minuteTimestampSeconds: minute,
                    averageCPUPercent: (
                        existing.averageCPUPercent * Double(existing.sampleCount) + cpuSum
                    ) / Double(totalCount),
                    maximumCPUPercent: max(existing.maximumCPUPercent, cpuMax),
                    averageThreadCount: (
                        existing.averageThreadCount * Double(existing.sampleCount) + threadSum
                    ) / Double(totalCount),
                    maximumThreadCount: max(existing.maximumThreadCount, threadMax),
                    averageMemoryMB: (
                        existing.averageMemoryMB * Double(existing.sampleCount) + memorySum
                    ) / Double(totalCount),
                    sampleCount: totalCount,
                    foregroundSampleCount: existing.foregroundSampleCount + foregroundCount
                )
            } else {
                byKey[groupKey] = UsageBucket(
                    bundleIdentifier: bundle,
                    minuteTimestampSeconds: minute,
                    averageCPUPercent: cpuSum / Double(newCount),
                    maximumCPUPercent: cpuMax,
                    averageThreadCount: threadSum / Double(newCount),
                    maximumThreadCount: threadMax,
                    averageMemoryMB: memorySum / Double(newCount),
                    sampleCount: newCount,
                    foregroundSampleCount: foregroundCount
                )
            }
        }

        return byKey.values.sorted {
            if $0.bundleIdentifier != $1.bundleIdentifier {
                return $0.bundleIdentifier < $1.bundleIdentifier
            }
            return $0.minuteTimestampSeconds < $1.minuteTimestampSeconds
        }
    }

    /// 裁剪掉过期桶（保留 cutoff 及之后开始的分钟桶）。
    public static func pruning(buckets: [UsageBucket], nowSeconds: Int64) -> [UsageBucket] {
        let cutoff = nowSeconds - UsageHistoryFile.retentionSeconds
        return buckets.filter { $0.minuteTimestampSeconds >= cutoff }
    }

    public static func decode(_ data: Data) throws -> UsageHistoryFile {
        let file = try JSONDecoder().decode(UsageHistoryFile.self, from: data)
        guard file.formatVersion <= UsageHistoryFile.currentFormatVersion else {
            throw NSError(
                domain: "UsageHistoryCodec",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未知的历史数据格式版本 \(file.formatVersion)。"]
            )
        }
        return UsageHistoryFile(buckets: file.buckets)
    }

    public static func encode(_ file: UsageHistoryFile) throws -> Data {
        try JSONEncoder().encode(file)
    }

    /// 单 bundle 聚合：把一次 tick 的逐进程采样按 bundle 合并为每 bundle 一条
    /// （CPU 求和、线程数与内存求和、前台标志取或）。匿名进程（bundle 为 nil）丢弃。
    /// 纯函数，可单测；helper 每 tick 调用一次，O(进程数)。
    public static func aggregated(
        perProcess: [PerProcessUsageSample],
        frontmostBundleIdentifier: String?
    ) -> [UsageSample] {
        var byBundle: [String: (cpu: Double, threads: Int, memory: Double, foreground: Bool)] = [:]
        for sample in perProcess {
            guard let bundle = sample.bundleIdentifier else { continue }
            var entry = byBundle[bundle] ?? (
                cpu: 0,
                threads: 0,
                memory: 0,
                foreground: false
            )
            entry.cpu += sample.cpuPercent
            entry.threads += sample.threadCount
            entry.memory += sample.memoryMB
            entry.foreground = entry.foreground || bundle == frontmostBundleIdentifier
            byBundle[bundle] = entry
        }
        let nowSeconds = perProcess.first?.timestampSeconds ?? 0
        return byBundle.map { bundle, value in
            UsageSample(
                bundleIdentifier: bundle,
                timestampSeconds: nowSeconds,
                cpuPercent: value.cpu,
                threadCount: value.threads,
                memoryMB: value.memory,
                isFrontmost: value.foreground
            )
        }
    }

    /// 从 24h 桶里取每个 bundle 最近 `windowMinutes` 分钟内的样本做窗口统计。
    /// 口径：avg/p95 按桶样本数加权；p95 取桶最大值序列的次序统计量。
    public static func windowStats(
        buckets: [UsageBucket],
        windowMinutes: Int = 15,
        nowSeconds: Int64
    ) -> [String: UsageWindowStats] {
        let currentMinute = nowSeconds / 60 * 60
        let windowStart = currentMinute - Int64(max(0, windowMinutes - 1)) * 60
        var perBundle: [String: [UsageBucket]] = [:]
        for bucket in buckets where bucket.minuteTimestampSeconds >= windowStart
            && bucket.minuteTimestampSeconds <= currentMinute {
            perBundle[bucket.bundleIdentifier, default: []].append(bucket)
        }
        var result: [String: UsageWindowStats] = [:]
        for (bundle, bucketGroup) in perBundle {
            let totalWeight = bucketGroup.map { Double($0.sampleCount) }.reduce(0, +)
            guard totalWeight > 0 else { continue }
            let bucketGroup = bucketGroup.sorted { $0.minuteTimestampSeconds < $1.minuteTimestampSeconds }
            let average = bucketGroup.enumerated().reduce(0.0) {
                $0 + $1.element.averageCPUPercent * Double($1.element.sampleCount) / totalWeight
            }
            let averageThreads = bucketGroup.enumerated().reduce(0.0) {
                $0 + $1.element.averageThreadCount * Double($1.element.sampleCount) / totalWeight
            }
            let maximumCPUs = bucketGroup.map(\.maximumCPUPercent).sorted()
            let p95Index = max(0, min(maximumCPUs.count - 1, Int(ceil(0.95 * Double(maximumCPUs.count))) - 1))
            let foregroundCount = bucketGroup.reduce(0) { $0 + $1.foregroundSampleCount }
            let totalSamples = bucketGroup.reduce(0) { $0 + $1.sampleCount }
            result[bundle] = UsageWindowStats(
                sampleCount: totalSamples,
                averageCPUPercent: average,
                p95CPUPercent: maximumCPUs[p95Index],
                maximumCPUPercent: maximumCPUs[maximumCPUs.count - 1],
                foregroundRatio: totalSamples > 0 ? Double(foregroundCount) / Double(totalSamples) : 0,
                averageThreadCount: averageThreads,
                maximumThreadCount: bucketGroup.map(\.maximumThreadCount).max() ?? 0
            )
        }
        return result
    }

    static func minuteBucket(of timestampSeconds: Int64) -> Int64 {
        timestampSeconds / 60 * 60
    }
}
