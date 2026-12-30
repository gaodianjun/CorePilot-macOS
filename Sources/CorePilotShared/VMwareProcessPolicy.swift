import Foundation
import Security

public enum VMwareProcessPolicy {
    public static let bundleIdentifier = "com.vmware.fusion"
    public static let executablePath = "/Applications/VMware Fusion.app/Contents/Library/vmware-vmx"

    public static func isVirtualMachineExecutable(_ path: String) -> Bool {
        path == executablePath
    }

    /// Validate the running code, not merely a replacement file at the same path.
    public static func isTrustedVirtualMachine(pid: Int32, path: String) -> Bool {
        guard isVirtualMachineExecutable(path) else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"com.vmware.vmware-vmx\" and certificate leaf[subject.OU] = \"EG7KH642X6\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }
}
