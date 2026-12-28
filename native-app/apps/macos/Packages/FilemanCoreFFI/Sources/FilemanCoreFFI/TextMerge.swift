import Foundation

extension TextComparison {
    /// Apply independent changes to a common ancestor. Group overlapping
    /// edits transitively so neither side silently wins an ambiguous region.
    @concurrent public func merge(base: URL) async throws -> String {
        guard try base.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
              try base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CoreError.readOnlyPath(path: base.path)
        }
        let fd = open(base.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CoreError.readOnlyPath(path: base.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let limit = 10 * 1024 * 1024
        let raw = try file.read(upToCount: limit + 1) ?? Data()
        guard raw.count <= limit else { throw CoreError.fileTooLarge(maxBytes: UInt64(limit)) }
        let ancestor = try Self.decode(raw)
        struct Edit {
            let range: Range<Int>
            let value: ArraySlice<Substring>
            let right: Bool
        }
        let a = try Self(left: ancestor, right: left.joined(separator: "\n"), trim: false)
        try Task.checkCancellation()
        let b = try Self(left: ancestor, right: right.joined(separator: "\n"), trim: false)
        let edits = (a.blocks.map { Edit(range: $0.left, value: a.right[$0.right], right: false) }
            + b.blocks.map { Edit(range: $0.left, value: b.right[$0.right], right: true) })
            .sorted { ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound) }
        var output = [Substring]()
        var cursor = 0
        var i = 0
        while i < edits.count {
            try Task.checkCancellation()
            let start = edits[i].range.lowerBound
            var end = edits[i].range.upperBound
            var j = i + 1
            while j < edits.count && (edits[j].range.lowerBound < end || edits[j].range.lowerBound == start) {
                end = max(end, edits[j].range.upperBound)
                j += 1
            }
            output.append(contentsOf: a.left[cursor..<start])
            func apply(_ right: Bool) -> [Substring]? {
                var rows = [Substring]()
                var pos = start
                var used = false
                for edit in edits[i..<j] where edit.right == right {
                    used = true
                    rows.append(contentsOf: a.left[pos..<edit.range.lowerBound])
                    rows.append(contentsOf: edit.value)
                    pos = edit.range.upperBound
                }
                rows.append(contentsOf: a.left[pos..<end])
                return used ? rows : nil
            }
            let first = apply(false)
            let second = apply(true)
            if let first, let second, !first.elementsEqual(second, by: { $0.utf8.elementsEqual($1.utf8) }) {
                output.append("<<<<<<< FILEMAN LEFT")
                output.append(contentsOf: first)
                output.append("||||||| FILEMAN BASE")
                output.append(contentsOf: a.left[start..<end])
                output.append("=======")
                output.append(contentsOf: second)
                output.append(">>>>>>> FILEMAN RIGHT")
            } else {
                output.append(contentsOf: first ?? second ?? [])
            }
            cursor = end
            i = j
        }
        output.append(contentsOf: a.left[cursor...])
        return output.joined(separator: "\n")
    }

    /// Emit a unified text patch with three context lines. Work on physical
    /// lines so the final newline participates in the comparison.
    @concurrent public func unifiedPatch(name: String) async throws -> Data {
        struct Line {
            let body: Substring
            let terminated: Bool
            func same(_ other: Self) -> Bool { terminated == other.terminated && body.utf8.elementsEqual(other.body.utf8) }
            func format(_ sign: String) -> String {
                sign + String(body) + (terminated ? "\n" : "\n\\ No newline at end of file\n")
            }
        }
        func lines(_ input: [Substring]) -> [Line] {
            input.indices.compactMap { i in
                let terminated = i + 1 < input.count
                return !terminated && input[i].isEmpty ? nil : Line(body: input[i], terminated: terminated)
            }
        }
        let a = lines(left)
        let b = lines(right)
        var prefix = 0
        while prefix < min(a.count,b.count), a[prefix].same(b[prefix]) { prefix += 1 }
        if prefix == a.count && prefix == b.count { throw CoreError.io("No changes") }
        var suffix = 0
        while suffix < min(a.count,b.count) - prefix, a[a.count - suffix - 1].same(b[b.count - suffix - 1]) {
            suffix += 1
        }
        let start = max(0,prefix - 3)
        let end = max(0,suffix - 3)
        let path = name.components(separatedBy: .controlCharacters).joined(separator: "_")
        func header(_ n: Int) -> String { "\(n == 0 ? start : start + 1),\(n)" }
        var out = "--- a/\(path)\n+++ b/\(path)\n@@ -\(header(a.count-start-end)) +\(header(b.count-start-end)) @@\n"
        for line in a[start..<prefix] { out += line.format(" ") }
        for line in a[prefix..<(a.count-suffix)] { out += line.format("-") }
        for line in b[prefix..<(b.count-suffix)] { out += line.format("+") }
        for line in b[(b.count-suffix)..<(b.count-end)] { out += line.format(" ") }
        return Data(out.utf8)
    }
}
