import AppKit
import FilemanCoreFFI
import SwiftUI

struct DiffProjection: Sendable {
    struct Row: Sendable {
        let a: Int
        let b: Int
        let block: Int
    }
    var rows = [Row]()
    var starts = [Int]()
    @concurrent
    func matches(_ query: String, in text: TextComparison) async throws -> [Int] {
        var hits = [Int]()
        for (i, row) in rows.enumerated() {
            if i % 256 == 0 { try Task.checkCancellation() }
            if (row.a >= 0 && text.left[row.a].localizedCaseInsensitiveContains(query)) ||
                (row.b >= 0 && text.right[row.b].localizedCaseInsensitiveContains(query)) {
                hits.append(i)
            }
        }
        return hits
    }

    init(_ text: TextComparison? = nil, inline: Bool = false, contextOnly: Bool = false) {
        guard let text else { return }
        var a = 0, b = 0
        func unchanged(to end: Int, trailing: Bool = false) {
            let start = a
            while a < end {
                if !contextOnly || (!starts.isEmpty && a - start < 3) || (!trailing && end - a <= 3) {
                    rows.append(Row(a: a, b: b, block: -1))
                }
                a += 1
                b += 1
            }
        }
        for (i,block) in text.blocks.enumerated() {
            unchanged(to: block.left.lowerBound)
            starts.append(rows.count)
            if inline {
                for line in block.left { rows.append(Row(a: line, b: -1, block: i)) }
                for line in block.right { rows.append(Row(a: -1, b: line, block: i)) }
            } else {
                for k in 0..<max(block.left.count,block.right.count) {
                    rows.append(Row(a: k < block.left.count ? a + k : -1,
                                    b: k < block.right.count ? b + k : -1, block: i))
                }
            }
            a = block.left.upperBound
            b = block.right.upperBound
        }
        unchanged(to: text.left.count, trailing: true)
    }
}

struct ComparisonTextView: View {
    @Bindable var viewer: ComparisonViewer
    let text: TextComparison
    @State private var offset: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { viewer.step(-1) } label: { Image(systemName: "chevron.up") }.help("⇧F7")
                Text(text.blocks.isEmpty ? cmp("noChange") : "\(viewer.current + 1) / \(text.blocks.count)").monospacedDigit()
                Button { viewer.step(1) } label: { Image(systemName: "chevron.down") }.help("F7")
                Spacer()
                Toggle("Monaco", isOn: $viewer.useMonaco).disabled(viewer.ignoreCase)
                Toggle(cmp("inline"), isOn: $viewer.inline)
                Toggle(cmp("whitespace"), isOn: $viewer.whitespace)
                Toggle(cmp("wrap"), isOn: $viewer.wrap)
                Toggle(cmp("trim"), isOn: $viewer.trim)
            }.toggleStyle(.button).controlSize(.small).padding(.horizontal,12).padding(.bottom,8)
            HStack(spacing: 6) {
                TextField(cmp("findText"), text: $viewer.query).textFieldStyle(.roundedBorder)
                    .onSubmit { viewer.find(1) }
                if !viewer.query.isEmpty {
                    Text("\(viewer.hits.isEmpty ? 0 : viewer.hitIndex + 1) / \(viewer.hits.count)").monospacedDigit()
                    Button { viewer.find(-1) } label: { Image(systemName:"chevron.up") }.disabled(viewer.hits.isEmpty)
                    Button { viewer.find(1) } label: { Image(systemName:"chevron.down") }.disabled(viewer.hits.isEmpty)
                    Button { viewer.query = "" } label: { Image(systemName:"xmark.circle") }
                }
                Spacer()
                Toggle(cmp("context"), isOn: $viewer.contextOnly)
                Toggle(cmp("noCase"), isOn: $viewer.ignoreCase)
            }.toggleStyle(.button).controlSize(.small).padding(.horizontal,12).padding(.bottom,8)
            Divider()
            if viewer.useMonaco && !viewer.ignoreCase {
                ComparisonMonaco(viewer: viewer, text: text).id(viewer.version)
            } else {
                nativeRows
            }
        }
    }

    @ViewBuilder private var nativeRows: some View {
        GeometryReader { geometry in
            let width = max(60, (geometry.size.width - 22) / (viewer.inline ? 1 : 2))
            HStack(spacing: 0) {
                ScrollViewReader { scroll in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(viewer.projection.rows.indices, id: \.self) { i in
                                let row = viewer.projection.rows[i]
                                HStack(alignment: .top, spacing: 0) {
                                    if viewer.inline {
                                        cell(row, left: row.a >= 0, width: width)
                                    } else {
                                        cell(row, left: true, width: width)
                                        Divider()
                                        cell(row, left: false, width: width)
                                    }
                                }.id(i)
                                .background(viewer.hitRow == i ? Color.yellow.opacity(0.28) : .clear)
                                .overlay(alignment: .leading) {
                                    if row.block == viewer.current { Rectangle().fill(.tint).frame(width: 3) }
                                }
                            }
                        }
                    }
                    .onChange(of: viewer.current, initial: true) { _,_ in jump(scroll) }
                    .onChange(of: viewer.inline) { _,_ in jump(scroll) }
                    .onChange(of: viewer.contextOnly) { _,_ in jump(scroll) }
                    .onChange(of: viewer.hitRow) { _,row in
                        if let row { scroll.scrollTo(row, anchor: .center) }
                    }
                    .overlay {
                        if viewer.contextOnly && viewer.projection.rows.isEmpty {
                            Text(cmp("noChange")).foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                GeometryReader { rail in
                    Canvas { ctx,size in
                        let scale = size.height / CGFloat(max(1,viewer.projection.rows.count))
                        for (i,start) in viewer.projection.starts.enumerated() {
                            ctx.fill(Path(CGRect(x:1,y:CGFloat(start)*scale,width:size.width-2,height:max(3,scale))),
                                     with: .color(i == viewer.current ? Color(nsColor: FilemanTheme.current.accent) : .orange))
                        }
                    }.contentShape(Rectangle()).onTapGesture { point in
                        let line = Int(point.y / max(1,rail.size.height) * CGFloat(viewer.projection.rows.count))
                        let starts = viewer.projection.starts
                        if let i = starts.indices.min(by: { abs(starts[$0]-line) < abs(starts[$1]-line) }) { viewer.current = i }
                    }
                }.frame(width: 13)
            }
        }
        if !viewer.wrap && textWidth > 36 {
            Slider(value: $offset, in: 0...max(1, CGFloat(textWidth)*9)).controlSize(.mini).padding(.horizontal,12)
        }
    }

    private var textWidth: Int { text.longest }

    private func jump(_ scroll: ScrollViewProxy) {
        let starts = viewer.projection.starts
        if starts.indices.contains(viewer.current) { scroll.scrollTo(starts[viewer.current], anchor: .center) }
    }

    private func cell(_ row: DiffProjection.Row, left: Bool, width: CGFloat) -> some View {
        let index = left ? row.a : row.b
        let missing = index < 0 || (left ? viewer.pair.left : viewer.pair.right) == nil
        let tint: Color = left ? .red : .green
        let sign = row.block < 0 || missing ? " " : left ? "−" : "+"
        return HStack(alignment: .top, spacing: 5) {
            Text(missing ? "—" : String(index + 1)).foregroundStyle(.secondary).frame(width: 49, alignment: .trailing)
            Text(sign).foregroundStyle(tint).frame(width: 10)
            if !missing {
                Text(styled(row, left: left, index: index))
                    .fixedSize(horizontal: !viewer.wrap, vertical: true)
                    .offset(x: viewer.wrap ? 0 : -offset)
                    .frame(width: max(1,width-79), alignment: .leading).clipped()
                    .textSelection(.enabled)
            } else { Spacer() }
        }.font(.system(size: 12, design: .monospaced))
            .padding(.vertical,3).frame(width:width,alignment:.leading)
            .background(missing ? Color.secondary.opacity(0.14) : row.block >= 0 ? tint.opacity(0.12) : .clear)
    }

    private func styled(_ row: DiffProjection.Row, left: Bool, index: Int) -> AttributedString {
        var value = String(left ? text.left[index] : text.right[index])
        if viewer.whitespace { value = value.replacingOccurrences(of: " ", with: "·").replacingOccurrences(of: "\t", with: "→") }
        let result = NSMutableAttributedString(string:value)
        if row.block >= 0 {
            let block = text.blocks[row.block]
            let offset = index - (left ? block.left.lowerBound : block.right.lowerBound)
            for spans in block.highlights[offset] ?? [] {
                let range = left ? spans.0 : spans.1
                if range.length > 0, NSMaxRange(range) <= result.length {
                    result.addAttribute(.backgroundColor, value: (left ? NSColor.systemRed : .systemGreen).withAlphaComponent(0.32), range:range)
                }
            }
        }
        if !viewer.query.isEmpty {
            let source = (left ? String(text.left[index]) : String(text.right[index])) as NSString
            var offset = 0
            while offset < source.length {
                let match = source.range(of: viewer.query, options: [.caseInsensitive],
                                         range: NSRange(location: offset, length: source.length - offset), locale: .current)
                guard match.location != NSNotFound, match.length > 0 else { break }
                result.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.56), range: match)
                offset = NSMaxRange(match)
            }
        }
        return AttributedString(result)
    }
}
