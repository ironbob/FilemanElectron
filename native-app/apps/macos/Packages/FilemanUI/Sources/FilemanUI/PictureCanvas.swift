import AppKit
import SwiftUI

struct PictureCanvas: NSViewRepresentable {
    var model: PictureModel

    func makeNSView(context: Context) -> PictureDrawingView { PictureDrawingView(model: model) }

    func updateNSView(_ view: PictureDrawingView, context: Context) {
        view.refresh(source: model.source, draft: model.draft, selection: model.selection,
                     tool: model.tool, crop: model.candidate, zoom: model.zoom,
                     offset: model.offset, hide: model.hideMarks)
    }
}

final class PictureDrawingView: NSView {
    let model: PictureModel
    private var gesture: Gesture?
    private var staged: PictureDraft?
    private var marquee: CGRect?
    private var keys: Any?

    private enum Gesture {
        case pan(CGPoint, CGSize)
        case crop(CGPoint)
        case draw(PictureMark)
        case move(CGPoint, CGRect, Bool)
        case select(CGPoint, Set<UUID>)
    }

    init(model: PictureModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(model.title)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    func refresh(source: PictureSource?, draft: PictureDraft, selection: Set<UUID>, tool: PictureTool,
                 crop: CGRect?, zoom: CGFloat?, offset: CGSize, hide: Bool) {
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: model.tool == .pan ? .openHand : model.tool == .select ? .arrow : .crosshair)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keys { NSEvent.removeMonitor(keys); self.keys = nil }
        guard window != nil else { return }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let parent = self.window, event.window === parent, parent.isKeyWindow,
                  parent.attachedSheet == nil, !(parent.firstResponder is NSTextView),
                  self.model.workspace?.activeTab.tool === self.model, !self.model.saving else { return event }
            return self.key(event) ? nil : event
        }
    }

    private func key(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == [.command, .option], key == "c" { model.choose(.crop); return true }
        if flags == [.command, .shift], key == "z" { model.undo(true); return true }
        if flags == [.command, .shift], key == "a" { model.hideMarks.toggle(); return true }
        if flags == .command {
            switch key {
            case "s": model.save()
            case "z": model.undo()
            case "d": model.duplicate()
            case "a": model.choose(.select); model.selection = Set(model.draft.marks.map(\.id))
            case "0": model.fit()
            case "1": model.magnify(1)
            case "=", "+": model.magnify(magnification * 1.25)
            case "-": model.magnify(magnification / 1.25)
            default: return false
            }
            return true
        }
        guard flags.isEmpty else { return false }
        switch event.keyCode {
        case 53: model.escape()
        case 51, 117: model.removeSelection()
        case 123: model.step(-1)
        case 124: model.step(1)
        case 36 where model.tool == .crop: model.applyCrop()
        default:
            let choices: [String: PictureTool] = ["a": .arrow, "r": .rect, "o": .ellipse, "v": .select,
                                                  "p": .freehand, "t": .text, "h": .pan]
            guard let tool = choices[key] else { return false }
            model.choose(tool)
        }
        return true
    }

    var magnification: CGFloat {
        let size = model.draft.dimensions
        return model.zoom ?? max(0.0001, min(1, (bounds.width - 32) / max(1,size.width),
                                              (bounds.height - 32) / max(1,size.height)))
    }
    var rect: CGRect {
        let d = model.draft.dimensions
        let w = d.width * magnification, h = d.height * magnification
        let dx = min(w / 2 + bounds.width / 2 - 32, max(-w / 2 - bounds.width / 2 + 32, model.offset.width))
        let dy = min(h / 2 + bounds.height / 2 - 32, max(-h / 2 - bounds.height / 2 + 32, model.offset.height))
        return CGRect(x: bounds.midX - w/2 + dx, y: bounds.midY - h/2 + dy, width: w, height: h)
    }

    var mapping: CGAffineTransform {
        model.draft.transform.concatenating(CGAffineTransform(a: magnification, b: 0, c: 0, d: magnification,
                                                             tx: rect.minX, ty: rect.minY))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        guard let context = NSGraphicsContext.current?.cgContext, let source = model.source else { return }
        let scale = magnification
        if abs(model.scale - scale) > 0.00001 {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.model.scale = self.magnification
            }
        }
        context.saveGState()
        context.setShadow(offset: .zero, blur: 7, color: NSColor.black.withAlphaComponent(0.18).cgColor)
        context.setFillColor(NSColor.textBackgroundColor.cgColor)
        context.fill(rect)
        context.restoreGState()
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: scale, y: scale)
        let draft = staged ?? model.draft
        draft.draw(context, image: source.bitmap, annotations: !model.hideMarks)
        context.restoreGState()
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        if let area = model.candidate?.applying(mapping) {
            context.setFillColor(NSColor.black.withAlphaComponent(0.53).cgColor)
            context.addRects([rect, area])
            context.fillPath(using: .evenOdd)
            context.setStrokeColor(NSColor.white.cgColor)
            context.stroke(area, width: 1.5)
            for n in 1...2 {
                let x = area.minX + area.width * CGFloat(n) / 3, y = area.minY + area.height * CGFloat(n) / 3
                context.move(to: CGPoint(x: x, y: area.minY)); context.addLine(to: CGPoint(x: x, y: area.maxY))
                context.move(to: CGPoint(x: area.minX, y: y)); context.addLine(to: CGPoint(x: area.maxX, y: y))
            }
            context.setAlpha(0.6)
            context.strokePath()
        }
        if let box = marquee ?? selectedBounds(draft), !model.hideMarks {
            let frame = box.applying(mapping).insetBy(dx: -3, dy: -3)
            context.setStrokeColor(FilemanTheme.current.accent.cgColor)
            context.setFillColor(FilemanTheme.current.accent.cgColor)
            context.stroke(frame, width: 1.5)
            if marquee == nil {
                let corner = CGPoint(x: box.maxX, y: box.maxY).applying(mapping)
                context.fillEllipse(in: CGRect(x: corner.x - 4, y: corner.y - 4, width: 8, height: 8))
            }
        }
    }

    private func selectedBounds(_ draft: PictureDraft) -> CGRect? {
        let selected = draft.marks.filter { model.selection.contains($0.id) }
        guard let first = selected.first else { return nil }
        return selected.dropFirst().reduce(first.bounds) { $0.union($1.bounds) }
    }

    private func imagePoint(_ local: CGPoint) -> CGPoint {
        let p = local.applying(mapping.inverted()), box = model.draft.crop
        return CGPoint(x: max(box.minX, min(p.x, box.maxX)), y: max(box.minY, min(p.y, box.maxY)))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        begin(at: convert(event.locationInWindow, from: nil), extend: event.modifierFlags.contains(.shift),
              double: event.clickCount == 2)
    }
    override func mouseDragged(with event: NSEvent) { drag(to: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { finish(at: convert(event.locationInWindow, from: nil)) }

    func begin(at p: CGPoint, extend: Bool = false, double: Bool = false) {
        guard !model.saving, model.source != nil else { return }
        gesture = nil
        staged = nil
        marquee = nil
        if model.tool == .pan {
            if double { model.zoom == nil ? model.magnify(1) : model.fit() }
            else { gesture = .pan(p, model.offset) }
            return
        }
        guard rect.contains(p) else { return }
        let point = imagePoint(p)
        model.hideMarks = false
        switch model.tool {
        case .crop:
            model.candidate = nil
            gesture = .crop(point)
        case .select:
            if let box = selectedBounds(model.draft), hypot(point.x - box.maxX, point.y - box.maxY) * magnification <= 9 {
                gesture = .move(point, box, true)
            } else if let hit = model.draft.marks.last(where: { $0.hit(point, tolerance: 5/magnification) }) {
                if double && hit.tool == .text { enterText(hit); return }
                if extend && model.selection.contains(hit.id) { model.selection.remove(hit.id); return }
                if !extend && !model.selection.contains(hit.id) { model.selection.removeAll() }
                model.selection.insert(hit.id)
                model.ink = hit.ink
                if let box = selectedBounds(model.draft) { gesture = .move(point, box, false) }
            } else {
                if !extend { model.selection.removeAll() }
                gesture = .select(point, model.selection)
            }
        case .text:
            enterText(PictureMark(tool: .text, points: [point], ink: model.ink))
        case .pan: break
        default:
            model.selection.removeAll()
            gesture = .draw(PictureMark(tool: model.tool, points: [point, point], ink: model.ink))
        }
    }

    func drag(to p: CGPoint) {
        guard let gesture, !model.saving else { return }
        let point = imagePoint(p)
        var change = model.draft
        switch gesture {
        case let .pan(start, offset):
            model.offset = CGSize(width: offset.width + p.x - start.x, height: offset.height + p.y - start.y)
        case let .draw(initial):
            var mark = staged?.marks.last ?? initial
            if mark.tool == .freehand { mark.points.append(point) }
            else { mark.points[1] = point }
            change.marks.append(mark)
            staged = change
        case let .move(start, box, resize):
            let dx = point.x - start.x, dy = point.y - start.y
            var next = box.offsetBy(dx: dx, dy: dy)
            if resize {
                next = CGRect(origin: box.origin, size: CGSize(width: max(1, box.width + dx),
                                                              height: max(1, box.height + dy)))
            }
            for i in change.marks.indices where model.selection.contains(change.marks[i].id) {
                change.marks[i] = change.marks[i].mapped(from: box, to: next)
            }
            staged = change
        case let .select(start, previous):
            let area = CGRect(x: start.x, y: start.y, width: point.x-start.x, height: point.y-start.y).standardized
            marquee = area
            model.selection = previous.union(change.marks.filter { $0.bounds.intersects(area) }.map(\.id))
        case let .crop(start):
            var dx = point.x - start.x, dy = point.y - start.y
            if model.ratio > 0 {
                let r = change.turns % 2 == 0 ? model.ratio : 1 / model.ratio
                let w = min(abs(dx), abs(dy) * r)
                dx = dx < 0 ? -w : w
                dy = dy < 0 ? -w/r : w/r
            }
            let area = CGRect(x: start.x, y: start.y, width: dx, height: dy).standardized
            model.candidate = area.width >= 1 && area.height >= 1 ? area.integral.intersection(change.crop) : nil
        }
        needsDisplay = true
    }

    func finish(at p: CGPoint) {
        guard gesture != nil else { return }
        drag(to: p)
        if let staged, !model.saving {
            if case .draw = gesture, let mark = staged.marks.last {
                if max(mark.bounds.width, mark.bounds.height) * magnification >= 1 { model.update(mark) }
            } else { model.record(staged) }
        }
        gesture = nil
        staged = nil
        marquee = nil
        needsDisplay = true
    }

    private func enterText(_ value: PictureMark) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = pic(value.text.isEmpty ? "add" : "edit")
        let field = NSTextField(string: value.text)
        field.frame.size = NSSize(width: 320, height: 26)
        field.placeholderString = L10n.t("preview.image.textPlaceholder")
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.t("native.file.confirm"))
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, !field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            var mark = value
            mark.text = field.stringValue
            self?.model.update(mark)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
            model.offset.width += event.scrollingDeltaX
            model.offset.height += event.scrollingDeltaY
        } else {
            model.magnify(magnification * pow(1.1, min(5, max(-5, event.scrollingDeltaY))))
        }
    }

    override func magnify(with event: NSEvent) { model.magnify(magnification * (1 + event.magnification)) }
}
