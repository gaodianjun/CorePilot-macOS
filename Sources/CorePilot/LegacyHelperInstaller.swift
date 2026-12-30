import CryptoKit
import Foundation
import Security

enum LegacyHelperInstaller {
    static let installedExecutable = "/Library/PrivilegedHelperTools/com.tansuo.CorePilot.helper"
    static let installedPlist = "/Library/LaunchDaemons/com.tansuo.CorePilot.helper.plist"
    static let installedClientRequirement = "/Library/Application Support/芯控/client.requirement"
    static let installedRuleState = "/Library/Application Support/芯控/rules.json"

    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: installedExecutable)
            && FileManager.default.fileExists(atPath: installedPlist)
            && FileManager.default.fileExists(atPath: installedClientRequirement)
    }

    static var hasInstalledArtifacts: Bool {
        FileManager.default.fileExists(atPath: installedExecutable)
            || FileManager.default.fileExists(atPath: installedPlist)
            || FileManager.default.fileExists(atPath: installedClientRequirement)
            || FileManager.default.fileExists(atPath: installedRuleState)
    }

    /// 只在状态刷新时调用，避免界面重绘时反复读取并哈希后台服务文件。
    static func installedFilesMatchBundledVersion() -> Bool {
        guard isInstalled,
              let bundledHelper = Bundle.main.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent("CorePilotHelper"),
              let bundledPlist = Bundle.main.url(
                forResource: "com.tansuo.CorePilot.helper",
                withExtension: "plist"
              ),
              let bundledHelperHash = try? sha256(of: bundledHelper),
              let installedHelperHash = try? sha256(
                of: URL(fileURLWithPath: installedExecutable)
              ),
              let bundledPlistHash = try? sha256(of: bundledPlist),
              let installedPlistHash = try? sha256(
                of: URL(fileURLWithPath: installedPlist)
              ) else { return false }
        return bundledHelperHash == installedHelperHash
            && bundledPlistHash == installedPlistHash
    }

    static func installWithAdministratorAuthorization() async throws {
        guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/芯控.app" else {
            throw InstallerError.moveToApplications
        }
        guard let helperURL = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("CorePilotHelper"),
              let plistURL = Bundle.main.url(
                forResource: "com.tansuo.CorePilot.helper",
                withExtension: "plist"
              ) else {
            throw InstallerError.missingResources
        }

        guard let clientURL = Bundle.main.executableURL else { throw InstallerError.missingResources }
        try validateBundle()
        let helperHash = try sha256(of: helperURL)
        let plistHash = try sha256(of: plistURL)
        let clientHash = try sha256(of: clientURL)
        let clientRequirement = try designatedRequirement(of: clientURL)
        guard clientRequirement == (try currentProcessDesignatedRequirement()) else {
            throw InstallerError.invalidCodeSignature
        }

        let helper = shellQuote(helperURL.path)
        let plist = shellQuote(plistURL.path)
        let helperTemporary = installedExecutable + ".new"
        let plistTemporary = installedPlist + ".new"
        let supportDirectory = URL(fileURLWithPath: installedClientRequirement)
            .deletingLastPathComponent().path
        let command = [
            checksumCommand(hash: clientHash, path: clientURL.path),
            "/bin/mkdir -p /Library/PrivilegedHelperTools",
            "/usr/bin/install -o root -g wheel -m 755 \(helper) \(shellQuote(helperTemporary))",
            checksumCommand(hash: helperHash, path: helperTemporary),
            "/bin/mv -f \(shellQuote(helperTemporary)) \(shellQuote(installedExecutable))",
            "/usr/bin/install -o root -g wheel -m 644 \(plist) \(shellQuote(plistTemporary))",
            checksumCommand(hash: plistHash, path: plistTemporary),
            "/bin/mv -f \(shellQuote(plistTemporary)) \(shellQuote(installedPlist))",
            "/bin/mkdir -p \(shellQuote(supportDirectory))",
            "/usr/sbin/chown root:wheel \(shellQuote(supportDirectory))",
            "/bin/chmod 755 \(shellQuote(supportDirectory))",
            "/usr/bin/printf '%s\\n' \(shellQuote(clientRequirement)) > \(shellQuote(installedClientRequirement))",
            "/usr/sbin/chown root:wheel \(shellQuote(installedClientRequirement))",
            "/bin/chmod 644 \(shellQuote(installedClientRequirement))",
            "(/bin/launchctl bootout system/com.tansuo.CorePilot.helper >/dev/null 2>&1 || true)",
            "/bin/launchctl bootstrap system \(installedPlist)",
            "/bin/launchctl enable system/com.tansuo.CorePilot.helper",
            "/bin/launchctl kickstart -k system/com.tansuo.CorePilot.helper"
        ].joined(separator: " && ")
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        try await runAdministratorScript(script)
    }

    static func uninstallWithAdministratorAuthorization() async throws {
        let command = [
            "(/bin/launchctl bootout system/com.tansuo.CorePilot.helper >/dev/null 2>&1 || true)",
            "/bin/rm -f \(shellQuote(installedExecutable))",
            "/bin/rm -f \(shellQuote(installedPlist))",
            "/bin/rm -f \(shellQuote(installedClientRequirement))",
            "/bin/rm -f \(shellQuote(installedRuleState))",
            "(/bin/rmdir \(shellQuote(URL(fileURLWithPath: installedClientRequirement).deletingLastPathComponent().path)) >/dev/null 2>&1 || true)"
        ].joined(separator: " && ")
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        try await runAdministratorScript(script)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func checksumCommand(hash: String, path: String) -> String {
        let record = shellQuote("\(hash)  \(path)")
        return "/usr/bin/printf '%s\\n' \(record) | /usr/bin/shasum -a 256 -c - >/dev/null"
    }

    private static func designatedRequirement(of url: URL) throws -> String {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { throw InstallerError.invalidCodeSignature }
        return try designatedRequirement(of: staticCode)
    }

    private static func currentProcessDesignatedRequirement() throws -> String {
        var dynamicCode: SecCode?
        guard SecCodeCopySelf([], &dynamicCode) == errSecSuccess,
              let dynamicCode,
              SecCodeCheckValidity(dynamicCode, [], nil) == errSecSuccess else {
            throw InstallerError.invalidCodeSignature
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(dynamicCode, [], &staticCode) == errSecSuccess,
              let staticCode else { throw InstallerError.invalidCodeSignature }
        return try designatedRequirement(of: staticCode)
    }

    private static func designatedRequirement(of staticCode: SecStaticCode) throws -> String {
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement else { throw InstallerError.invalidCodeSignature }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess,
              let text else { throw InstallerError.invalidCodeSignature }
        return text as String
    }

    private static func validateBundle() throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { throw InstallerError.invalidCodeSignature }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(staticCode, flags, nil) == errSecSuccess else {
            throw InstallerError.invalidCodeSignature
        }
    }

    private static func runAdministratorScript(_ script: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let errors = Pipe()
            process.standardOutput = Pipe()
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                let message = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if message.contains("User canceled") || message.contains("-128") {
                    throw InstallerError.cancelled
                }
                throw InstallerError.commandFailed(message)
            }
        }.value
    }
}

enum InstallerError: LocalizedError {
    case missingResources
    case moveToApplications
    case invalidCodeSignature
    case cancelled
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .moveToApplications:
            "请先将“芯控.app”放入“应用程序”文件夹。"
        case .missingResources:
            "安装包缺少后台服务文件，请重新安装芯控。"
        case .invalidCodeSignature:
            "无法验证芯控主程序签名，后台服务未安装。"
        case .cancelled:
            "管理员授权已取消。"
        case .commandFailed(let message):
            message.isEmpty ? "后台服务安装失败。" : "后台服务安装失败：\(message)"
        }
    }
}
