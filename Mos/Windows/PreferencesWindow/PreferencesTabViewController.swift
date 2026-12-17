//
//  PreferencesTabViewController.swift
//  Mos
//  偏好设置的 TabViewController 容器
//  Created by Caldis on 2017/1/20.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

enum PreferencesWindowMetrics {
    /// 偏好面板固定内容宽度; 切换 tab 时只改变高度, 避免 toolbar 按钮重排.
    static let contentWidth: CGFloat = 450
}

class PreferencesTabViewController: NSTabViewController {
    private let backdrop = NSVisualEffectView()
    private var requestedContentSize: NSSize?

    override func viewDidLoad() {
        super.viewDidLoad()
        // 本地化"设备"tab 标题
        if let devicesItem = tabViewItems.first(where: { $0.identifier as? String == "devices" }) {
            devicesItem.label = NSLocalizedString("preferences_tab_devices", comment: "")
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if backdrop.superview == nil {
            // Let the selected pane keep its fitting size while the window animates below it.
            let tabConstraints = view.constraints.filter {
                $0.firstItem === tabView || $0.secondItem === tabView
            }
            NSLayoutConstraint.deactivate(tabConstraints)
            backdrop.blendingMode = .behindWindow
            if #available(macOS 10.14, *) { backdrop.material = .toolTip }
            view.addSubview(backdrop, positioned: .below, relativeTo: tabView)
            // Keep the existing material behind the transparent toolbar, including during a resize.
            backdrop.frame.size = NSSize(width: 1000, height: 1000)
            NSLayoutConstraint.activate([
                tabView.topAnchor.constraint(equalTo: view.topAnchor),
                tabView.leftAnchor.constraint(equalTo: view.leftAnchor),
                backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                backdrop.leftAnchor.constraint(equalTo: view.leftAnchor)
            ])
        }
        requestedContentSize = nil
        if let pane = tabView.selectedTabViewItem?.viewController {
            updateWindowSize(for: pane, animated: false)
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let pane = tabViewItem?.viewController {
            updateWindowSize(for: pane)
        }
    }

    // 更新窗口尺寸以适应当前内容: 只改高度, 宽度始终保持偏好面板标准宽.
    // 若跟随 tab 内容 frame.width, 没有钉死宽度的页 (例如设备页) 会把窗口拉窄,
    // toolbar tab 按钮随窗口重排, 看起来像切换时变宽变窄.
    func updateWindowSize(for pane: NSViewController, animated: Bool = true) {
        guard backdrop.superview != nil, let window = view.window,
              pane === tabView.selectedTabViewItem?.viewController else { return }
        pane.view.layoutSubtreeIfNeeded()
        let fittingSize = pane.view.fittingSize
        let size = NSSize(width: PreferencesWindowMetrics.contentWidth, height: fittingSize.height)
        guard size.height > 0, size != requestedContentSize else { return }
        requestedContentSize = size

        // AppKit sizes the content below the toolbar and keeps the window's top edge in place.
        if animated && window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            Utils.groupAnimatorContainer { _ in window.setContentSize(size) }
        } else {
            window.setContentSize(size)
        }
    }
}
