import Foundation

enum PolicyService {
    static func apply(_ mode: SchedulingMode, to processID: Int32) async throws {
        guard kill(processID, 0) == 0 else { throw PolicyError.processEnded }

        switch mode {
        case .efficiency, .backgroundPause:
            try await runDirect("/usr/sbin/taskpolicy", ["-b", "-p", String(processID)])
            do {
                try await runDirect("/usr/bin/renice", ["10", "-p", String(processID)])
            } catch {
                try? await runDirect("/usr/sbin/taskpolicy", ["-B", "-p", String(processID)])
                throw error
            }
        case .automatic:
            try await runAuthorized([
                "/usr/sbin/taskpolicy -B -p \(processID)",
                "/usr/bin/renice 0 -p \(processID)"
            ])
        }
    }

    static func apply(_ mode: SchedulingMode, to processIDs: [Int32]) async throws {
        let activePIDs = processIDs.filter { kill($0, 0) == 0 }
        guard !activePIDs.isEmpty else { return }

        if mode == .efficiency || mode == .backgroundPause {
            for pid in activePIDs {
                try await runDirect("/usr/sbin/taskpolicy", ["-b", "-p", String(pid)])
                try await runDirect("/usr/bin/renice", ["10", "-p", String(pid)])
            }
            return
        }

        let commands = activePIDs.flatMap { pid in
            [
                "/usr/sbin/taskpolicy -B -p \(pid)",
                "/usr/bin/renice 0 -p \(pid)"
            ]
        }
        try await runAuthorized(commands)
    }

    private static func runDirect(_ executable: String, _ arguments: [String]) async throws {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let errorPipe = Pipe()
            process.standardError = errorPipe
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let detail = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw PolicyError.commandFailed(detail)
            }
        }.value
    }

    private static func runAuthorized(_ commands: [String]) async throws {
        let shell = commands.joined(separator: " && ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(shell)\" with administrator privileges"

        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let errorPipe = Pipe()
            process.standardError = errorPipe
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let detail = String(data: data, encoding: .utf8) ?? ""
                if detail.contains("User canceled") || detail.contains("-128") {
                    throw PolicyError.authorizationCancelled
                }
                throw PolicyError.commandFailed(detail.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
    }
}
