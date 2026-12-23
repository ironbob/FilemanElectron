import AppKit
import Foundation

@MainActor
final class MainSplitViewController: NSSplitViewController {
    let sidebarViewController: SidebarViewController
    let workspaceViewController: WorkspaceViewController
    let inspectorViewController: InspectorViewController

    private(set) var sidebarItem: NSSplitViewItem!
    private(set) var workspaceItem: NSSplitViewItem!
    private(set) var inspectorItem: NSSplitViewItem!
    private var didSetInitialWidths = false

    var onInspectorVisibilityChange: ((Bool) -> Void)?

    init(
        sidebar: SidebarViewController,
        workspace: WorkspaceViewController,
        inspector: InspectorViewController
    ) {
        self.sidebarViewController = sidebar
        self.workspaceViewController = workspace
        self.inspectorViewController = inspector
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarViewController)
        sidebar.minimumThickness = UITuning.sidebarMinWidth
        sidebar.maximumThickness = UITuning.sidebarMaxWidth
        sidebar.preferredThicknessFraction = 0.18
        sidebar.canCollapse = true
        sidebar.allowsFullHeightLayout = true
        sidebar.holdingPriority = .defaultHigh
        sidebarItem = sidebar

        let workspace = NSSplitViewItem(viewController: workspaceViewController)
        workspace.minimumThickness = 520
        workspace.holdingPriority = .defaultLow
        workspaceItem = workspace

        let inspector = NSSplitViewItem(inspectorWithViewController: inspectorViewController)
        inspector.minimumThickness = UITuning.inspectorWidth
        inspector.maximumThickness = UITuning.inspectorWidth + 36
        inspector.canCollapse = true
        inspector.allowsFullHeightLayout = true
        inspector.holdingPriority = .defaultHigh
        inspectorItem = inspector

        addSplitViewItem(sidebar)
        addSplitViewItem(workspace)
        addSplitViewItem(inspector)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(splitDidResize(_:)),
            name: NSSplitView.didResizeSubviewsNotification,
            object: splitView
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !didSetInitialWidths, view.bounds.width > 0 else { return }
        didSetInitialWidths = true
        splitView.setPosition(UITuning.sidebarPreferredWidth, ofDividerAt: 0)
        let inspectorWidth = inspectorItem.isCollapsed ? 0 : UITuning.inspectorWidth
        splitView.setPosition(view.bounds.width - inspectorWidth, ofDividerAt: 1)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !didSetInitialWidths, view.bounds.width > 0 {
            didSetInitialWidths = true
            splitView.setPosition(UITuning.sidebarPreferredWidth, ofDividerAt: 0)
            let inspectorWidth = inspectorItem.isCollapsed ? 0 : UITuning.inspectorWidth
            splitView.setPosition(view.bounds.width - inspectorWidth, ofDividerAt: 1)
        }
    }

    var isInspectorCollapsed: Bool {
        inspectorItem?.isCollapsed ?? true
    }

    var isSidebarCollapsed: Bool {
        sidebarItem?.isCollapsed ?? false
    }

    func setInspectorCollapsed(_ collapsed: Bool, animated: Bool) {
        guard let inspectorItem, inspectorItem.isCollapsed != collapsed else { return }
        if animated {
            inspectorItem.animator().isCollapsed = collapsed
        } else {
            inspectorItem.isCollapsed = collapsed
        }
        onInspectorVisibilityChange?(!collapsed)
    }

    func toggleInspectorDrawer(animated: Bool = true) {
        setInspectorCollapsed(!isInspectorCollapsed, animated: animated)
    }

    @objc private func splitDidResize(_ notification: Notification) {
        onInspectorVisibilityChange?(!isInspectorCollapsed)
    }
}
