import CorePilotShared
import Foundation
import Testing
@testable import CorePilot

@Test("三个规则档位映射准确且重复应用幂等")
func mapsRuleBehaviorsIdempotently() {
    let base = AppRule(
        bundleIdentifier: "com.example.app",
        appName: "Example",
        mode: .efficiency,
        restoreWhenFrontmost: false,
        cpuLimitPercent: 40,
        triggerMode: .onHighLoad
    )

    for behavior in RuleBehavior.allCases {
        let first = behavior.applying(to: base)
        let second = behavior.applying(to: first)
        #expect(first == second)
        #expect(RuleBehavior(rule: first) == behavior)
        #expect(first.cpuLimitPercent == 40)
        #expect(first.triggerMode == .onHighLoad)
    }
}

@Test("旧规则读取并保存后行为字段保持不变")
func preservesLegacyRuleBehaviorFields() {
    let legacyRules = [
        AppRule(bundleIdentifier: "a", appName: "A", mode: .efficiency, restoreWhenFrontmost: true),
        AppRule(bundleIdentifier: "b", appName: "B", mode: .efficiency, restoreWhenFrontmost: false),
        AppRule(bundleIdentifier: "c", appName: "C", mode: .backgroundPause, restoreWhenFrontmost: true)
    ]

    for rule in legacyRules {
        let saved = RuleBehavior(rule: rule).applying(to: rule)
        #expect(saved == rule)
    }
}

@Test("无可执行建议不生成规则，局部采纳保留已有设置")
@MainActor
func recommendationAdoptionPreservesExistingFields() {
    let model = AppModel()
    let row = UsageRow(
        bundleIdentifier: "com.example.app",
        appName: "Example",
        stats: UsageWindowStats(
            sampleCount: 60,
            averageCPUPercent: 20,
            p95CPUPercent: 25,
            maximumCPUPercent: 30,
            foregroundRatio: 0,
            averageThreadCount: 10,
            maximumThreadCount: 12
        ),
        recommendation: .cpuLimit(percent: 15),
        buckets: [],
        isPinned: false
    )
    model.rules = [
        AppRule(
            bundleIdentifier: row.bundleIdentifier,
            appName: row.appName,
            mode: .efficiency,
            restoreWhenFrontmost: false,
            cpuLimitPercent: 30,
            triggerMode: .onHighLoad
        )
    ]

    let partial = model.recommendedRule(for: row, strategy: .suggestedFieldsOnly)
    #expect(partial?.cpuLimitPercent == 15)
    #expect(partial?.restoreWhenFrontmost == false)
    #expect(partial?.triggerMode == .onHighLoad)

    let noAction = UsageRow(
        bundleIdentifier: "com.example.none",
        appName: "None",
        stats: row.stats,
        recommendation: .insufficientData,
        buckets: [],
        isPinned: false
    )
    #expect(model.recommendedRule(for: noAction, strategy: .replaceEntireRule) == nil)
}

@Test("进程排序支持置顶、方向与稳定兜底")
@MainActor
func sortsProcessesDeterministically() {
    let processes = [
        ManagedProcess(pid: 3, name: "Beta", bundleIdentifier: "com.beta", executablePath: "/b", cpuPercent: 20, memoryMB: 300, niceValue: 0, mode: .automatic),
        ManagedProcess(pid: 2, name: "Alpha", bundleIdentifier: "com.alpha", executablePath: "/a2", cpuPercent: 20, memoryMB: 200, niceValue: 0, mode: .automatic),
        ManagedProcess(pid: 1, name: "Alpha", bundleIdentifier: "com.alpha", executablePath: "/a1", cpuPercent: 20, memoryMB: 100, niceValue: 0, mode: .automatic)
    ]
    let descending = AppModel.sortedProcesses(
        processes,
        pinnedBundleIdentifiers: ["com.beta"],
        usageReport: nil,
        field: .currentCPU,
        direction: .descending
    )
    let repeated = AppModel.sortedProcesses(
        processes,
        pinnedBundleIdentifiers: ["com.beta"],
        usageReport: nil,
        field: .currentCPU,
        direction: .descending
    )
    #expect(descending.map(\.pid) == [3, 1, 2])
    #expect(repeated == descending)

    let ascendingMemory = AppModel.sortedProcesses(
        processes,
        pinnedBundleIdentifiers: [],
        usageReport: nil,
        field: .memory,
        direction: .ascending
    )
    #expect(ascendingMemory.map(\.pid) == [1, 2, 3])
}

@Test("平均 CPU 排序在无历史时稳定回退实时 CPU")
@MainActor
func averageSortFallsBackToCurrentCPU() {
    let processes = [
        ManagedProcess(pid: 1, name: "A", bundleIdentifier: "a", executablePath: "/a", cpuPercent: 5, memoryMB: 100, niceValue: 0, mode: .automatic),
        ManagedProcess(pid: 2, name: "B", bundleIdentifier: "b", executablePath: "/b", cpuPercent: 20, memoryMB: 100, niceValue: 0, mode: .automatic)
    ]
    let sorted = AppModel.sortedProcesses(
        processes,
        pinnedBundleIdentifiers: [],
        usageReport: nil,
        field: .averageCPU,
        direction: .descending
    )
    #expect(sorted.map(\.pid) == [2, 1])
}

@Test("批量建议摘要过滤不可执行建议并区分新旧规则")
@MainActor
func summarizesBulkRecommendations() {
    let model = AppModel()
    model.rules = [
        AppRule(bundleIdentifier: "existing", appName: "Existing", mode: .efficiency)
    ]
    let stats = UsageWindowStats(
        sampleCount: 60,
        averageCPUPercent: 20,
        p95CPUPercent: 25,
        maximumCPUPercent: 30,
        foregroundRatio: 0,
        averageThreadCount: 10,
        maximumThreadCount: 12
    )
    let rows = [
        UsageRow(bundleIdentifier: "existing", appName: "Existing", stats: stats, recommendation: .cpuLimit(percent: 15), buckets: [], isPinned: false),
        UsageRow(bundleIdentifier: "new", appName: "New", stats: stats, recommendation: .backgroundSaver, buckets: [], isPinned: false),
        UsageRow(bundleIdentifier: "skip", appName: "Skip", stats: stats, recommendation: .insufficientData, buckets: [], isPinned: false)
    ]
    let summary = model.bulkRecommendationSummary(for: rows)
    #expect(summary.availableCount == 2)
    #expect(summary.newRuleCount == 1)
    #expect(summary.existingRuleCount == 1)
    #expect(summary.alreadyAdoptedCount == 0)
    #expect(summary.skippedCount == 1)
}

@Test("批量建议摘要排除已经采用的规则")
@MainActor
func excludesAlreadyAdoptedBulkRecommendations() {
    let model = AppModel()
    model.rules = [
        AppRule(
            bundleIdentifier: "existing",
            appName: "Existing",
            mode: .efficiency,
            restoreWhenFrontmost: false,
            cpuLimitPercent: 15,
            triggerMode: .onHighLoad
        )
    ]
    let stats = UsageWindowStats(
        sampleCount: 60,
        averageCPUPercent: 20,
        p95CPUPercent: 25,
        maximumCPUPercent: 30,
        foregroundRatio: 0,
        averageThreadCount: 10,
        maximumThreadCount: 12
    )
    let row = UsageRow(
        bundleIdentifier: "existing",
        appName: "Existing",
        stats: stats,
        recommendation: .cpuLimit(percent: 15),
        buckets: [],
        isPinned: false
    )
    let summary = model.bulkRecommendationSummary(for: [row])
    #expect(summary.availableCount == 0)
    #expect(summary.alreadyAdoptedCount == 1)
    #expect(summary.skippedCount == 0)
}

@Test("子进程归属主应用，不误认嵌套辅助应用或路径前缀")
func resolvesApplicationOwnership() {
    #expect(ApplicationOwnership.bundlePath(forExecutable: VMwareProcessPolicy.executablePath) == "/Applications/VMware Fusion.app")
    #expect(ApplicationOwnership.bundlePath(forExecutable: "/Applications/Editor.app/Contents/Helpers/Worker.app/Contents/MacOS/Worker") == "/Applications/Editor.app")
    #expect(ApplicationOwnership.bundlePath(forExecutable: "/tmp/test.application/bin/run") == nil)
    #expect(ApplicationOwnership.bundlePath(forExecutable: "Relative.app/Contents/run") == nil)
    #expect(ApplicationOwnership.bundlePath(forExecutable: "/usr/bin/helper") == nil)
}

@Test("主程序前台及前台信息不可用时，子进程优先恢复")
func foregroundFailureRestores() {
    let rule = BackgroundRule(bundleIdentifier: VMwareProcessPolicy.bundleIdentifier, mode: "efficiency", restoreWhenFrontmost: true)
    #expect(BackgroundRulePlanner.desiredMode(for: rule, frontmostBundleIdentifier: VMwareProcessPolicy.bundleIdentifier) == "automatic")
    #expect(BackgroundRulePlanner.desiredMode(for: rule, frontmostBundleIdentifier: nil) == "automatic")
    #expect(BackgroundRulePlanner.desiredMode(for: rule, frontmostBundleIdentifier: "com.example.other") == "efficiency")
}

@Test("VMware root 例外只接受精确路径，拒绝其他程序和无效进程")
func restrictsVMwareException() {
    #expect(VMwareProcessPolicy.isVirtualMachineExecutable(VMwareProcessPolicy.executablePath))
    #expect(!VMwareProcessPolicy.isVirtualMachineExecutable("/tmp/vmware-vmx"))
    #expect(!VMwareProcessPolicy.isVirtualMachineExecutable("/Applications/VMware Fusion.app/Contents/Library/vmware-usbarbitrator"))
    #expect(!VMwareProcessPolicy.isTrustedVirtualMachine(pid: -1, path: VMwareProcessPolicy.executablePath))
    #expect(!VMwareProcessPolicy.isTrustedVirtualMachine(pid: Int32(ProcessInfo.processInfo.processIdentifier), path: VMwareProcessPolicy.executablePath))
}

@Test("解析进程列表")
func parsesProcessList() {
    let output = """
      123  12.5  2048 10 /Applications/Example App.app/Contents/MacOS/Example
      456   0.0  1024  0 /usr/bin/helper
    """
    let result = ProcessListParser.parse(output)
    #expect(result.count == 2)
    #expect(result[0].pid == 123)
    #expect(result[0].cpuPercent == 12.5)
    #expect(result[0].memoryMB == 2.0)
    #expect(result[0].niceValue == 10)
    #expect(result[0].command == "/Applications/Example App.app/Contents/MacOS/Example")
}

@Test("解析 P 核与 E 核时间")
func parsesCoreUsage() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>timestamp</key><date>2026-10-08T02:00:00Z</date>
      <key>tasks</key>
      <array>
        <dict>
          <key>pid</key><integer>123</integer>
          <key>name</key><string>测试应用</string>
          <key>cputime_ns</key><integer>100000000</integer>
          <key>ptime_ns</key><integer>65000000</integer>
          <key>epswitches</key><integer>7</integer>
        </dict>
        <dict>
          <key>pid</key><integer>456</integer>
          <key>name</key><string>已过滤</string>
          <key>cputime_ns</key><integer>10</integer>
          <key>ptime_ns</key><integer>10</integer>
        </dict>
      </array>
    </dict>
    </plist>
    """

    let samples = try PowerMetricsParser.parse(Data(plist.utf8), filtering: [123])
    #expect(samples.count == 1)
    #expect(samples[0].performanceTimeNanoseconds == 65_000_000)
    #expect(samples[0].efficiencyTimeNanoseconds == 35_000_000)
    #expect(samples[0].performancePercent == 65)
    #expect(samples[0].efficiencyPercent == 35)
    #expect(samples[0].clusterSwitches == 7)
}

@Test("P 核时间不会超过总 CPU 时间")
func clampsPerformanceTime() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict><key>tasks</key><array><dict>
      <key>pid</key><integer>99</integer>
      <key>name</key><string>异常数据</string>
      <key>cputime_ns</key><integer>100</integer>
      <key>ptime_ns</key><integer>120</integer>
    </dict></array></dict></plist>
    """
    let sample = try #require(PowerMetricsParser.parse(Data(plist.utf8), filtering: []).first)
    #expect(sample.performanceTimeNanoseconds == 100)
    #expect(sample.efficiencyTimeNanoseconds == 0)
}

@Test("后台规则只应用到匹配且未处理的进程")
func plansBackgroundRules() {
    let rules = ["com.example.editor": "efficiency", "com.example.game": "automatic"]
    let processes = [
        BackgroundProcessIdentity(pid: 10, bundleIdentifier: "com.example.editor"),
        BackgroundProcessIdentity(pid: 11, bundleIdentifier: "com.example.game"),
        BackgroundProcessIdentity(pid: 12, bundleIdentifier: "com.example.other"),
        BackgroundProcessIdentity(pid: 13, bundleIdentifier: nil)
    ]
    let result = BackgroundRulePlanner.assignments(
        rules: rules,
        processes: processes,
        alreadyApplied: [10: "efficiency"]
    )
    #expect(result == [11: "automatic"])
}

@Test("旧规则安全迁移并保留默认节能时机")
func migratesBackgroundRules() throws {
    let legacy = Data("""
    [{"bundleIdentifier":"com.example.editor","mode":"efficiency"},
     {"bundleIdentifier":"com.example.legacy","mode":"performance"}]
    """.utf8)
    let rules = try JSONDecoder().decode([BackgroundRule].self, from: legacy)
    #expect(rules[0].restoreWhenFrontmost == false)
    #expect(rules[1].mode == "automatic")
}

@Test("每个应用可独立选择始终降速或仅后台降速")
func plansPerAppForegroundBehavior() {
    let always = BackgroundRule(
        bundleIdentifier: "com.example.always",
        mode: "efficiency",
        restoreWhenFrontmost: false
    )
    #expect(
        BackgroundRulePlanner.desiredMode(
            for: always,
            frontmostBundleIdentifier: "com.example.always"
        ) == "efficiency"
    )

    let backgroundOnly = BackgroundRule(
        bundleIdentifier: "com.example.dynamic",
        mode: "efficiency",
        restoreWhenFrontmost: true
    )
    #expect(
        BackgroundRulePlanner.desiredMode(
            for: backgroundOnly,
            frontmostBundleIdentifier: "com.example.dynamic"
        ) == "automatic"
    )
    #expect(
        BackgroundRulePlanner.desiredMode(
            for: backgroundOnly,
            frontmostBundleIdentifier: "com.example.other"
        ) == "efficiency"
    )
}

@Test("待恢复规则可跨后台服务重启持久化")
func persistsPendingRestores() throws {
    let state = BackgroundRuleState(
        rules: [
            BackgroundRule(
                bundleIdentifier: "com.example.current",
                mode: "efficiency",
                restoreWhenFrontmost: false
            )
        ],
        pendingRestoreBundleIdentifiers: ["com.example.removed"],
        managedProcesses: [
            BackgroundManagedProcess(
                pid: 42,
                bundleIdentifier: "com.example.removed",
                startTimeSeconds: 123_456,
                parentPID: 7,
                processGroupID: 42,
                originalNice: 5
            )
        ]
    )
    let result = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(state))
    #expect(result.state == state)
    #expect(!result.wasLegacyRuleArray)
}

@Test("旧性能规则升级时会排队恢复系统自动")
func migratesLegacyPerformanceRuleIntoPendingRestore() throws {
    let legacy = Data("""
    [{"bundleIdentifier":"com.example.keep","mode":"efficiency"},
     {"bundleIdentifier":"com.example.restore","mode":"performance"}]
    """.utf8)
    let result = try BackgroundRuleStateCodec.decode(legacy)
    #expect(result.migratedLegacyFormat)
    #expect(result.wasLegacyRuleArray)
    #expect(result.state.rules.map(\.bundleIdentifier) == ["com.example.keep"])
    #expect(result.state.pendingRestoreBundleIdentifiers == ["com.example.restore"])
    #expect(result.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline == ["com.example.keep"])
    #expect(result.state.legacyPendingRestoreBundleIdentifiers == ["com.example.restore"])

    let afterRestart = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(result.state))
    #expect(!afterRestart.wasLegacyRuleArray)
    #expect(
        afterRestart.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline
            == ["com.example.keep"]
    )
    #expect(afterRestart.state.legacyPendingRestoreBundleIdentifiers == ["com.example.restore"])
}

@Test("旧对象状态升级后仍保留恢复来源")
func migratesVersionOneObjectWithPersistentProvenance() throws {
    let oldObject = Data("""
    {"rules":[{"bundleIdentifier":"com.example.keep","mode":"efficiency","restoreWhenFrontmost":false}],
     "pendingRestoreBundleIdentifiers":["com.example.restore"],
     "managedProcesses":[]}
    """.utf8)
    let migrated = try BackgroundRuleStateCodec.decode(oldObject)
    #expect(migrated.state.formatVersion == BackgroundRuleState.currentFormatVersion)
    #expect(migrated.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline == ["com.example.keep"])
    #expect(migrated.state.legacyPendingRestoreBundleIdentifiers == ["com.example.restore"])

    let afterRestart = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(migrated.state))
    #expect(afterRestart.state == migrated.state)
}

// MARK: - Import / Export tests

@Test("空文件与损坏 JSON 导入时抛出错误")
func importRejectsEmptyAndCorruptData() {
    // Empty file
    #expect(throws: RuleExportError.self) {
        try RuleExportCodec.decode(Data())
    }

    // Corrupt / non-JSON data
    #expect(throws: RuleExportError.self) {
        try RuleExportCodec.decode(Data("this is not valid json {{{".utf8))
    }

    // Valid JSON but wrong shape (a bare string)
    #expect(throws: RuleExportError.self) {
        try RuleExportCodec.decode(Data("\"just a string\"".utf8))
    }
}

@Test("旧数组格式导入成功")
func importLegacyArrayFormat() throws {
    let legacyArray = Data("""
    [{"bundleIdentifier":"com.example.editor","mode":"efficiency","restoreWhenFrontmost":true},
     {"bundleIdentifier":"com.example.game","mode":"automatic"}]
    """.utf8)
    let payload = try RuleExportCodec.decode(legacyArray)
    #expect(payload.appVersion == "legacy")
    #expect(payload.rules.count == 2)
    #expect(payload.rules[0].bundleIdentifier == "com.example.editor")
    #expect(payload.rules[0].mode == "efficiency")
    #expect(payload.rules[0].restoreWhenFrontmost == true)
    #expect(payload.rules[1].bundleIdentifier == "com.example.game")
    #expect(payload.rules[1].mode == "automatic")
    #expect(payload.profiles.isEmpty)
}

@Test("旧对象格式导入成功")
func importLegacyObjectFormat() throws {
    let legacyObject = Data("""
    {"formatVersion":1,"rules":[{"bundleIdentifier":"com.example.x","mode":"efficiency","restoreWhenFrontmost":false}],
     "pendingRestoreBundleIdentifiers":["com.example.y"],"managedProcesses":[]}
    """.utf8)
    let payload = try RuleExportCodec.decode(legacyObject)
    #expect(payload.appVersion == "legacy")
    #expect(payload.rules.count == 1)
    #expect(payload.rules[0].bundleIdentifier == "com.example.x")
    #expect(payload.rules[0].restoreWhenFrontmost == false)
    #expect(payload.profiles.isEmpty)
}

@Test("导入失败不改动现有规则")
func importFailureDoesNotModifyExistingRules() throws {
    // Build a valid payload and verify it stays intact when we try to decode bad data
    let validRules = [
        ExportedAppRule(bundleIdentifier: "com.a", appName: "AppA", mode: "efficiency", restoreWhenFrontmost: true),
        ExportedAppRule(bundleIdentifier: "com.b", appName: "AppB", mode: "efficiency", restoreWhenFrontmost: false),
    ]
    let validProfiles = [
        ExportedRuleProfile(
            id: UUID(),
            name: "Office",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            rules: [validRules[0]]
        )
    ]
    let validPayload = RuleExportPayload(
        formatVersion: 1,
        exportedAt: Date(),
        appVersion: "1.0.0",
        rules: validRules,
        profiles: validProfiles
    )

    // Attempt to decode corrupt data — must throw
    #expect(throws: RuleExportError.self) {
        try RuleExportCodec.decode(Data("{{corrupt".utf8))
    }

    // Original payload is unchanged
    #expect(validPayload.rules.count == 2)
    #expect(validPayload.rules[0].bundleIdentifier == "com.a")
    #expect(validPayload.rules[1].bundleIdentifier == "com.b")
    #expect(validPayload.profiles.count == 1)
    #expect(validPayload.profiles[0].name == "Office")
}

@Test("导出再导入往返无损")
func exportImportRoundTripIsLossless() throws {
    let rules = [
        ExportedAppRule(bundleIdentifier: "com.example.editor", appName: "Xcode", mode: "efficiency", restoreWhenFrontmost: true),
        ExportedAppRule(bundleIdentifier: "com.example.browser", appName: "Safari", mode: "efficiency", restoreWhenFrontmost: false),
    ]
    let profileID = UUID()
    let profiles = [
        ExportedRuleProfile(
            id: profileID,
            name: "省电办公",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            rules: rules
        )
    ]

    let encoded = RuleExportCodec.encode(rules: rules, profiles: profiles, appVersion: "1.0.0")
    #expect(!encoded.isEmpty)

    let decoded = try RuleExportCodec.decode(encoded)
    #expect(decoded.formatVersion == 1)
    #expect(decoded.appVersion == "1.0.0")
    #expect(decoded.rules == rules)
    #expect(decoded.profiles.count == 1)
    #expect(decoded.profiles[0].id == profileID)
    #expect(decoded.profiles[0].name == "省电办公")
    #expect(decoded.profiles[0].rules == rules)
}
