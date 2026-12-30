import AppKit
import FilemanHost
import Foundation

@MainActor
final class DualPaneViewController: NSSplitViewController {
    let leftPane: FilePaneViewController
    let rightPane: FilePaneViewController
    private var lastExtent: CGFloat = 0

    init(leftState: PaneState, rightState: PaneState, iconProvider: SystemIconProvider, delegate: FilePaneDelegate) {
        self.leftPane = FilePaneViewController(state: leftState, iconProvider: iconProvider, delegate: delegate)
        self.rightPane = FilePaneViewController(state: rightState, iconProvider: iconProvider, delegate: delegate)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.autosaveName = nil

        let leftItem = NSSplitViewItem(viewController: leftPane)
        leftItem.minimumThickness = 260
        leftItem.holdingPriority = .defaultLow
        let rightItem = NSSplitViewItem(viewController: rightPane)
        rightItem.canCollapse = true
        rightItem.minimumThickness = 260
        rightItem.holdingPriority = .defaultLow
        addSplitViewItem(leftItem)
        addSplitViewItem(rightItem)
    }

    private var rightItem: NSSplitViewItem? {
        splitViewItems.count > 1 ? splitViewItems[1] : nil
    }

    var isRightVisible: Bool {
        guard let rightItem else { return false }
        return !rightItem.isCollapsed
    }

    func setRightVisible(_ visible: Bool, animated: Bool) {
        guard let rightItem else { return }
        let targetCollapsed = !visible
        if rightItem.isCollapsed == targetCollapsed { return }
        if animated && BrowserMotion.enabled {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                rightItem.animator().isCollapsed = targetCollapsed
            }
        } else {
            rightItem.isCollapsed = targetCollapsed
        }
    }

    private var extent: CGFloat {
        splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
    }

    func setStacked(_ stacked: Bool) {
        guard splitView.isVertical == stacked else { return }
        for item in splitViewItems { item.minimumThickness = stacked ? 145 : 260 }
        splitView.isVertical = !stacked
        lastExtent = 0
        splitView.adjustSubviews()
        equalizePanesIfNeeded()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = extent
        guard width > 1, width != lastExtent else { return }
        lastExtent = width
        guard let rightItem, !rightItem.isCollapsed else { return }
        splitView.setPosition(floor((width - splitView.dividerThickness) / 2), ofDividerAt: 0)
    }

    func equalizePanesIfNeeded() {
        guard let rightItem, !rightItem.isCollapsed else { return }
        let width = extent
        guard width > 0 else { return }
        lastExtent = width
        splitView.setPosition(floor((width - splitView.dividerThickness) / 2), ofDividerAt: 0)
    }
}
