import CorePilotShared
import Foundation

enum CoreMonitorService {
    static func ping() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            let connection = NSXPCConnection(
                machServiceName: corePilotHelperMachService,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.ping { available in
                connection.invalidate()
                continuation.resume(returning: available)
            }
        }
    }

    static func sample(processIDs: [Int32], intervalMilliseconds: Int = 1_000) async throws -> [CoreUsageSample] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[CoreUsageSample], Error>) in
            let connection = NSXPCConnection(
                machServiceName: corePilotHelperMachService,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.interruptionHandler = {
                connection.invalidate()
            }
            connection.invalidationHandler = {}
            connection.resume()

            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }

            proxy.sampleCoreUsage(
                processIDs: processIDs.map(NSNumber.init(value:)),
                intervalMilliseconds: intervalMilliseconds
            ) { data, errorMessage in
                defer { connection.invalidate() }
                if let errorMessage {
                    continuation.resume(throwing: MonitorError.helperMessage(errorMessage))
                    return
                }
                guard let data else {
                    continuation.resume(throwing: MonitorError.invalidResponse)
                    return
                }
                do {
                    continuation.resume(returning: try JSONDecoder().decode([CoreUsageSample].self, from: data))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func sampleWithAdministratorAuthorization(
        processIDs: [Int32],
        intervalMilliseconds: Int = 1_000
    ) async throws -> [CoreUsageSample] {
        let interval = max(500, min(intervalMilliseconds, 5_000))
        let command = "/usr/bin/powermetrics -n 1 -i \(interval) --samplers tasks --show-process-amp --show-process-ipc --format plist"
        let escapedCommand = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedCommand)\" with administrator privileges"

        let data: Data = try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let errorData = errors.fileHandleForReading.readDataToEndOfFile()
                let detail = String(data: errorData, encoding: .utf8) ?? "管理员授权已取消。"
                throw MonitorError.helperMessage(detail.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return data
        }.value
        return try PowerMetricsParser.parse(data, filtering: Set(processIDs))
    }

    static func applyPolicy(_ mode: SchedulingMode, processIDs: [Int32]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NSXPCConnection(
                machServiceName: corePilotHelperMachService,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.applyPolicy(mode: mode.rawValue, processIDs: processIDs.map(NSNumber.init(value:))) { message in
                defer { connection.invalidate() }
                if let message {
                    continuation.resume(throwing: MonitorError.helperMessage(message))
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    static func updateRules(_ rules: [BackgroundRule]) async throws {
        let data = try JSONEncoder().encode(rules)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NSXPCConnection(
                machServiceName: corePilotHelperMachService,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.updateRules(encodedRules: data) { message in
                defer { connection.invalidate() }
                if let message {
                    continuation.resume(throwing: MonitorError.helperMessage(message))
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    static func fetchHistory() async throws -> FetchHistoryPayload {
        try await withCheckedThrowingContinuation { continuation in
            let connection = NSXPCConnection(
                machServiceName: corePilotHelperMachService,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.fetchHistory { data, errorMessage in
                defer { connection.invalidate() }
                if let errorMessage {
                    continuation.resume(throwing: MonitorError.helperMessage(errorMessage))
                    return
                }
                guard let data else {
                    continuation.resume(throwing: MonitorError.invalidResponse)
                    return
                }
                do {
                    continuation.resume(returning: try JSONDecoder().decode(FetchHistoryPayload.self, from: data))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func updateGlobalSettings(_ settings: BackgroundGlobalSettings) async throws {
        let data = try JSONEncoder().encode(settings)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NSXPCConnection(machServiceName: corePilotHelperMachService, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.updateGlobalSettings(encodedSettings: data) { message in
                defer { connection.invalidate() }
                if let message { continuation.resume(throwing: MonitorError.helperMessage(message)) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    static func fetchGlobalSettings() async throws -> BackgroundGlobalSettings {
        try await withCheckedThrowingContinuation { continuation in
            let connection = NSXPCConnection(machServiceName: corePilotHelperMachService, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.fetchGlobalSettings { data, message in
                defer { connection.invalidate() }
                if let message { continuation.resume(throwing: MonitorError.helperMessage(message)); return }
                guard let data else { continuation.resume(throwing: MonitorError.invalidResponse); return }
                do { continuation.resume(returning: try JSONDecoder().decode(BackgroundGlobalSettings.self, from: data)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func updateIdleState(_ isIdle: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NSXPCConnection(machServiceName: corePilotHelperMachService, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.updateIdleState(isIdle: isIdle) { message in
                defer { connection.invalidate() }
                if let message { continuation.resume(throwing: MonitorError.helperMessage(message)) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    static func sampleSensors(_ request: SensorSamplingRequest) async throws -> SensorMetrics {
        let data = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            let connection = NSXPCConnection(machServiceName: corePilotHelperMachService, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.sampleSensors(encodedRequest: data) { response, message in
                defer { connection.invalidate() }
                if let message { continuation.resume(throwing: MonitorError.helperMessage(message)); return }
                guard let response else { continuation.resume(throwing: MonitorError.invalidResponse); return }
                do { continuation.resume(returning: try JSONDecoder().decode(SensorMetrics.self, from: response)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func clearRulesAndRestore() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NSXPCConnection(
                machServiceName: corePilotHelperMachService,
                options: .privileged
            )
            connection.remoteObjectInterface = NSXPCInterface(with: CorePilotHelperProtocol.self)
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                connection.invalidate()
                continuation.resume(throwing: error)
            }) as? CorePilotHelperProtocol else {
                connection.invalidate()
                continuation.resume(throwing: MonitorError.helperUnavailable)
                return
            }
            proxy.clearRulesAndRestore { message in
                defer { connection.invalidate() }
                if let message {
                    continuation.resume(throwing: MonitorError.helperMessage(message))
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }
}

enum MonitorError: LocalizedError {
    case helperUnavailable
    case helperMessage(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .helperUnavailable: "后台规则服务不可用，请先在芯控中使用管理员授权安装或更新后台服务。"
        case .helperMessage(let message): message
        case .invalidResponse: "后台监控服务返回了无效数据。"
        }
    }
}
