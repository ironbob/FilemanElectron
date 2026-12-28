import AppKit
import SwiftUI

struct PictureRail: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    @Bindable var model: PictureModel

    private func binding<Value>(_ property: WritableKeyPath<PictureInk, Value>) -> Binding<Value> {
        Binding(get: { model.ink[keyPath: property] }, set: { value in
            var ink = model.ink
            ink[keyPath: property] = value
            model.changeStyle(ink)
        })
    }

    private var picker: Binding<Color> {
        Binding(get: { Color(cgColor: model.ink.color) }, set: { value in
            guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
            let red = Int((rgb.redComponent * 255).rounded())
            let green = Int((rgb.greenComponent * 255).rounded())
            let blue = Int((rgb.blueComponent * 255).rounded())
            binding(\.rgb).wrappedValue = (red << 16) + (green << 8) + blue
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                Text(L10n.t("preview.editToolbar.railAria")).font(.headline)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                    ForEach(PictureTool.allCases.dropFirst(2), id: \.self) { tool in
                        Button { model.choose(tool) } label: {
                            VStack(spacing: 4) {
                                Image(systemName: tool.icon).font(.system(size: 15))
                                Text(pic(tool.rawValue)).font(.caption2).lineLimit(1).minimumScaleFactor(0.80)
                            }.frame(maxWidth: .infinity, minHeight: 42)
                                .background(model.tool == tool ? Color(nsColor: appearance.theme.accent).opacity(0.18) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain).help(pic(tool.rawValue))
                    }
                }
                Divider()
                ColorPicker(L10n.t("preview.editToolbar.paramColor"), selection: picker, supportsOpacity: false)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4)) {
                    ForEach(PictureInk.colors, id: \.self) { rgb in
                        let color = Color(cgColor: PictureInk(rgb: rgb).color)
                        Button { binding(\.rgb).wrappedValue = rgb } label: {
                            Circle().fill(color).frame(width: 19, height: 19)
                                .overlay(Circle().stroke(.secondary.opacity(0.4)))
                                .overlay(Circle().stroke(model.ink.rgb == rgb ? Color(nsColor: appearance.theme.accent) : .clear, lineWidth: 2).padding(-3))
                        }.buttonStyle(.plain).padding(2).accessibilityLabel(String(format: "#%06X", rgb))
                    }
                }
                Stepper("\(pic("width"))  \(Int(model.ink.width)) px", value: binding(\.width), in: 1...96)
                Picker("", selection: binding(\.width)) {
                    ForEach([2, 4, 8], id: \.self) { width in
                        Text("\(width)").tag(CGFloat(width))
                    }
                    if ![2, 4, 8].contains(model.ink.width) {
                        Text("\(Int(model.ink.width))").tag(model.ink.width)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                Text(L10n.t("preview.editToolbar.paramOpacity") + "  \(Int(model.ink.opacity * 100))%").monospacedDigit()
                Slider(value: binding(\.opacity), in: 0.05...1, step: 0.05)
                Picker(L10n.t("preview.editToolbar.paramFill"), selection: binding(\.fill)) {
                    Text(L10n.t("preview.editToolbar.paramFillNone")).tag(PictureFill.outline)
                    Text(L10n.t("preview.editToolbar.paramFillOnly")).tag(PictureFill.solid)
                    Text(L10n.t("preview.editToolbar.paramFillSolid")).tag(PictureFill.both)
                }.labelsHidden().frame(maxWidth: .infinity)
                Divider()
                HStack {
                    Button { model.duplicate() } label: { Image(systemName: "plus.square.on.square") }
                        .help(L10n.t("preview.editToolbar.duplicateTip")).disabled(model.selection.isEmpty)
                    Button { model.removeSelection() } label: { Image(systemName: "trash") }
                        .help(L10n.t("preview.editToolbar.deleteTip")).disabled(model.selection.isEmpty)
                    Spacer()
                    Button { model.hideMarks.toggle() } label: { Image(systemName: model.hideMarks ? "eye.slash" : "eye") }
                        .help(pic(model.hideMarks ? "show" : "hide"))
                }
                if !model.selection.isEmpty {
                    Text(L10n.t("preview.editToolbar.selectedCount", ["n": String(model.selection.count), "count": String(model.selection.count)]))
                        .foregroundStyle(.secondary)
                }
            }.padding(14)
        }.font(.callout).frame(width: 200).background(.bar)
    }
}
