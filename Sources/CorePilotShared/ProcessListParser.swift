import Foundation

public struct ProcessSnapshot: Sendable {
    public let pid: Int32
    public let cpuPercent: Double
    public let memoryMB: Double
    public let niceValue: Int32
    public let command: String

    public init(pid: Int32, cpuPercent: Double, memoryMB: Double, niceValue: Int32, command: String) {
        self.pid = pid
        self.cpuPercent = cpuPercent
        self.memoryMB = memoryMB
        self.niceValue = niceValue
        self.command = command
    }
}

public enum ProcessListParser {
    public static func parse(_ output: String) -> [ProcessSnapshot] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(maxSplits: 4, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 5,
                  let pid = Int32(fields[0]),
                  let cpu = Double(fields[1]),
                  let rssKB = Double(fields[2]),
                  let niceValue = Int32(fields[3]) else { return nil }
            return ProcessSnapshot(
                pid: pid,
                cpuPercent: cpu,
                memoryMB: rssKB / 1024,
                niceValue: niceValue,
                command: String(fields[4])
            )
        }
    }
}
