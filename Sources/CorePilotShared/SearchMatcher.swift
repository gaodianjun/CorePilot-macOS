import Foundation

public enum SearchMatcher {
    public static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func matches(query: String, candidates: [String]) -> Bool {
        let query = normalized(query)
        guard !query.isEmpty else { return true }
        return candidates.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}
