import CorePilotShared
import Foundation
import Testing

// MARK: - 规则 v3 编解码

@Test("规则 v3 新字段编解码往返无损")
func roundTripsRuleV3Fields() throws {
    let rule = BackgroundRule(
        bundleIdentifier: "com.example.app",
        mode: BackgroundRule.backgroundPauseMode,
        restoreWhenFrontmost: false,
        cpuLimitPercent: 40,
        triggerMode: BackgroundRule.onHighLoadTrigger
    )
    let decoded = try JSONDecoder().decode(BackgroundRule.self, from: JSONEncoder().encode(rule))
    #expect(decoded == rule)
    #expect(decoded.cpuLimitPercent == 40)
    #expect(decoded.triggerMode == BackgroundRule.onHighLoadTrigger)
}

@Test("v2 旧规则缺省新字段时安全降级为默认值")
func decodesV2RuleWithDefaults() throws {
    let v2JSON = Data("""
    {"bundleIdentifier":"com.example.old","mode":"efficiency","restoreWhenFrontmost":true}
    """.utf8)
    let rule = try JSONDecoder().decode(BackgroundRule.self, from: v2JSON)
    #expect(rule.cpuLimitPercent == nil)
    #expect(rule.triggerMode == BackgroundRule.alwaysTrigger)
    #expect(rule.mode == BackgroundRule.efficiencyMode)
}

@Test("CPU 上限支持 1% 且越界输入收敛到 1–70，未知枚举安全回退")
func sanitizesRuleV3Inputs() throws {
    let json = Data("""
    [{"bundleIdentifier":"com.example.a","mode":"efficiency","cpuLimitPercent":1},
     {"bundleIdentifier":"com.example.b","mode":"efficiency","cpuLimitPercent":120},
     {"bundleIdentifier":"com.example.low","mode":"efficiency","cpuLimitPercent":0},
     {"bundleIdentifier":"com.example.c","mode":"backgroundPause","triggerMode":"whoKnows"},
     {"bundleIdentifier":"com.example.d","mode":"nonsense"}]
    """.utf8)
    let rules = try JSONDecoder().decode([BackgroundRule].self, from: json)
    #expect(rules[0].cpuLimitPercent == 1)
    #expect(rules[1].cpuLimitPercent == 70)
    #expect(rules[2].cpuLimitPercent == 1)
    #expect(rules[3].triggerMode == BackgroundRule.alwaysTrigger)
    #expect(rules[4].mode == "automatic")
}

// MARK: - 状态 v3（throttleStoppedPIDs）

@Test("状态 v3 携带被限流 PID 且往返无损")
func roundTripsThrottleStoppedPIDs() throws {
    let state = BackgroundRuleState(
        rules: [
            BackgroundRule(bundleIdentifier: "com.example.app", mode: "efficiency")
        ],
        pendingRestoreBundleIdentifiers: [],
        throttleStoppedPIDs: [7, 3, 7]
    )
    let result = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(state))
    #expect(result.state.throttleStoppedPIDs == [3, 7])
}

@Test("v2 状态文件解码时 throttleStoppedPIDs 缺省为空")
func decodesV2StateWithoutThrottlePIDs() throws {
    let v2JSON = Data("""
    {"formatVersion":2,
     "rules":[{"bundleIdentifier":"com.example.app","mode":"efficiency"}],
     "pendingRestoreBundleIdentifiers":[],"managedProcesses":[]}
    """.utf8)
    let result = try BackgroundRuleStateCodec.decode(v2JSON)
    #expect(result.state.formatVersion == BackgroundRuleState.currentFormatVersion)
    #expect(result.state.throttleStoppedPIDs == [])
    // v3 为增量字段：v2 状态不应被重新打上 legacy 基线标记。
    #expect(result.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline.isEmpty)
}

// MARK: - Planner 扩展（backgroundPause / onHighLoad）

@Test("backgroundPause 档位前台必恢复、后台才暂停")
func plansBackgroundPauseFrontmostSafety() {
    let rule = BackgroundRule(bundleIdentifier: "com.example.app", mode: "backgroundPause")
    // 前台未知时保守恢复，前台命中时恢复——安全红线。
    #expect(BackgroundRulePlanner.desiredMode(for: rule, frontmostBundleIdentifier: nil) == "automatic")
    #expect(
        BackgroundRulePlanner.desiredMode(
            for: rule, frontmostBundleIdentifier: "com.example.app"
        ) == "automatic"
    )
    #expect(
        BackgroundRulePlanner.desiredMode(
            for: rule, frontmostBundleIdentifier: "com.example.other"
        ) == "backgroundPause"
    )
}

@Test("onHighLoad 规则仅在系统高负载触发后生效")
func plansOnHighLoadTriggerMode() {
    let rule = BackgroundRule(
        bundleIdentifier: "com.example.app",
        mode: "efficiency",
        triggerMode: BackgroundRule.onHighLoadTrigger
    )
    let idle = BackgroundRulePlanner.Context(frontmostBundleIdentifier: "com.example.other")
    #expect(BackgroundRulePlanner.desiredMode(for: rule, context: idle) == "automatic")

    let busy = BackgroundRulePlanner.Context(
        frontmostBundleIdentifier: "com.example.other",
        highLoadActive: true
    )
    #expect(BackgroundRulePlanner.desiredMode(for: rule, context: busy) == "efficiency")
}

@Test("空闲深限使用 15% 限流但绝不暂停")
func plansIdleDeepLimitWithoutPause() {
    let plan = BackgroundThrottlePlanner.plan(
        mode: BackgroundRule.efficiencyMode,
        cpuLimitPercent: nil,
        thermalPressureActive: false,
        idleDeepLimitActive: true
    )
    #expect(!plan.shouldPause)
    #expect(plan.cpuLimitPercent == 15)
}

@Test("空闲深限只收紧用户上限而不反向放宽")
func idleDeepLimitNeverRelaxesUserLimit() {
    let strict = BackgroundThrottlePlanner.plan(
        mode: BackgroundRule.efficiencyMode,
        cpuLimitPercent: 1,
        thermalPressureActive: false,
        idleDeepLimitActive: true
    )
    let relaxed = BackgroundThrottlePlanner.plan(
        mode: BackgroundRule.efficiencyMode,
        cpuLimitPercent: 40,
        thermalPressureActive: false,
        idleDeepLimitActive: true
    )
    #expect(strict.cpuLimitPercent == 1)
    #expect(relaxed.cpuLimitPercent == 15)
}

@Test("热联动收紧 CPU 上限且保持范围稳定")
func plansThermalThrottlePressure() {
    let normal = BackgroundThrottlePlanner.plan(
        mode: BackgroundRule.efficiencyMode,
        cpuLimitPercent: 40,
        thermalPressureActive: false,
        idleDeepLimitActive: false
    )
    let hot = BackgroundThrottlePlanner.plan(
        mode: BackgroundRule.efficiencyMode,
        cpuLimitPercent: 40,
        thermalPressureActive: true,
        idleDeepLimitActive: false
    )
    #expect(normal.cpuLimitPercent == 40)
    #expect(hot.cpuLimitPercent == 30)
    #expect(!hot.shouldPause)
}

@Test("100ms 累计配额可精确表达 1% 到 70% 且多周期稳定")
func schedulesLowThrottlePercentagesAccurately() {
    for limit in [1, 5, 9, 15, 40, 70] {
        var state = ThrottleDutyCycleState()
        let firstCycleRuns = (0..<100).filter { _ in
            state.shouldRun(limitPercent: limit, elapsedMilliseconds: 100)
        }.count
        let secondCycleRuns = (0..<100).filter { _ in
            state.shouldRun(limitPercent: limit, elapsedMilliseconds: 100)
        }.count
        #expect(firstCycleRuns == limit)
        #expect(secondCycleRuns == limit)
        #expect(state.balancePercentMilliseconds == 0)
    }
}

@Test("累计配额按真实经过时间结算并限制延迟后的补偿突发")
func schedulesThrottleUsingElapsedTime() {
    var regular = ThrottleDutyCycleState()
    let regularRuns = (0..<100).filter { _ in
        regular.shouldRun(limitPercent: 5, elapsedMilliseconds: 100)
    }.count

    var delayed = ThrottleDutyCycleState()
    var delayedRunMilliseconds = 0
    for elapsed in [500, 1_500, 3_000, 5_000] {
        if delayed.shouldRun(limitPercent: 5, elapsedMilliseconds: elapsed) {
            delayedRunMilliseconds += elapsed
        }
    }

    #expect(regularRuns == 5)
    #expect(delayed.balancePercentMilliseconds <= 10_000)
    #expect(delayedRunMilliseconds >= 0)
}

@Test("传感开关全关时不需要启动 powermetrics")
func avoidsPowerMetricsWhenSensorsDisabled() throws {
    let request = SensorSamplingRequest(temperature: false, power: false)
    #expect(!request.needsPowerMetrics)
    let decoded = try JSONDecoder().decode(
        SensorSamplingRequest.self,
        from: JSONEncoder().encode(request)
    )
    #expect(decoded == request)
}

// MARK: - 历史桶聚合与裁剪

@Test("样本按分钟桶加权聚合")
func aggregatesUsageBuckets() {
    // minute 0：两样本；minute 1：一样本。
    let samples = [
        UsageSample(bundleIdentifier: "com.a", timestampSeconds: 5, cpuPercent: 10, threadCount: 4, memoryMB: 100, isFrontmost: false),
        UsageSample(bundleIdentifier: "com.a", timestampSeconds: 50, cpuPercent: 20, threadCount: 6, memoryMB: 200, isFrontmost: true),
        UsageSample(bundleIdentifier: "com.a", timestampSeconds: 70, cpuPercent: 60, threadCount: 8, memoryMB: 300, isFrontmost: false)
    ]
    var buckets = UsageHistoryCodec.merging(samples: samples, into: [])
    #expect(buckets.count == 2)

    let first = buckets[0]
    #expect(first.minuteTimestampSeconds == 0)
    #expect(first.sampleCount == 2)
    #expect(first.averageCPUPercent == 15)
    #expect(first.maximumCPUPercent == 20)
    #expect(first.averageThreadCount == 5)
    #expect(first.foregroundSampleCount == 1)

    // 追加同桶样本应加权合并而非新建。
    let extra = [
        UsageSample(bundleIdentifier: "com.a", timestampSeconds: 10, cpuPercent: 30, threadCount: 2, memoryMB: 100, isFrontmost: false)
    ]
    buckets = UsageHistoryCodec.merging(samples: extra, into: buckets)
    #expect(buckets.count == 2)
    #expect(buckets[0].sampleCount == 3)
    #expect(buckets[0].averageCPUPercent == (15 * 2 + 30) / 3)
}

@Test("历史桶按 24 小时保留窗口裁剪")
func prunesUsageBucketsBeyond24h() {
    let now: Int64 = 1_800_000_000
    let freshMinute = (now / 60) * 60
    let staleMinute = ((now - 24 * 60 * 60 - 120) / 60) * 60
    let edgeMinute = ((now - 24 * 60 * 60) / 60) * 60
    let buckets = [
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: freshMinute, averageCPUPercent: 5, maximumCPUPercent: 8, averageThreadCount: 3, maximumThreadCount: 4, averageMemoryMB: 100, sampleCount: 12, foregroundSampleCount: 0),
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: staleMinute, averageCPUPercent: 5, maximumCPUPercent: 8, averageThreadCount: 3, maximumThreadCount: 4, averageMemoryMB: 100, sampleCount: 12, foregroundSampleCount: 0),
        UsageBucket(bundleIdentifier: "com.b", minuteTimestampSeconds: edgeMinute, averageCPUPercent: 5, maximumCPUPercent: 8, averageThreadCount: 3, maximumThreadCount: 4, averageMemoryMB: 100, sampleCount: 12, foregroundSampleCount: 0)
    ]
    let pruned = UsageHistoryCodec.pruning(buckets: buckets, nowSeconds: now)
    #expect(pruned.map(\.minuteTimestampSeconds) == [freshMinute, edgeMinute])
}

@Test("历史文件编解码往返")
func roundTripsUsageHistoryFile() throws {
    let file = UsageHistoryFile(
        buckets: [
            UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: 1_800_000_000, averageCPUPercent: 3.5, maximumCPUPercent: 9, averageThreadCount: 6.25, maximumThreadCount: 8, averageMemoryMB: 120.5, sampleCount: 12, foregroundSampleCount: 2)
        ]
    )
    let data = try UsageHistoryCodec.encode(file)
    let decoded = try UsageHistoryCodec.decode(data)
    #expect(decoded.buckets == file.buckets)
    #expect(decoded.formatVersion == UsageHistoryFile.currentFormatVersion)
}

// MARK: - 建议算法

@Test("样本不足与低占用不出建议")
func recommendsNothingWithoutEnoughData() {
    var samples: [UsageSample] = []
    for index in 0..<29 {
        samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: 5, threadCount: 10, memoryMB: 100, isFrontmost: false))
    }
    #expect(UsageInsightEngine.recommend(stats: .compute(samples: samples)) == .insufficientData)

    var lowCPU: [UsageSample] = []
    for index in 0..<60 {
        lowCPU.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: 0.2, threadCount: 10, memoryMB: 100, isFrontmost: false))
    }
    #expect(UsageInsightEngine.recommend(stats: .compute(samples: lowCPU)) == .insufficientData)
}

@Test("后台温和占用建议节能档")
func recommendsBackgroundSaver() {
    var samples: [UsageSample] = []
    for index in 0..<60 {
        samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: 8, threadCount: 10, memoryMB: 100, isFrontmost: false))
    }
    #expect(UsageInsightEngine.recommend(stats: .compute(samples: samples)) == .backgroundSaver)
}

@Test("持续高占用建议低于近期均值的 CPU 上限")
func recommendsCPULimit() {
    var samples: [UsageSample] = []
    for index in 0..<60 {
        samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: 30, threadCount: 20, memoryMB: 100, isFrontmost: false))
    }
    let recommendation = UsageInsightEngine.recommend(stats: .compute(samples: samples))
    #expect(recommendation == .cpuLimit(percent: 23))
    // 边界：高均值也不会超出上限区间。
    #expect(UsageInsightEngine.suggestedCPULimit(averageCPUPercent: 100) == 70)
    #expect(UsageInsightEngine.suggestedCPULimit(averageCPUPercent: 20) == 15)
    #expect(UsageInsightEngine.suggestedCPULimit(averageCPUPercent: 1) == 1)
}

@Test("前台重度使用暂不建议")
func recommendsNothingForFrontmostHeavyUse() {
    var samples: [UsageSample] = []
    for index in 0..<60 {
        samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: 40, threadCount: 20, memoryMB: 100, isFrontmost: true))
    }
    #expect(UsageInsightEngine.recommend(stats: .compute(samples: samples)) == .frontmostHeavy)
}

@Test("突发型占用（均值低峰值高）不建议")
func recommendsNothingForBurstyUsage() {
    var samples: [UsageSample] = []
    for index in 0..<60 {
        let cpu = index % 30 == 0 ? 50.0 : 0.0
        samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: cpu, threadCount: 10, memoryMB: 100, isFrontmost: false))
    }
    #expect(UsageInsightEngine.recommend(stats: .compute(samples: samples)) == .bursty)
}

@Test("线程暴涨优先报警")
func reportsThreadSpikeFirst() {
    var samples: [UsageSample] = []
    for index in 0..<60 {
        samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: Int64(index), cpuPercent: 5, threadCount: 20, memoryMB: 100, isFrontmost: false))
    }
    // 末尾一个样本线程暴涨到 2000（≥512 且 ≥4×均值 21）。
    samples.append(UsageSample(bundleIdentifier: "com.a", timestampSeconds: 999, cpuPercent: 5, threadCount: 2000, memoryMB: 100, isFrontmost: false))
    let recommendation = UsageInsightEngine.recommend(stats: .compute(samples: samples))
    #expect(recommendation == .threadSpike(maximumThreadCount: 2000))
}

// MARK: - 全局设置

@Test("全局设置缺省解码与自定义往返")
func roundTripsGlobalSettings() throws {
    let defaultsJSON = Data("{}".utf8)
    let defaults = try JSONDecoder().decode(BackgroundGlobalSettings.self, from: defaultsJSON)
    #expect(defaults.highLoadCPUPercentThreshold == 70)
    #expect(defaults.highLoadDurationSeconds == 30)
    #expect(defaults.thermalLinkageEnabled)
    #expect(defaults.idleDeepLimitEnabled)
    #expect(defaults.historySampleIntervalSeconds == 15)
    #expect(defaults.historyPersistIntervalSeconds == 300)

    let custom = BackgroundGlobalSettings(
        highLoadCPUPercentThreshold: 80,
        highLoadDurationSeconds: 60,
        thermalLinkageEnabled: false,
        idleDeepLimitEnabled: false,
        historySampleIntervalSeconds: 30,
        historyPersistIntervalSeconds: 900
    )
    let decoded = try JSONDecoder().decode(
        BackgroundGlobalSettings.self,
        from: JSONEncoder().encode(custom)
    )
    #expect(decoded == custom)
}

// MARK: - 幂等性

@Test("规则状态归一化幂等：再编码再解码结果不变")
func normalizeIsIdempotent() throws {
    let state = BackgroundRuleState(
        rules: [
            BackgroundRule(
                bundleIdentifier: "com.example.app",
                mode: BackgroundRule.backgroundPauseMode,
                cpuLimitPercent: 40,
                triggerMode: BackgroundRule.onHighLoadTrigger
            )
        ],
        pendingRestoreBundleIdentifiers: [],
        throttleStoppedPIDs: [11, 5]
    )
    let first = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(state))
    let second = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(first.state))
    #expect(second.state == first.state)
    #expect(!second.migratedLegacyFormat)
    #expect(!second.wasLegacyRuleArray)
}

@Test("v2 状态文件二次解码收敛到同一 v3 结果")
func migratingV2StateIsIdempotent() throws {
    let v2JSON = Data("""
    {"formatVersion":2,
     "rules":[{"bundleIdentifier":"com.example.app","mode":"efficiency","restoreWhenFrontmost":true}],
     "pendingRestoreBundleIdentifiers":["com.example.gone"],
     "managedProcesses":[]}
    """.utf8)
    let first = try BackgroundRuleStateCodec.decode(v2JSON)
    let second = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(first.state))
    #expect(second.state == first.state)
    #expect(!second.migratedLegacyFormat)
}

@Test("越界字段收敛后再往返保持稳定（不重复收敛）")
func sanitizationIsIdempotent() throws {
    let raw = Data("""
    {"bundleIdentifier":"com.example.app","mode":"efficiency","cpuLimitPercent":120,"triggerMode":"nonsense"}
    """.utf8)
    let once = try JSONDecoder().decode(BackgroundRule.self, from: raw)
    let twice = try JSONDecoder().decode(BackgroundRule.self, from: JSONEncoder().encode(once))
    #expect(twice == once)
    #expect(twice.cpuLimitPercent == 70)
    #expect(twice.triggerMode == BackgroundRule.alwaysTrigger)
}

@Test("桶聚合与输入顺序无关，空样本不改动现有桶")
func mergingIsOrderIndependentAndNoOpOnEmpty() {
    let samples = [
        UsageSample(bundleIdentifier: "com.a", timestampSeconds: 5, cpuPercent: 10, threadCount: 4, memoryMB: 100, isFrontmost: false),
        UsageSample(bundleIdentifier: "com.b", timestampSeconds: 8, cpuPercent: 12, threadCount: 2, memoryMB: 60, isFrontmost: true),
        UsageSample(bundleIdentifier: "com.a", timestampSeconds: 50, cpuPercent: 20, threadCount: 6, memoryMB: 200, isFrontmost: true)
    ]
    let ordered = UsageHistoryCodec.merging(samples: samples, into: [])
    let reordered = UsageHistoryCodec.merging(samples: samples.reversed(), into: [])
    #expect(ordered == reordered)

    // 空样本合并是无副作用操作。
    let buckets = UsageHistoryCodec.merging(samples: [], into: ordered)
    #expect(buckets == ordered)
}

@Test("裁剪幂等：重复裁剪结果一致")
func pruningIsIdempotent() {
    let now: Int64 = 1_800_000_000
    let buckets = [
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: (now / 60) * 60, averageCPUPercent: 5, maximumCPUPercent: 8, averageThreadCount: 3, maximumThreadCount: 4, averageMemoryMB: 100, sampleCount: 12, foregroundSampleCount: 0),
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: ((now - 24 * 60 * 60 - 120) / 60) * 60, averageCPUPercent: 5, maximumCPUPercent: 8, averageThreadCount: 3, maximumThreadCount: 4, averageMemoryMB: 100, sampleCount: 12, foregroundSampleCount: 0)
    ]
    let once = UsageHistoryCodec.pruning(buckets: buckets, nowSeconds: now)
    let twice = UsageHistoryCodec.pruning(buckets: once, nowSeconds: now)
    #expect(twice == once)
}

@Test("逐进程样本按 bundle 聚合并丢弃匿名进程")
func aggregatesPerProcessSamplesByBundle() {
    let samples = [
        PerProcessUsageSample(pid: 1, bundleIdentifier: "com.a", timestampSeconds: 120, cpuPercent: 10, threadCount: 4, memoryMB: 100),
        PerProcessUsageSample(pid: 2, bundleIdentifier: "com.a", timestampSeconds: 120, cpuPercent: 20, threadCount: 6, memoryMB: 200),
        PerProcessUsageSample(pid: 3, bundleIdentifier: "com.b", timestampSeconds: 120, cpuPercent: 5, threadCount: 2, memoryMB: 50),
        PerProcessUsageSample(pid: 4, bundleIdentifier: nil, timestampSeconds: 120, cpuPercent: 99, threadCount: 99, memoryMB: 999)
    ]
    let aggregated = UsageHistoryCodec.aggregated(
        perProcess: samples,
        frontmostBundleIdentifier: "com.b"
    ).sorted { $0.bundleIdentifier < $1.bundleIdentifier }
    #expect(aggregated.count == 2)
    #expect(aggregated[0].cpuPercent == 30)
    #expect(aggregated[0].threadCount == 10)
    #expect(aggregated[0].memoryMB == 300)
    #expect(!aggregated[0].isFrontmost)
    #expect(aggregated[1].isFrontmost)
}

@Test("15 分钟窗口统计按样本数加权且排除过期桶")
func calculatesWeightedWindowStats() throws {
    let now: Int64 = 1_800_000_000
    let currentMinute = now / 60 * 60
    let buckets = [
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: currentMinute, averageCPUPercent: 10, maximumCPUPercent: 20, averageThreadCount: 4, maximumThreadCount: 6, averageMemoryMB: 100, sampleCount: 10, foregroundSampleCount: 2),
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: currentMinute - 60, averageCPUPercent: 30, maximumCPUPercent: 40, averageThreadCount: 8, maximumThreadCount: 10, averageMemoryMB: 200, sampleCount: 30, foregroundSampleCount: 18),
        UsageBucket(bundleIdentifier: "com.a", minuteTimestampSeconds: currentMinute - 16 * 60, averageCPUPercent: 99, maximumCPUPercent: 99, averageThreadCount: 99, maximumThreadCount: 99, averageMemoryMB: 999, sampleCount: 99, foregroundSampleCount: 99)
    ]
    let stats = try #require(
        UsageHistoryCodec.windowStats(buckets: buckets, nowSeconds: now)["com.a"]
    )
    #expect(stats.sampleCount == 40)
    #expect(stats.averageCPUPercent == 25)
    #expect(stats.averageThreadCount == 7)
    #expect(stats.foregroundRatio == 0.5)
    #expect(stats.maximumCPUPercent == 40)
}

@Test("15 分钟窗口严格包含当前分钟及之前十四个分钟桶")
func limitsWindowStatsToFifteenMinuteBuckets() throws {
    let now: Int64 = 1_800_000_000
    let currentMinute = now / 60 * 60
    let buckets = (0..<16).map { offset in
        UsageBucket(
            bundleIdentifier: "com.a",
            minuteTimestampSeconds: currentMinute - Int64(offset * 60),
            averageCPUPercent: Double(offset),
            maximumCPUPercent: Double(offset),
            averageThreadCount: 1,
            maximumThreadCount: 1,
            averageMemoryMB: 100,
            sampleCount: 1,
            foregroundSampleCount: 0
        )
    }
    let stats = try #require(
        UsageHistoryCodec.windowStats(buckets: buckets, nowSeconds: now)["com.a"]
    )
    #expect(stats.sampleCount == 15)
    #expect(stats.maximumCPUPercent == 14)
}

@Test("fetchHistory 载荷编解码往返无损")
func roundTripsFetchHistoryPayload() throws {
    let stats = UsageWindowStats(
        sampleCount: 12,
        averageCPUPercent: 8,
        p95CPUPercent: 12,
        maximumCPUPercent: 15,
        foregroundRatio: 0.25,
        averageThreadCount: 6,
        maximumThreadCount: 8
    )
    let payload = FetchHistoryPayload(
        formatVersion: FetchHistoryPayload.currentFormatVersion,
        report: UsageReport(buckets: [], windowStats: ["com.a": stats]),
        retrievedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )
    let decoded = try JSONDecoder().decode(
        FetchHistoryPayload.self,
        from: JSONEncoder().encode(payload)
    )
    #expect(decoded.formatVersion == 1)
    #expect(decoded.report.windowStats["com.a"] == stats)
    #expect(decoded.retrievedAt == payload.retrievedAt)
}

@Test("聚合函数重复调用相同输入结果一致")
func perProcessAggregationIsDeterministic() {
    let samples = [
        PerProcessUsageSample(pid: 1, bundleIdentifier: "com.a", timestampSeconds: 120, cpuPercent: 10, threadCount: 4, memoryMB: 100),
        PerProcessUsageSample(pid: 2, bundleIdentifier: "com.a", timestampSeconds: 120, cpuPercent: 20, threadCount: 6, memoryMB: 200)
    ]
    let first = UsageHistoryCodec.aggregated(perProcess: samples, frontmostBundleIdentifier: nil)
    let second = UsageHistoryCodec.aggregated(perProcess: samples, frontmostBundleIdentifier: nil)
    #expect(Set(first) == Set(second))
}

@Test("CPU 时间差分支持多核占用并拒绝无效区间")
func calculatesMulticoreCPUPercentage() {
    #expect(
        UsageHistoryCodec.cpuPercent(
            previousCPUTimeSeconds: 10,
            currentCPUTimeSeconds: 20,
            intervalSeconds: 5
        ) == 200
    )
    #expect(
        UsageHistoryCodec.cpuPercent(
            previousCPUTimeSeconds: 20,
            currentCPUTimeSeconds: 10,
            intervalSeconds: 5
        ) == 0
    )
    #expect(
        UsageHistoryCodec.cpuPercent(
            previousCPUTimeSeconds: 10,
            currentCPUTimeSeconds: 11,
            intervalSeconds: 0.5
        ) == 0
    )
    #expect(
        UsageHistoryCodec.cpuPercent(
            previousCPUTimeSeconds: 10,
            currentCPUTimeSeconds: 11,
            intervalSeconds: 121
        ) == 0
    )
}

@Test("powermetrics 传感字段容错解析")
func parsesSensorMetrics() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
      <key>timestamp</key><date>2026-11-17T12:00:00Z</date>
      <key>processor</key><dict>
        <key>cpu_power_mW</key><real>1250.5</real>
        <key>die_temperature</key><real>47.25</real>
      </dict>
      <key>thermal</key><dict><key>thermal_state</key><string>nominal</string></dict>
    </dict></plist>
    """
    let metrics = try PowerMetricsSensorParser.parse(Data(plist.utf8))
    #expect(metrics.cpuPowerMilliwatts == 1250.5)
    #expect(metrics.dieTemperatureCelsius == 47.25)
    #expect(metrics.thermalPressure == "nominal")
}

@Test("传感字段缺失时返回 nil 而非伪造零值")
func missingSensorMetricsStayNil() throws {
    let data = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)
    let metrics = try PowerMetricsSensorParser.parse(data)
    #expect(metrics.cpuPowerMilliwatts == nil)
    #expect(metrics.dieTemperatureCelsius == nil)
    #expect(metrics.thermalPressure == nil)
}

@Test("能耗评分可解释、确定且负输入收敛为零")
func calculatesDeterministicEnergyImpactScore() {
    let inputs = EnergyImpactInputs(
        cpuPercent: 40,
        wakeupsPerSecond: 50,
        networkBytesPerSecond: 1_000_000,
        diskBytesPerSecond: 100_000
    )
    let first = EnergyImpactCalculator.score(inputs)
    let second = EnergyImpactCalculator.score(inputs)
    #expect(first == second)
    #expect(first.total == first.cpuContribution + first.wakeupContribution
        + first.networkContribution + first.diskContribution)
    #expect(first.cpuContribution == 22)

    let zero = EnergyImpactCalculator.score(
        EnergyImpactInputs(
            cpuPercent: -1,
            wakeupsPerSecond: -1,
            networkBytesPerSecond: -1,
            diskBytesPerSecond: -1
        )
    )
    #expect(zero.total == 0)
}

@Test("规则搜索支持名称、标识、大小写与首尾空格")
func matchesRuleSearchText() {
    let candidates = ["Visual Studio Code", "com.microsoft.VSCode"]
    #expect(SearchMatcher.matches(query: "visual", candidates: candidates))
    #expect(SearchMatcher.matches(query: "  VSCODE  ", candidates: candidates))
    #expect(SearchMatcher.matches(query: "", candidates: candidates))
    #expect(!SearchMatcher.matches(query: "Safari", candidates: candidates))
}
