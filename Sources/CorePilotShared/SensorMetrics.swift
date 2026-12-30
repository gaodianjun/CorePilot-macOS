import Foundation

public struct SensorMetrics: Codable, Hashable, Sendable {
    public let sampledAt: Date
    public let cpuPowerMilliwatts: Double?
    public let dieTemperatureCelsius: Double?
    public let thermalPressure: String?
    public let batteryDischargeWatts: Double?
    public let memoryUsedBytes: UInt64?
    public let networkBytesPerSecond: Double?

    public init(
        sampledAt: Date,
        cpuPowerMilliwatts: Double? = nil,
        dieTemperatureCelsius: Double? = nil,
        thermalPressure: String? = nil,
        batteryDischargeWatts: Double? = nil,
        memoryUsedBytes: UInt64? = nil,
        networkBytesPerSecond: Double? = nil
    ) {
        self.sampledAt = sampledAt
        self.cpuPowerMilliwatts = cpuPowerMilliwatts
        self.dieTemperatureCelsius = dieTemperatureCelsius
        self.thermalPressure = thermalPressure
        self.batteryDischargeWatts = batteryDischargeWatts
        self.memoryUsedBytes = memoryUsedBytes
        self.networkBytesPerSecond = networkBytesPerSecond
    }
}

public struct SensorSamplingRequest: Codable, Hashable, Sendable {
    public let temperature: Bool
    public let power: Bool

    public init(temperature: Bool, power: Bool) {
        self.temperature = temperature
        self.power = power
    }

    public var needsPowerMetrics: Bool {
        temperature || power
    }
}

public struct EnergyImpactInputs: Hashable, Sendable {
    public let cpuPercent: Double
    public let wakeupsPerSecond: Double
    public let networkBytesPerSecond: Double
    public let diskBytesPerSecond: Double

    public init(
        cpuPercent: Double,
        wakeupsPerSecond: Double,
        networkBytesPerSecond: Double,
        diskBytesPerSecond: Double
    ) {
        self.cpuPercent = cpuPercent
        self.wakeupsPerSecond = wakeupsPerSecond
        self.networkBytesPerSecond = networkBytesPerSecond
        self.diskBytesPerSecond = diskBytesPerSecond
    }
}

public struct EnergyImpactScore: Hashable, Sendable {
    public let total: Double
    public let cpuContribution: Double
    public let wakeupContribution: Double
    public let networkContribution: Double
    public let diskContribution: Double

    public init(
        total: Double,
        cpuContribution: Double,
        wakeupContribution: Double,
        networkContribution: Double,
        diskContribution: Double
    ) {
        self.total = total
        self.cpuContribution = cpuContribution
        self.wakeupContribution = wakeupContribution
        self.networkContribution = networkContribution
        self.diskContribution = diskContribution
    }
}

public enum EnergyImpactCalculator {
    public static func score(_ inputs: EnergyImpactInputs) -> EnergyImpactScore {
        let cpu = max(0, inputs.cpuPercent) * 0.55
        let wakeups = min(100, max(0, inputs.wakeupsPerSecond) / 10) * 0.25
        let network = logarithmicContribution(bytesPerSecond: inputs.networkBytesPerSecond) * 0.10
        let disk = logarithmicContribution(bytesPerSecond: inputs.diskBytesPerSecond) * 0.10
        return EnergyImpactScore(
            total: cpu + wakeups + network + disk,
            cpuContribution: cpu,
            wakeupContribution: wakeups,
            networkContribution: network,
            diskContribution: disk
        )
    }

    private static func logarithmicContribution(bytesPerSecond: Double) -> Double {
        guard bytesPerSecond > 0 else { return 0 }
        return min(100, log10(1 + bytesPerSecond) / 7 * 100)
    }
}

public enum PowerMetricsSensorParser {
    public static func parse(_ data: Data) throws -> SensorMetrics {
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dictionaries = dictionaries(in: plist)
        let timestamp = value(forKeys: ["timestamp"], in: dictionaries) as? Date ?? Date()
        return SensorMetrics(
            sampledAt: timestamp,
            cpuPowerMilliwatts: number(
                forKeys: ["cpu_power", "cpu_power_mw", "cpu_power_mW", "CPU Power"],
                in: dictionaries
            ),
            dieTemperatureCelsius: number(
                forKeys: ["die_temperature", "die_temp", "temperature_celsius", "CPU die temperature"],
                in: dictionaries
            ),
            thermalPressure: string(
                forKeys: ["thermal_pressure", "thermal_state", "pressure_level"],
                in: dictionaries
            )
        )
    }

    private static func dictionaries(in value: Any) -> [[String: Any]] {
        var result: [[String: Any]] = []
        if let dictionary = value as? [String: Any] {
            result.append(dictionary)
            for child in dictionary.values {
                result.append(contentsOf: dictionaries(in: child))
            }
        } else if let array = value as? [Any] {
            for child in array {
                result.append(contentsOf: dictionaries(in: child))
            }
        }
        return result
    }

    private static func value(forKeys keys: [String], in dictionaries: [[String: Any]]) -> Any? {
        for dictionary in dictionaries {
            for key in keys {
                if let value = dictionary[key] { return value }
            }
        }
        return nil
    }

    private static func number(forKeys keys: [String], in dictionaries: [[String: Any]]) -> Double? {
        guard let value = value(forKeys: keys, in: dictionaries) else { return nil }
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func string(forKeys keys: [String], in dictionaries: [[String: Any]]) -> String? {
        value(forKeys: keys, in: dictionaries) as? String
    }
}
