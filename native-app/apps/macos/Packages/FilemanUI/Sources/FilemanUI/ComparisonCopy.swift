import AppKit
import FilemanCoreFFI

extension ComparisonModel {
    struct CopyItem {
        let source: ComparisonItem
        let target: ComparisonItem?
        let folder: ComparisonItem
        let parent: CompareNode
    }

    func plan(toRight: Bool) -> [CopyItem] {
        guard !busy, let workspace, !selection.isEmpty, tree.detail == nil else { return [] }
        let nodes = selected
        var items = [CopyItem]()
        for node in nodes {
            guard let parent = node.parent, node.detail == nil,
                  node.pair.status != .conflict, node.pair.status != .typeMismatch,
                  let item = toRight ? node.pair.left : node.pair.right, item.kind != .symlink,
                  let directory = toRight ? parent.pair.right : parent.pair.left,
                  workspace.canWrite(to: directory.file.deviceID, path: directory.file.path),
                  !node.directory || !filtering else { return [] }
            var ancestor: CompareNode? = parent
            while let current = ancestor {
                if current.detail != nil || selection.contains(current.id) { return [] }
                ancestor = current.parent
            }
            let other = toRight ? node.pair.right : node.pair.left
            guard item.file != other?.file else { return [] }
            items.append(.init(source: item, target: other, folder: directory, parent: parent))
        }
        return items
    }

    func askCopy(toRight: Bool) {
        let items = plan(toRight: toRight)
        guard !items.isEmpty, let window = workspace?.view.window else { return }
        let alert = NSAlert()
        let conflicts = items.filter { $0.target != nil }
        alert.messageText = cmp(toRight ? "confirmRight" : "confirmLeft", ["count": "\(items.count)"])
        let paths = items.prefix(5).map { $0.source.file.path + " → " + $0.folder.file.path }
        alert.informativeText = cmp("impact", ["count": "\(conflicts.count)"]) + "\n\n" + paths.joined(separator: "\n")
        alert.addButton(withTitle: L10n.t("native.file.cancel")).keyEquivalent = "\r"
        alert.addButton(withTitle: cmp(conflicts.isEmpty ? "copy" : "both"))
        if !conflicts.isEmpty {
            alert.addButton(withTitle: cmp("skip"))
            if conflicts.allSatisfy({ item in
                item.source.kind == .file && item.target?.kind == .file && item.target?.name == item.source.name
            }) {
                let replace = alert.addButton(withTitle: cmp("replace"))
                replace.hasDestructiveAction = true
                replace.keyEquivalent = ""
            }
        }
        let ids = selection
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, workspace?.activeTab.tool === self, selection == ids else { return }
            switch response.rawValue {
            case 1001: submitCopy(items, strategy: .rename)
            case 1002: submitCopy(items, strategy: .skip)
            case 1003: submitCopy(items, strategy: .overwrite)
            default: break
            }
        }
    }

    func submitCopy(_ items: [CopyItem], strategy: ConflictStrategy) {
        guard !items.isEmpty, !busy, !closed, let workspace else { return }
        copying = true
        message = nil
        workspace.taskCenter.submit { [self] in
            var affected = [UUID: CompareNode]()
            var failure: String?
            do {
                let run = try core.beginTool()
                for item in items {
                    if strategy == .skip && item.target != nil { continue }
                    let orig = try await run.inspectForComparison(item.source.file)
                    let folder = try await run.inspectForComparison(item.folder.file)
                    guard orig == item.source, folder.kind == .dir,
                          workspace.canWrite(to: folder.file.deviceID, path: folder.file.path) else {
                        throw CoreError.io(cmp("changed"))
                    }
                    var conflict = strategy == .skip ? ConflictStrategy.skip : .rename
                    if strategy == .overwrite, let target = item.target {
                        guard orig.kind == .file, target.kind == .file, orig.name == target.name,
                              try await run.inspectForComparison(target.file) == target else {
                            throw CoreError.io(cmp("changed"))
                        }
                        conflict = .overwrite
                    }
                    affected[item.parent.id] = item.parent
                    let request = FileRequest(.copy, deviceID: orig.file.deviceID, targetDeviceID: folder.file.deviceID,
                                              paths: [orig.file.path], destination: folder.file.path, conflict: conflict)
                    if conflict == .overwrite && (request.deviceID != "local" || request.targetDeviceID != "local") {
                        let review = try await core.reviewTransfer(request)
                        guard let target = item.target, review.canReplace, review.conflicts == [target.file.path],
                              try await run.inspectForComparison(target.file) == target,
                              try await run.inspectForComparison(orig.file) == orig else {
                            throw CoreError.io(cmp("changed"))
                        }
                        _ = try await review.commit(.overwrite)
                    } else {
                        _ = try await core.perform(request)
                    }
                }
            } catch { failure = inspectionError(error) }
            copying = false
            if !closed && !affected.isEmpty {
                // Refresh only outermost affected subtrees. An ancestor refresh
                // already visits its previously scanned descendants.
                scan(affected.values.filter { node in
                    var parent = node.parent
                    while let p = parent {
                        if affected[p.id] != nil { return false }
                        parent = p.parent
                    }
                    return true
                }, mode: .refresh)
            }
            message = failure
            workspace.refreshVisible()
        }
    }
}
