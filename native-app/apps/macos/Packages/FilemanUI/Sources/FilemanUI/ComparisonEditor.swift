import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class ComparisonDraft: NSObject, NSTextViewDelegate, @MainActor NSTextStorageDelegate, Identifiable {
    let patch: ComparisonPatch
    let toRight: Bool
    let scroll = NSTextView.scrollableTextView()
    let editor: NSTextView
    let undo = UndoManager()
    var saving = false
    var issue: String?
    var changed = true
    var title: String?
    var merge = false

    init(_ patch: ComparisonPatch, toRight: Bool) {
        self.patch = patch
        self.toRight = toRight
        editor = scroll.documentView as! NSTextView
        super.init()
        editor.delegate = self
        editor.textStorage?.delegate = self
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 10)
        editor.string = patch.previous
        undo.removeAllActions()
        undo.beginUndoGrouping()
        editor.insertText(patch.proposed, replacementRange: NSRange(location: 0, length: patch.previous.utf16.count))
        editor.breakUndoCoalescing()
        undo.endUndoGrouping()
        editor.setSelectedRange(patch.selection)
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        changed = !textStorage.string.utf8.elementsEqual(patch.previous.utf8)
    }
}

private struct DraftArea: NSViewRepresentable {
    let draft: ComparisonDraft
    func makeNSView(context: Context) -> NSScrollView {
        DispatchQueue.main.async {
            draft.editor.scrollRangeToVisible(draft.patch.selection)
            draft.editor.window?.makeFirstResponder(draft.editor)
        }
        return draft.scroll
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) {
        draft.editor.isEditable = !draft.saving
    }
}

struct ComparisonEditor: View {
    let viewer: ComparisonViewer
    let draft: ComparisonDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(draft.title ?? cmp(draft.toRight ? "adoptLeft" : "adoptRight")).font(.headline)
                Spacer()
                Button(cmp("undoEdit")) { draft.undo.undo() }.disabled(draft.saving)
                Button(cmp("redoEdit")) { draft.undo.redo() }.disabled(draft.saving)
            }
            Text((draft.patch.deviceID == "local" ? "" : draft.patch.deviceID + " · ") + draft.patch.destination.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            DraftArea(draft: draft).frame(minHeight: 280)
            Text(cmp("backupHint")).foregroundStyle(.secondary).font(.caption)
            if let issue = draft.issue { Text(issue).foregroundStyle(.red).lineLimit(3) }
            HStack {
                if draft.saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("native.file.cancel")) { viewer.draft = nil }.keyboardShortcut(.cancelAction)
                    .disabled(draft.saving)
                Button(cmp("saveBackup")) { viewer.saveDraft() }
                    .buttonStyle(.borderedProminent).disabled(draft.saving || !draft.changed)
            }
        }.padding(18).frame(width: 640, height: 470).interactiveDismissDisabled()
    }
}
