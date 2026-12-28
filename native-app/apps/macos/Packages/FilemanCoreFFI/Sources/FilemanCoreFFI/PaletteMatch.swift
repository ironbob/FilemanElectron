import Foundation

/// Subsequence ranking shared by command aliases and local favorites.
public enum PaletteMatch {
    public static func score(_ query: String, in title: String) -> Int? {
        let needle = query.lowercased().filter { !$0.isWhitespace }
        if needle.isEmpty { return 0 }
        let source = title.lowercased()
        if source == needle { return 10_000 }
        var wanted = needle.startIndex
        var previous = -2
        var boundary = true
        var score = source.hasPrefix(needle) ? 500 : 0
        for (index, char) in source.enumerated() {
            if char == needle[wanted] {
                score += 20
                if boundary { score += 16 }
                if previous + 1 == index { score += 24 }
                score -= min(16, index - previous - 1)
                previous = index
                wanted = needle.index(after: wanted)
                if wanted == needle.endIndex { return score }
            }
            boundary = char.isWhitespace || char.isPunctuation
        }
        return nil
    }
}
