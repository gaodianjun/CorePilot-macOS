import AppKit
import CorePilotShared
import Foundation

enum ProcessService {
    static func loadProcesses() async -> [ManagedProcess] {
        let snapshots = await loadSnapshots()
        let apps = await MainActor.run { NSWorkspace.shared.runningApplications }
        let appByPID = Dictionary(uniqueKeysWithValues: apps.map { ($0.processIdentifier, $0) })

        return snapshots.compactMap { snapshot in
            guard snapshot.pid != ProcessInfo.processInfo.processIdentifier else { return nil }
            let app = appByPID[snapshot.pid]
            let fallbackName = URL(fileURLWithPath: snapshot.command).lastPathComponent
            let name = app?.localizedName ?? (fallbackName.isEmpty ? snapshot.command : fallbackName)
            guard !name.isEmpty else { return nil }

            return ManagedProcess(
                pid: snapshot.pid,
                name: name,
                bundleIdentifier: app?.bundleIdentifier ?? ApplicationOwnership.bundleIdentifier(forExecutable: snapshot.command),
                executablePath: app?.executableURL?.path ?? snapshot.command,
                cpuPercent: snapshot.cpuPercent,
                memoryMB: snapshot.memoryMB,
                niceValue: snapshot.niceValue,
                mode: snapshot.niceValue >= 10 ? .efficiency : .automatic
            )
        }
        .sorted {
            if $0.cpuPercent == $1.cpuPercent { return $0.name.localizedCompare($1.name) == .orderedAscending }
            return $0.cpuPercent > $1.cpuPercent
        }
    }

    private static func loadSnapshots() async -> [ProcessSnapshot] {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-axo", "pid=,pcpu=,rss=,ni=,comm="]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()

            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0,
                      let output = String(data: data, encoding: .utf8) else { return [] }
                return ProcessListParser.parse(output)
            } catch {
                return []
            }
        }.value
    }

    static func parse(_ output: String) -> [ProcessSnapshot] {
        ProcessListParser.parse(output)
    }
}
