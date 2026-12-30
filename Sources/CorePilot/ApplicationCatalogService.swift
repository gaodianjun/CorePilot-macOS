import Foundation

private struct ApplicationMetadata: Sendable {
    let bundleIdentifier: String
    let name: String
    let path: String
    let version: String
}

enum ApplicationCatalogService {
    static func loadInstalledApplications() async -> [InstalledApplication] {
        await Task.detached(priority: .utility) {
            let homeApplications = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications").path
            let roots = [
                "/Applications",
                homeApplications,
                "/System/Applications",
                "/System/Library/CoreServices"
            ]

            var byBundleID: [String: ApplicationMetadata] = [:]
            for root in roots {
                for app in applications(in: root) {
                    // 用户安装版本优先于系统目录中的同标识应用。
                    if byBundleID[app.bundleIdentifier] == nil || app.path.hasPrefix("/Applications") {
                        byBundleID[app.bundleIdentifier] = app
                    }
                }
            }

            return byBundleID.values.map {
                InstalledApplication(
                    bundleIdentifier: $0.bundleIdentifier,
                    name: $0.name,
                    path: $0.path,
                    version: $0.version,
                    runningPIDs: [],
                    cpuPercent: 0,
                    memoryMB: 0,
                    niceValues: [],
                    mode: .automatic
                )
            }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        }.value
    }

    private static func applications(in root: String) -> [ApplicationMetadata] {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard FileManager.default.fileExists(atPath: root) else { return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey]
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var results: [ApplicationMetadata] = []
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "app" else { continue }
            enumerator.skipDescendants()
            guard let bundle = Bundle(url: url),
                  let bundleID = bundle.bundleIdentifier,
                  !bundleID.isEmpty else { continue }
            let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
                ?? "—"
            results.append(ApplicationMetadata(
                bundleIdentifier: bundleID,
                name: name,
                path: url.path,
                version: version
            ))
        }
        return results
    }
}
