import Foundation

/// Deterministic 50 MB-scale log generator used by the Phase 0 CodeEditTextView POC.
/// Rows are fixed at 128 ASCII bytes so every chunk boundary is line aligned and the
/// UI can request chunks independently without duplicating any log parsing logic.
public enum MockLogGenerator {
    private static let lineSize = 128
    private static let datePrefix = Array("2026-12-23T".utf8)
    private static let levels = ["INFO ", "INFO ", "INFO ", "WARN ", "INFO ", "DEBUG", "INFO ", "ERROR"]
    private static let services = [
        "gateway", "workspace-sync", "preview-cache", "core-ffi", "watch-service",
        "task-queue", "smb-adapter", "thumb-cache", "render-index", "session-bus"
    ]
    private static let messages = [
        "request completed route=/api/v2/directory status=200 duration_ms=",
        "chunk upload acknowledged offset=",
        "preview cache hit key=thumb:",
        "smb read pipeline healthy inflight=4 throughput_mbps=",
        "watch event batch flushed count=",
        "task queue checkpoint persisted sequence=",
        "index segment compacted bytes=",
        "session token rotated generation=",
        "thumbnail request queued asset_id=",
        "render worker heartbeat rss_mb=148 cpu_pct="
    ]

    public static func plan(targetBytes: Int, chunkBytes: Int) -> LogDocumentPlan {
        let safeLine = lineSize
        let alignedTarget = max(safeLine, (targetBytes / safeLine) * safeLine)
        let alignedChunk = max(safeLine, (chunkBytes / safeLine) * safeLine)
        let chunkCount = max(1, (alignedTarget + alignedChunk - 1) / alignedChunk)
        return LogDocumentPlan(
            id: UUID().uuidString,
            targetBytes: alignedTarget,
            chunkBytes: alignedChunk,
            chunkCount: chunkCount,
            totalBytes: alignedTarget,
            totalLines: alignedTarget / safeLine,
            lineBytes: safeLine
        )
    }

    public static func chunk(for plan: LogDocumentPlan, index: Int) -> LogChunk {
        guard index >= 0, index < plan.chunkCount else {
            return LogChunk(index: index, text: "", byteCount: 0, lineCount: 0, firstLineNumber: 0)
        }
        let startOffset = index * plan.chunkBytes
        let endOffset = min(plan.totalBytes, startOffset + plan.chunkBytes)
        let startLine = startOffset / plan.lineBytes
        let lineCount = max(0, (endOffset - startOffset) / plan.lineBytes)

        var bytes: [UInt8] = []
        bytes.reserveCapacity(lineCount * plan.lineBytes)
        for offset in 0..<lineCount {
            bytes.append(contentsOf: lineBytes(number: startLine + offset))
        }
        let text = String(decoding: bytes, as: UTF8.self)
        return LogChunk(
            index: index,
            text: text,
            byteCount: bytes.count,
            lineCount: lineCount,
            firstLineNumber: startLine + 1
        )
    }

    private static func lineBytes(number n: Int) -> [UInt8] {
        let secondsOfDay = (9 * 3600 + 12 * 60 + 7 + n / 8) % 86_400
        let hour = secondsOfDay / 3600
        let minute = (secondsOfDay % 3600) / 60
        let second = secondsOfDay % 60
        let millis = (n * 137) % 1000

        var bytes: [UInt8] = []
        bytes.reserveCapacity(lineSize)
        bytes.append(contentsOf: datePrefix)
        appendDecimal(hour, width: 2, to: &bytes)
        bytes.append(0x3A)
        appendDecimal(minute, width: 2, to: &bytes)
        bytes.append(0x3A)
        appendDecimal(second, width: 2, to: &bytes)
        bytes.append(0x2E)
        appendDecimal(millis, width: 3, to: &bytes)
        bytes.append(0x5A)
        bytes.append(0x20)

        let level = levels[(n * 5 + n / 17) % levels.count]
        bytes.append(contentsOf: level.utf8)
        bytes.append(contentsOf: " [".utf8)
        let service = services[(n * 3 + n / 29) % services.count]
        bytes.append(contentsOf: service.utf8)
        bytes.append(contentsOf: "] req=".utf8)
        appendHex(n & 0xFF_FFFF, width: 6, to: &bytes)
        bytes.append(0x20)

        let message = messages[(n * 7 + n / 11) % messages.count]
        bytes.append(contentsOf: message.utf8)
        let metric = ((n * 7919) % 90_000) + 1_000
        appendDecimal(metric, width: 5, to: &bytes)
        if level == "ERROR" {
            bytes.append(contentsOf: " retry=3".utf8)
        }

        if bytes.count > lineSize - 1 {
            bytes.removeSubrange((lineSize - 1)...)
        } else if bytes.count < lineSize - 1 {
            bytes.append(contentsOf: repeatElement(UInt8(0x20), count: lineSize - 1 - bytes.count))
        }
        bytes.append(0x0A)
        return bytes
    }

    private static func appendDecimal(_ value: Int, width: Int, to bytes: inout [UInt8]) {
        var divisor = 1
        for _ in 1..<width { divisor *= 10 }
        var remaining = max(0, value)
        while divisor > 0 {
            let digit = (remaining / divisor) % 10
            bytes.append(UInt8(0x30 + digit))
            remaining %= divisor
            divisor /= 10
        }
    }

    private static func appendHex(_ value: Int, width: Int, to bytes: inout [UInt8]) {
        let digits = Array("0123456789abcdef".utf8)
        var shift = (width - 1) * 4
        while shift >= 0 {
            bytes.append(digits[(value >> shift) & 0xF])
            shift -= 4
        }
    }
}
