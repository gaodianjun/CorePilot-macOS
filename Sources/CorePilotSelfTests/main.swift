import CorePilotShared
import Darwin
import Foundation

enum SelfTestError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        switch self { case .failed(let message): message }
    }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw SelfTestError.failed(message) }
}

func testProcessParser() throws {
    let output = """
      123  12.5  2048 10 /Applications/Example App.app/Contents/MacOS/Example
      456   0.0  1024  0 /usr/bin/helper
    """
    let result = ProcessListParser.parse(output)
    try expect(result.count == 2, "进程数量解析错误")
    try expect(result[0].pid == 123, "PID 解析错误")
    try expect(result[0].cpuPercent == 12.5, "CPU 解析错误")
    try expect(result[0].memoryMB == 2, "内存解析错误")
    try expect(result[0].niceValue == 10, "NI 优先级解析错误")
    try expect(result[0].command.contains("Example App.app"), "带空格的命令路径解析错误")
}

func testCoreUsageParser() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict><key>tasks</key><array>
      <dict><key>pid</key><integer>123</integer><key>name</key><string>测试应用</string>
      <key>cputime_ns</key><integer>100000000</integer><key>ptime_ns</key><integer>65000000</integer>
      <key>epswitches</key><integer>7</integer></dict>
      <dict><key>pid</key><integer>456</integer><key>name</key><string>过滤项</string>
      <key>cputime_ns</key><integer>10</integer><key>ptime_ns</key><integer>10</integer></dict>
    </array></dict></plist>
    """
    let samples = try PowerMetricsParser.parse(Data(plist.utf8), filtering: [123])
    try expect(samples.count == 1, "核心采样过滤错误")
    try expect(samples[0].performanceTimeNanoseconds == 65_000_000, "P 核时间解析错误")
    try expect(samples[0].efficiencyTimeNanoseconds == 35_000_000, "E 核时间解析错误")
    try expect(samples[0].clusterSwitches == 7, "核心簇切换次数解析错误")
}

func testCoreUsageClamp() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict><key>tasks</key><array><dict>
      <key>pid</key><integer>99</integer><key>name</key><string>异常数据</string>
      <key>cputime_ns</key><integer>100</integer><key>ptime_ns</key><integer>120</integer>
    </dict></array></dict></plist>
    """
    guard let sample = try PowerMetricsParser.parse(Data(plist.utf8), filtering: []).first else {
        throw SelfTestError.failed("未解析到异常采样数据")
    }
    try expect(sample.performanceTimeNanoseconds == 100, "P 核时间未限制在总时间以内")
    try expect(sample.efficiencyTimeNanoseconds == 0, "E 核时间出现下溢")
}

func testBackgroundRulePlanner() throws {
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
    try expect(result == [11: "automatic"], "后台规则匹配或去重错误")
}

func testBackgroundRuleMigration() throws {
    let legacy = Data("""
    [{"bundleIdentifier":"com.example.editor","mode":"efficiency"},
     {"bundleIdentifier":"com.example.legacy","mode":"performance"}]
    """.utf8)
    let rules = try JSONDecoder().decode([BackgroundRule].self, from: legacy)
    try expect(rules.count == 2, "旧规则迁移数量错误")
    try expect(rules[0].restoreWhenFrontmost == false, "旧规则不应自动启用前台恢复")
    try expect(rules[1].mode == "automatic", "旧性能模式未安全迁移到系统自动")
}

func testPerAppForegroundPolicy() throws {
    let always = BackgroundRule(
        bundleIdentifier: "com.example.always",
        mode: "efficiency",
        restoreWhenFrontmost: false
    )
    try expect(
        BackgroundRulePlanner.desiredMode(for: always, frontmostBundleIdentifier: "com.example.always") == "efficiency",
        "始终降速规则在前台不应恢复"
    )

    let backgroundOnly = BackgroundRule(
        bundleIdentifier: "com.example.dynamic",
        mode: "efficiency",
        restoreWhenFrontmost: true
    )
    try expect(
        BackgroundRulePlanner.desiredMode(for: backgroundOnly, frontmostBundleIdentifier: "com.example.dynamic") == "automatic",
        "仅后台降速规则在前台未恢复"
    )
    try expect(
        BackgroundRulePlanner.desiredMode(for: backgroundOnly, frontmostBundleIdentifier: "com.example.other") == "efficiency",
        "仅后台降速规则在后台未进入降速"
    )
    try expect(
        BackgroundRulePlanner.desiredMode(for: backgroundOnly, frontmostBundleIdentifier: nil) == "automatic",
        "无法识别前台应用时应采用安全的系统自动模式"
    )
}

func testPendingRestorePersistence() throws {
    let state = BackgroundRuleState(
        rules: [
            BackgroundRule(
                bundleIdentifier: "com.example.current",
                mode: "efficiency"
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
    try expect(result.state == state, "待恢复规则状态无法跨后台服务重启持久化")
    try expect(!result.wasLegacyRuleArray, "新版对象状态不应被误判为旧数组规则")
}

func testLegacyPerformanceRestoreMigration() throws {
    let legacy = Data("""
    [{"bundleIdentifier":"com.example.keep","mode":"efficiency"},
     {"bundleIdentifier":"com.example.restore","mode":"performance"}]
    """.utf8)
    let result = try BackgroundRuleStateCodec.decode(legacy)
    try expect(result.migratedLegacyFormat, "旧后台规则文件未标记为待迁移")
    try expect(result.wasLegacyRuleArray, "旧数组规则来源未被正确识别")
    try expect(
        result.state.rules.map(\.bundleIdentifier) == ["com.example.keep"],
        "旧节能规则迁移错误"
    )
    try expect(
        result.state.pendingRestoreBundleIdentifiers == ["com.example.restore"],
        "旧性能规则未排队恢复系统自动"
    )
    try expect(
        result.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline == ["com.example.keep"],
        "旧节能规则的恢复基线来源未持久化"
    )
    try expect(
        result.state.legacyPendingRestoreBundleIdentifiers == ["com.example.restore"],
        "旧性能规则的恢复来源未持久化"
    )
    let afterRestart = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(result.state))
    try expect(!afterRestart.wasLegacyRuleArray, "重启后的新版状态不应仍被识别为旧数组")
    try expect(
        afterRestart.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline == ["com.example.keep"],
        "后台服务重启后丢失旧节能规则恢复基线"
    )
    try expect(
        afterRestart.state.legacyPendingRestoreBundleIdentifiers == ["com.example.restore"],
        "后台服务重启后丢失旧性能规则恢复来源"
    )
}

func testVersionOneObjectMigration() throws {
    let oldObject = Data("""
    {"rules":[{"bundleIdentifier":"com.example.keep","mode":"efficiency","restoreWhenFrontmost":false}],
     "pendingRestoreBundleIdentifiers":["com.example.restore"],
     "managedProcesses":[]}
    """.utf8)
    let migrated = try BackgroundRuleStateCodec.decode(oldObject)
    try expect(
        migrated.state.formatVersion == BackgroundRuleState.currentFormatVersion,
        "旧对象状态未升级到当前格式"
    )
    try expect(
        migrated.state.legacyRuleBundleIdentifiersNeedingDefaultBaseline == ["com.example.keep"],
        "旧对象状态丢失节能规则恢复来源"
    )
    try expect(
        migrated.state.legacyPendingRestoreBundleIdentifiers == ["com.example.restore"],
        "旧对象状态丢失待恢复规则来源"
    )
    let afterRestart = try BackgroundRuleStateCodec.decode(JSONEncoder().encode(migrated.state))
    try expect(afterRestart.state == migrated.state, "旧对象迁移结果无法跨后台服务重启保留")
}

do {
    try testProcessParser()
    try testCoreUsageParser()
    try testCoreUsageClamp()
    try testBackgroundRulePlanner()
    try testBackgroundRuleMigration()
    try testPerAppForegroundPolicy()
    try testPendingRestorePersistence()
    try testLegacyPerformanceRestoreMigration()
    try testVersionOneObjectMigration()
    print("芯控自测通过：9/9")
} catch {
    fputs("芯控自测失败：\(error.localizedDescription)\n", stderr)
    exit(1)
}
