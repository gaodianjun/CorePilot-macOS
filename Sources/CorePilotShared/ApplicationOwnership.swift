import Foundation

public enum ApplicationOwnership {
    public static func bundlePath(forExecutable path: String) -> String? {
        guard path.hasPrefix("/"), let marker = path.range(of: ".app/") else { return nil }
        let end = path.index(marker.lowerBound, offsetBy: 4)
        return String(path[..<end])
    }

    public static func bundleIdentifier(forExecutable path: String) -> String? {
        guard let path = bundlePath(forExecutable: path) else { return nil }
        return Bundle(path: path)?.bundleIdentifier
    }
}
