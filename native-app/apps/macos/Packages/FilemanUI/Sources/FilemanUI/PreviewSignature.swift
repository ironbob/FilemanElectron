import Foundation

// Keep the order in shared/fileKinds.ts, including BOM before MPEG frame sync.
enum PreviewSignature {
    case text, binary, pdf, image, media, archive

    static func detect(_ data: Data) -> Self {
        let bytes = Array(data)
        func has(_ value: String, at offset: Int = 0) -> Bool {
            bytes.dropFirst(offset).starts(with: value.utf8)
        }
        if bytes.isEmpty { return .text }
        if has("PK\u{3}\u{4}") || has("PK\u{5}\u{6}") || has("PK\u{7}\u{8}") { return .archive }
        if has("%PDF-") { return .pdf }
        if bytes.starts(with: [0xff,0xfe]) || bytes.starts(with: [0xfe,0xff]) { return .text }
        if bytes.starts(with: [0x89,80,78,71]) || bytes.starts(with: [255,216,255]) ||
            has("GIF87a") || has("GIF89a") || has("8BPS") || has("icns") || (has("BM") && bytes.count > 14) || has("II*\0") || has("MM\0*") || bytes.starts(with: [0,0,1,0]) { return .image }
        if has("ftyp", at: 4) {
            let brand = String(decoding: bytes.dropFirst(8).prefix(4), as: UTF8.self)
            return brand.hasPrefix("hei") || ["mif1","msf1","avif","avis"].contains(brand) ? .image : .media
        }
        if has("RIFF") {
            if has("WEBP", at: 8) { return .image }
            return has("WAVE", at: 8) || has("AVI ", at: 8) ? .media : .binary
        }
        if has("OggS") || has("fLaC") || has("ID3") || bytes.starts(with: [0x1a,0x45,0xdf,0xa3]) ||
            (bytes.count >= 2 && bytes[0] == 255 && (bytes[1] & 0xe0) == 0xe0) { return .media }
        let markers: [[UInt8]] = [
            [0xfe, 0xed], [0xce, 0xfa], [0xcf, 0xfa], [0xca, 0xfe], [0xfd, 0x37, 0x7a, 0x58, 0x5a]
        ]
        if ["MZ","\u{7f}ELF","SQLite format 3","bplist00","Rar!","BZh","OTTO","ttcf","wOFF","wOF2"].contains(where: { has($0) }) ||
            markers.contains(where: { bytes.starts(with: $0) }) ||
            has("ustar", at: 257) || bytes.starts(with: [31,139]) || bytes.starts(with: [0x37,0x7a,0xbc,0xaf]) ||
            bytes.starts(with: [0xd0,0xcf,0x11,0xe0]) || bytes.contains(0) { return .binary }
        let controls = bytes.filter { ($0 < 32 && ![9,10,13].contains($0)) || $0 == 127 }.count
        return controls * 64 < bytes.count ? .text : .binary
    }
}
