//
//  ButtonUtils.swift
//  Mos
//  按钮绑定策略编译与活跃快照解析器 (支持全局 + 分应用 + 预留按设备二级槽位)
//  Created by Claude on 2025/8/10.
//  Copyright © 2025年 Caldis. All rights reserved.
//

import Cocoa

struct ButtonBindingTriggerKey: Hashable {
    let type: EventType
    let code: UInt16
}

class ButtonUtils {

    // 单例
    static let shared = ButtonUtils()
    init() {
        // 订阅全局绑定与应用列表变更 (进程级单例, 无需注销)
        Options.shared.observe([.buttons, .application]) { [weak self] _ in
            self?.invalidateCache()
        }
        // 前台应用变化时 O(1) 切换活跃策略快照
        FrontmostApplicationTracker.shared.observe { [weak self] snapshot in
            self?.handleFrontmostApplicationChanged(snapshot)
        }
    }

    // MARK: - 预编译策略缓存

    private var compiledGlobalTable = ActivePolicyTable(defaultPolicy: .emptyInherit)
    private var compiledTablesByAppPath: [String: ActivePolicyTable] = [:]
    private var compiledTablesByUniqueBundleID: [String: ActivePolicyTable] = [:]
    private var activePolicyTable = ActivePolicyTable(defaultPolicy: .emptyInherit)
    private var cachedHasAnyEnabledBindingAcrossAllScopes = false
    private var isDirty = true
    /// 按钮重映射缓存 (本地新引擎)
    private var cachedRemaps: [ButtonRemap] = []
    private var cachedRemapsByTriggerKey: [ButtonBindingTriggerKey: [ButtonRemap]] = [:]

    /// 供 P2 ButtonInterceptionPlan 判断是否需要保持 ButtonCore 主动拦截 tap
    var hasAnyEnabledBindingAcrossAllScopes: Bool {
        refreshCacheIfNeeded()
        return cachedHasAnyEnabledBindingAcrossAllScopes
    }

    // MARK: - 活跃策略与统一获胜绑定查询

    /// 返回给定上下文 (默认当前前台应用) 的预编译按键策略.
    func activePolicy(for context: PolicyContext? = nil) -> CompiledButtonPolicy {
        refreshCacheIfNeeded()
        guard let context else {
            return activePolicyTable.defaultPolicy
        }
        return resolveTable(for: context).policy(for: context.device)
    }

    /// 热路径快筛: 当前活跃按键策略是否包含任何 Mos Scroll 动作绑定.
    func hasMosScrollBindingsInActivePolicy(for context: PolicyContext? = nil) -> Bool {
        return activePolicy(for: context).hasMosScrollBindings
    }

    /// 唯一获胜绑定解析: 在所有动作类型中按统一优先级选出单个获胜绑定, 消除多消费者分歧.
    func resolveWinningBinding(
        for event: InputEvent,
        context: PolicyContext? = nil
    ) -> ButtonBinding? {
        refreshCacheIfNeeded()
        let deviceKey = context?.device ?? event.device.map { DeviceProfileKey(device: $0) }
        let table: ActivePolicyTable
        if let context {
            table = resolveTable(for: context)
        } else {
            table = activePolicyTable
        }
        return table.policy(for: deviceKey).winningBinding(for: event)
    }

    // MARK: - 兼容旧调用面

    /// 获取当前活跃策略的按钮绑定列表 (已预解析 custom:: 缓存)
    func getButtonBindings() -> [ButtonBinding] {
        return activePolicy().allBindings
    }

    func getButtonBindings(for type: EventType, code: UInt16) -> [ButtonBinding] {
        return activePolicy().enabledBindings(for: type, code: code)
    }

    func getBestMatchingBinding(
        for event: InputEvent,
        where predicate: ((ButtonBinding) -> Bool)? = nil
    ) -> ButtonBinding? {
        refreshCacheIfNeeded()
        let deviceKey = event.device.map { DeviceProfileKey(device: $0) }
        return activePolicyTable.policy(for: deviceKey).winningBinding(for: event, where: predicate)
    }

    // MARK: - 按钮重映射查询 (新引擎)

    /// 是否已配置任何按钮重映射 (新引擎启用开关)
    var hasButtonRemaps: Bool {
        refreshCacheIfNeeded()
        return !cachedRemaps.isEmpty
    }

    /// 获取当前应用的按钮重映射列表
    func getRemaps() -> [ButtonRemap] {
        refreshCacheIfNeeded()
        return cachedRemaps
    }

    /// 获取指定按钮的重映射候选
    func getRemaps(for button: UInt16) -> [ButtonRemap] {
        return getRemaps(for: .mouse, code: button)
    }

    /// 获取指定触发类型的重映射候选 (鼠标按钮或键盘快捷键)
    func getRemaps(for eventType: EventType, code: UInt16) -> [ButtonRemap] {
        refreshCacheIfNeeded()
        return cachedRemapsByTriggerKey[
            ButtonBindingTriggerKey(type: eventType, code: code)
        ] ?? []
    }

    /// 当前修饰键下该按钮配置的最大点击层级 (0 = 无匹配 remap)
    func maxLevel(for button: UInt16, modifiers: CGEventFlags) -> Int {
        var result = 0
        for remap in getRemaps(for: .mouse, code: button) where remap.isEnabled {
            guard remap.precondition.matchPriority(for: modifiers) != nil else { continue }
            result = max(result, remap.trigger.level)
        }
        return result
    }

    /// 查询 (button, level, duration) 的最佳匹配 remap
    func remap(
        for button: UInt16,
        level: Int,
        duration: ButtonTriggerDuration,
        modifiers: CGEventFlags
    ) -> ButtonRemap? {
        let candidates = getRemaps(for: .mouse, code: button).filter {
            $0.isEnabled &&
            $0.trigger.level == level &&
            $0.trigger.duration == duration
        }
        var best: ButtonRemap?
        var bestPriority = Int.min
        for candidate in candidates {
            guard let priority = candidate.precondition.matchPriority(for: modifiers) else { continue }
            if priority > bestPriority {
                best = candidate
                bestPriority = priority
            }
        }
        return best
    }

    /// 匹配键盘快捷键触发: 与旧版组合键录制语义一致, 修饰键必须精确匹配
    /// (函数键可以不带修饰键). 键盘触发没有单击层级, 取第一个精确匹配的 remap.
    func keyboardRemap(for event: InputEvent) -> ButtonRemap? {
        guard event.type == .keyboard else { return nil }
        let candidates = getRemaps(for: .keyboard, code: event.code)
        let mask = UInt(KeyCode.modifiersMask)
        let actual = UInt(event.modifiers.rawValue) & mask
        for remap in candidates where remap.isEnabled {
            let expected = remap.precondition.keyboardModifiers & mask
            if expected == actual {
                return remap
            }
        }
        return nil
    }

    /// 标记缓存失效 (绑定或应用策略变更后调用)
    func invalidateCache() {
        assertMainThread()
        isDirty = true
    }

    // MARK: - 离线编译与 O(1) 快照切换

    private func handleFrontmostApplicationChanged(_ snapshot: FrontmostApplicationSnapshot) {
        guard !isDirty else { return }
        activePolicyTable = resolveTable(for: snapshot.policyContext)
    }

    private func refreshCacheIfNeeded() {
        guard isDirty else { return }
        recompileAllPolicies()
        cachedRemaps = Options.shared.buttons.remaps
        cachedRemapsByTriggerKey = Dictionary(grouping: cachedRemaps) {
            ButtonBindingTriggerKey(type: $0.trigger.eventType, code: $0.trigger.buttonNumber)
        }
        isDirty = false
    }

    private func recompileAllPolicies() {
        let globalPolicy = CompiledButtonPolicy.compile(
            mode: .custom,
            rawBindings: Options.shared.buttons.binding
        )
        compiledGlobalTable = ActivePolicyTable(defaultPolicy: globalPolicy)

        var pathTables: [String: ActivePolicyTable] = [:]
        var bundleCounts: [String: Int] = [:]
        let apps = Options.shared.application.applications.allElements
        for app in apps {
            if let bid = app.bundleIdentifier, !bid.isEmpty {
                bundleCounts[bid, default: 0] += 1
            }
        }

        var uniqueBundleTables: [String: ActivePolicyTable] = [:]
        var anyEnabled = !globalPolicy.isEmpty

        for app in apps {
            let table: ActivePolicyTable
            if app.buttonMode == .inherit {
                table = compiledGlobalTable
            } else {
                let policy = CompiledButtonPolicy.compile(
                    mode: app.buttonMode,
                    rawBindings: app.buttons.binding
                )
                table = ActivePolicyTable(defaultPolicy: policy)
                if !policy.isEmpty {
                    anyEnabled = true
                }
            }
            pathTables[app.path] = table
            if let bid = app.bundleIdentifier, !bid.isEmpty, bundleCounts[bid] == 1 {
                uniqueBundleTables[bid] = table
            }
        }

        compiledTablesByAppPath = pathTables
        compiledTablesByUniqueBundleID = uniqueBundleTables
        cachedHasAnyEnabledBindingAcrossAllScopes = anyEnabled
        isDirty = false

        // 同步刷新当前前台应用对应的活跃策略表
        activePolicyTable = resolveTable(for: FrontmostApplicationTracker.shared.currentSnapshot.policyContext)
    }

    private func resolveTable(for context: PolicyContext) -> ActivePolicyTable {
        if let bundlePath = context.targetBundlePath, let table = compiledTablesByAppPath[bundlePath] {
            return table
        }
        if let executablePath = context.targetExecutablePath, let table = compiledTablesByAppPath[executablePath] {
            return table
        }
        if let bundleID = context.targetBundleIdentifier, let table = compiledTablesByUniqueBundleID[bundleID] {
            return table
        }
        return compiledGlobalTable
    }
}
