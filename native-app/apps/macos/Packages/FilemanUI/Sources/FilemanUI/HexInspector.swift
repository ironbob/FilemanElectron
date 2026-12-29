import AppKit

@MainActor
final class HexInspector: NSView {
    var resize: ((CGFloat) -> Void)?
    var resetWidth: (() -> Void)?
    private let scroll = NSTextView.scrollableTextView()
    private var previousX: CGFloat = 0
    private var reading: Task<Void, Never>?
    private var displayed: Range<UInt64>?
    private var text: NSTextView { scroll.documentView as! NSTextView }

    init() {
        super.init(frame: .zero)
        addSubview(scroll)
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 10, height: 12)
        text.setAccessibilityLabel(L10n.t("preview.hex.inspectorTitle"))
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        scroll.frame = CGRect(x: 7, y: 0, width: max(0, bounds.width - 7), height: bounds.height)
    }
    override func resetCursorRects() {
        addCursorRect(CGRect(x: 0, y: 0, width: 7, height: bounds.height), cursor: .resizeLeftRight)
    }
    override func mouseDown(with event: NSEvent) {
        previousX = event.locationInWindow.x
        if event.clickCount == 2 { resetWidth?() }
    }
    override func mouseDragged(with event: NSEvent) {
        resize?(event.locationInWindow.x - previousX)
        previousX = event.locationInWindow.x
    }

    func clear() {
        reading?.cancel()
        reading = nil
        displayed = nil
        text.string = ""
    }

    func display(_ range: Range<UInt64>?, store: HexWindowStore) {
        let title = L10n.t("preview.hex.inspectorTitle") + "\n\n"
        guard let range, !range.isEmpty else {
            clear()
            text.string = title + L10n.t("preview.hex.inspectorEmptyMain")
            return
        }
        guard displayed != range else { return }
        clear()
        displayed = range
        let length = range.upperBound - range.lowerBound
        let count: UInt64 = length > 256 * 1024 ? 128 : length
        let bytes = (0..<count).compactMap { store.byte(at: range.lowerBound + $0) }
        if bytes.count == count {
            show(bytes, range: range, title: title)
            return
        }
        text.string = title + L10n.t("preview.hex.inspectorLoadingMain")
        reading = Task { [weak self] in
            do {
                let data = try await store.readSelection(range.lowerBound..<(range.lowerBound + count))
                guard !Task.isCancelled, self?.displayed == range else { return }
                self?.show(Array(data), range: range, title: title)
            } catch {
                guard !Task.isCancelled, self?.displayed == range else { return }
                self?.text.string = title + inspectionError(error)
            }
        }
    }

    private func show(_ bytes: [UInt8], range: Range<UInt64>, title: String) {
        let length = range.upperBound - range.lowerBound
        let count = UInt64(bytes.count)
        var values = ["0x" + HexGrid.address(range.lowerBound) + " · \(length) B",
                      bytes.prefix(16).map { HexGrid.hex[Int($0)] }.joined(separator: " ")]
        if [1, 2, 4, 8].contains(length) {
            let bits = Int(length) * 8
            let little = bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let big = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            for (order, value) in [("LE", little), ("BE", big)] {
                if bits == 8 && order == "BE" { continue }
                let label = bits == 8 ? "" : " " + order
                let signed = Int64(bitPattern: value << (64 - bits)) >> (64 - bits)
                values += ["", "UInt\(bits)\(label)   \(value)", "Int\(bits)\(label)    \(signed)"]
                if bits == 32 { values.append("Float32 \(order)  \(Float(bitPattern: UInt32(value)))") }
                if bits == 64 { values.append("Float64 \(order)  \(Double(bitPattern: value))") }
            }
            if bits == 16 {
                values.append("Int8 ×2   " + bytes.map { String(Int8(bitPattern: $0)) }.joined(separator: " "))
            }
            let binary = String(bytes[0], radix: 2)
            if bits == 8 { values.append("Bits   " + String(repeating: "0", count: 8 - binary.count) + binary) }
            let seconds = Double(little) / (bits == 64 ? 1000 : 1)
            if bits >= 32 && seconds <= 4_102_444_800 {
                values += ["", "Unix " + (bits == 64 ? "(ms)" : "(s)"), Date(timeIntervalSince1970: seconds).formatted()]
            }
        }
        let ascii = bytes.prefix(128).map { (32...126).contains($0) ? $0 : UInt8(46) }
        values += ["", "ASCII", String(decoding: ascii, as: UTF8.self)]
        if let utf = String(bytes: bytes.prefix(128), encoding: .utf8), !utf.unicodeScalars.contains(where: { $0.value < 32 }) {
            values += ["", "UTF-8", utf]
        }
        if count == length {
            var crc = UInt32.max
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0 : 0xedb88320) }
            }
            values += ["", String(format: "CRC32   0x%08X", ~crc)]
        } else {
            values += ["", L10n.t("native.hex.inspectorLimit")]
        }
        let report = title + values.joined(separator: "\n")
        if text.string != report { text.string = report }
    }
}
