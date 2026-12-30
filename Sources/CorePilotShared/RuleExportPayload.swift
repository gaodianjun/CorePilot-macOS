import Foundation

// MARK: - Export payload structures (shared between app, tests, and helper)

/// A single rule entry in the export payload.
/// Mode is stored as a raw string to keep this type decoupled from the app-level `SchedulingMode` enum.
public struct ExportedAppRule: Codable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let appName: String
    public let mode: String
    public let restoreWhenFrontmost: Bool
    public let cpuLimitPercent: Int?
    public let triggerMode: String

    public init(
        bundleIdentifier: String,
        appName: String,
        mode: String,
        restoreWhenFrontmost: Bool,
        cpuLimitPercent: Int? = nil,
        triggerMode: String = BackgroundRule.alwaysTrigger
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.mode = mode
        self.restoreWhenFrontmost = restoreWhenFrontmost
        self.cpuLimitPercent = cpuLimitPercent
        self.triggerMode = triggerMode
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier, appName, mode, restoreWhenFrontmost, cpuLimitPercent, triggerMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        appName = try container.decode(String.self, forKey: .appName)
        mode = try container.decode(String.self, forKey: .mode)
        restoreWhenFrontmost = try container.decodeIfPresent(Bool.self, forKey: .restoreWhenFrontmost) ?? false
        cpuLimitPercent = try container.decodeIfPresent(Int.self, forKey: .cpuLimitPercent)
        triggerMode = try container.decodeIfPresent(String.self, forKey: .triggerMode)
            ?? BackgroundRule.alwaysTrigger
    }
}

/// A saved configuration profile in the export payload.
public struct ExportedRuleProfile: Codable, Hashable, Sendable {
    public let id: UUID
    public let name: String
    public let createdAt: Date
    public let rules: [ExportedAppRule]

    public init(
        id: UUID,
        name: String,
        createdAt: Date,
        rules: [ExportedAppRule]
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.rules = rules
    }
}

/// The top-level JSON structure for rule and profile import/export.
public struct RuleExportPayload: Codable, Hashable, Sendable {
    public let formatVersion: Int
    public let exportedAt: Date
    public let appVersion: String
    public let rules: [ExportedAppRule]
    public let profiles: [ExportedRuleProfile]

    public init(
        formatVersion: Int,
        exportedAt: Date,
        appVersion: String,
        rules: [ExportedAppRule],
        profiles: [ExportedRuleProfile]
    ) {
        self.formatVersion = formatVersion
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.rules = rules
        self.profiles = profiles
    }
}

// MARK: - Errors

public enum RuleExportError: LocalizedError {
    case emptyFile
    case invalidJSON
    case unsupportedFormat

    public var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "文件为空，无法导入。"
        case .invalidJSON:
            return "文件不是有效的 JSON，无法识别。"
        case .unsupportedFormat:
            return "文件格式不受支持。"
        }
    }
}

// MARK: - Codec

public enum RuleExportCodec {
    public static let currentFormatVersion = 1

    /// Encodes rules and profiles into a JSON payload suitable for export.
    public static func encode(
        rules: [ExportedAppRule],
        profiles: [ExportedRuleProfile],
        appVersion: String
    ) -> Data {
        let payload = RuleExportPayload(
            formatVersion: currentFormatVersion,
            exportedAt: Date(),
            appVersion: appVersion,
            rules: rules,
            profiles: profiles
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return Data() }
        return data
    }

    /// Decodes a JSON file, supporting:
    /// 1. New `RuleExportPayload` format (formatVersion >= 1)
    /// 2. Legacy array format: `[{"bundleIdentifier": "...", "mode": "..."}]`
    /// 3. Legacy object format: `BackgroundRuleState`
    ///
    /// - Throws: `RuleExportError` if the data is empty or unparseable.
    public static func decode(_ data: Data) throws -> RuleExportPayload {
        guard !data.isEmpty else { throw RuleExportError.emptyFile }

        // 1. Try the new payload format
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let payload = try? isoDecoder.decode(RuleExportPayload.self, from: data) {
            return payload
        }

        // 2 & 3. Fall back to BackgroundRuleStateCodec (handles legacy array and object formats)
        if let result = try? BackgroundRuleStateCodec.decode(data) {
            var rules = result.state.rules.map { rule in
                ExportedAppRule(
                    bundleIdentifier: rule.bundleIdentifier,
                    appName: "",
                    mode: rule.mode,
                    restoreWhenFrontmost: rule.restoreWhenFrontmost,
                    cpuLimitPercent: rule.cpuLimitPercent,
                    triggerMode: rule.triggerMode
                )
            }
            if result.wasLegacyRuleArray {
                // 旧数组导出格式里 mode 非 efficiency 的条目同样是用户配置过的规则（automatic 档），
                // 解码时会被归入 pendingRestore；导入映射需要把它们补回来，不能静默丢弃。
                rules.append(contentsOf: result.state.pendingRestoreBundleIdentifiers.map { bundleID in
                    ExportedAppRule(
                        bundleIdentifier: bundleID,
                        appName: "",
                        mode: "automatic",
                        restoreWhenFrontmost: false
                    )
                })
            }
            return RuleExportPayload(
                formatVersion: currentFormatVersion,
                exportedAt: Date(),
                appVersion: "legacy",
                rules: rules,
                profiles: []
            )
        }

        throw RuleExportError.invalidJSON
    }
}
