import CorePilotShared
import Foundation

/// 跨 tick 的 CPU 时间快照，差分前必须校验进程同一性（pid + 启动时间）。
struct CPUSnapshot {
    let pid: Int32
    let startTimeSeconds: UInt64
    let cpuTimeSeconds: Double
    let sampleDate: Date
}

/// CPU 差分纯逻辑：用 PROC_PIDTASKINFO 累计 CPU 时间做 tick 间差分。
/// 差分口径与 ps 一致（单核基准：100 = 1 核满载）。
enum HistoryCollector {
    /// 两次快照间的最大可信间隔（秒）。超过即说明跨了睡眠/长时间断档，
    /// 差分无意义，调用方应重置基线。
    static let maxSnapshotInterval: TimeInterval = 120

    /// 计算单进程 CPU 百分比；基线缺失/进程换代/间隔异常时返回 0 并让调用方重置基线。
    static func cpuPercent(
        process: RunningUserProcess,
        last: CPUSnapshot?
    ) -> Double {
        guard let last,
              last.pid == process.pid,
              last.startTimeSeconds == process.startTimeSeconds else { return 0 }
        let interval = process.sampleDate.timeIntervalSince(last.sampleDate)
        guard interval >= 1 else { return 0 }
        guard interval <= maxSnapshotInterval else { return 0 }
        return UsageHistoryCodec.cpuPercent(
            previousCPUTimeSeconds: last.cpuTimeSeconds,
            currentCPUTimeSeconds: process.cpuTimeSeconds,
            intervalSeconds: interval
        )
    }

    /// 判断快照是否仍有效（进程同身份且间隔在窗口内）；无效则调用方重置基线。
    static func isUsableBaseline(_ last: CPUSnapshot?, for process: RunningUserProcess) -> Bool {
        guard let last,
              last.pid == process.pid,
              last.startTimeSeconds == process.startTimeSeconds else { return false }
        let interval = process.sampleDate.timeIntervalSince(last.sampleDate)
        return (1...maxSnapshotInterval).contains(interval)
    }
}
