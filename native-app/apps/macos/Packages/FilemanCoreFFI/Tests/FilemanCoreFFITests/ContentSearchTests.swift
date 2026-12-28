import Foundation
import Testing
@testable import FilemanCoreFFI

func collectSearch(_ run: FileTool, root: ToolFile, query: ContentQuery) async throws -> ([ContentHit], ContentReport) {
    var results = [ContentHit]()
    var report: ContentReport?
    for try await update in run.search(in: root, query: query) {
        #expect(report == nil)
        switch update {
        case .batch(let hits):
            #expect(!hits.isEmpty && hits.count <= 200)
            results.append(contentsOf: hits)
        case .finished(let summary):
            #expect(results.count == summary.matches)
            report = summary
        }
    }
    return (results, try #require(report))
}

func exerciseSearch(core: LiveFilemanCore, root: URL) async throws {
    let dir = root.appending(path: "Search Tests")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    let file = dir.appending(path: "样本:1.ts")
    let data = Data(String(repeating: "😀测试 FindMe\r\n", count: 406).utf8)
    try data.write(to: file)
    try data.write(to: dir.appending(path: "skip.ts"))
    let target = ToolFile(path: dir.path)
    var query = ContentQuery(pattern: "findme")
    query.include = "*.ts"
    query.exclude = "skip.ts"
    let session = UUID()
    let first = try core.beginTool(session: session)
    let second = try core.beginTool(session: session)
    await #expect(throws: CoreError.cancelled) { try await collectSearch(first, root: target, query: query) }
    let (hits, done) = try await collectSearch(second, root: target, query: query)
    #expect(done.usedRipgrep == (ProcessInfo.processInfo.environment["FILEMAN_TEST_RG"] != nil))
    #expect(hits.count == 406 && !done.truncated)
    #expect(hits.map(\.line) == Array(1...406))
    #expect(hits.allSatisfy { $0.path == file.path && $0.highlight == NSRange(location: 5, length: 6) })
    query.limit = 201
    let (partial, summary) = try await collectSearch(core.beginTool(), root: target, query: query)
    #expect(summary.truncated && partial.count == 201 && partial.last?.line == 201)
    #expect(try Data(contentsOf: file) == data)
    print("FILEMAN_GREP_CORE_PASS ordered batches restart truncate rg=\(done.usedRipgrep)")
}
