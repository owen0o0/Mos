//
//  InputProcessor.swift
//  Mos
//  统一事件处理器 - 接收 InputEvent, 匹配 ButtonBinding, 执行动作
//  Created by Mos on 2026/3/16.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

// MARK: - InputResult
/// 事件处理结果
enum InputResult: Equatable {
    case consumed     // 事件已处理,不再传递
    case passthrough  // 事件未匹配,继续传递
}

// MARK: - InputProcessor
/// 统一事件处理器
/// 从 ButtonUtils 获取绑定配置, 匹配 InputEvent, 执行 ShortcutExecutor
/// 使用 activeBindings 表跟踪按下中的绑定, 确保 Up 事件正确配对
class InputProcessor: ModifierFlagsProviding {
    static let shared = InputProcessor()
    init() {
        NSLog("Module initialized: InputProcessor")
        clickCycle.delegate = self
    }

    private static let mosScrollTapReplayMovementTolerance: CGFloat = 8.0
    private static let pendingTriggerClickLimit = 64

    /// 新引擎点击周期状态机 (按钮重映射)
    let clickCycle = ClickCycle()

    // MARK: - Active Bindings Table
    /// 跟踪当前按下中的 stateful 动作, 用于 Up 事件配对
    private var activeBindings: [TriggerKey: ActiveBindingSession] = [:]
    private var consumedTriggerClicks: Set<NativeMouseClick> = []

    private struct TriggerKey: Hashable {
        let type: EventType
        let code: UInt16
    }

    private struct NativeMouseClick: Hashable {
        let button: UInt16
        let number: Int64

        init?(_ event: InputEvent) {
            guard event.type == .mouse, case let .cgEvent(mouseEvent) = event.source else { return nil }
            button = event.code
            // Core Graphics gives matching mouse downs and ups the same event number.
            number = mouseEvent.getIntegerValueField(.mouseEventNumber)
        }
    }

    private struct ActiveBindingSession {
        let action: ResolvedAction
        let mouseSessionID: UUID?
        var mosScrollTapReplay: MosScrollTapReplay?
    }

    private struct MosScrollTapReplay {
        let context: MouseTapReplayContext
        /// 仅 CG 鼠标事件设置。HID++/Logi 按键不可靠更新 NSEvent.pressedMouseButtons,
        /// 不能用 AppKit 的物理按钮位图做兜底释放判断。
        let releaseCheckButtonNumber: Int64?
        var didScroll = false
    }

    /// 清空所有活跃绑定和虚拟修饰键状态 (ButtonCore disable 时调用, 防止状态残留)
    func clearActiveBindings() {
        assertMainThread()
        // 新引擎 stateful 会话先释放 (经 delegate 执行 up)
        clickCycle.killAll()
        for session in activeBindings.values where session.action.executionMode == .stateful {
            ShortcutExecutor.shared.execute(
                action: session.action,
                phase: .up,
                mouseSessionID: session.mouseSessionID
            )
        }
        activeBindings.removeAll()
        consumedTriggerClicks.removeAll(keepingCapacity: true)
        activeModifierFlags = 0
        MouseInteractionSessionController.shared.clearAllSessions()
        MouseInteractionSessionController.shared.refreshMotionTapState()
    }

    // MARK: - Virtual Modifier Flags
    /// 当前激活的虚拟修饰键 flags (从 activeBindings 中所有自定义修饰键绑定动态派生)
    /// ButtonCore 回调读取此值, 注入到 passthrough 的键盘事件中
    private(set) var activeModifierFlags: UInt64 = 0

    /// 从 activeBindings 表重新计算 activeModifierFlags
    private func recomputeActiveModifierFlags() {
        var flags: UInt64 = 0
        for session in activeBindings.values {
            guard case let .customKey(code, modifiers) = session.action,
                  KeyCode.modifierKeys.contains(code) else { continue }
            flags |= modifiers | KeyCode.getKeyMask(code).rawValue
        }
        for effect in clickCycle.activeStatefulEffects {
            guard case let .customKey(code, modifiers) = effect,
                  KeyCode.modifierKeys.contains(code) else { continue }
            flags |= modifiers | KeyCode.getKeyMask(code).rawValue
        }
        activeModifierFlags = flags
        MouseInteractionSessionController.shared.refreshMotionTapState()
    }

    /// 合并当前物理修饰键与虚拟修饰键, 供 synthetic / rewritten 事件复用
    func combinedModifierFlags(physicalModifiers: CGEventFlags? = nil) -> CGEventFlags {
        let physicalFlags = physicalModifiers ?? CGEventSource.flagsState(.combinedSessionState)
        return CGEventFlags(rawValue: physicalFlags.rawValue | activeModifierFlags)
    }

    /// 处理输入事件
    /// - Parameter event: 统一输入事件
    /// - Returns: .consumed 表示事件已处理, .passthrough 表示未匹配
    func process(_ event: InputEvent) -> InputResult {
        assertMainThread()
        // 新引擎启用后, 鼠标按钮走 ClickCycle; 键盘快捷键走 keyboardRemap
        if ButtonUtils.shared.hasButtonRemaps {
            return processButtonRemapEngine(event)
        }
        return processLegacy(event)
    }

    /// 新引擎: 鼠标按钮 → ClickCycle, 键盘事件 → keyboardRemap
    private func processButtonRemapEngine(_ event: InputEvent) -> InputResult {
        if event.type == .keyboard {
            return processKeyboardRemapEngine(event)
        }
        guard event.type == .mouse else {
            return .passthrough
        }
        switch event.phase {
        case .down:
            return clickCycle.handleDown(button: event.code, modifiers: event.modifiers) == .consumed
                ? .consumed
                : .passthrough
        case .up:
            return clickCycle.handleUp(button: event.code, modifiers: event.modifiers) == .consumed
                ? .consumed
                : .passthrough
        }
    }

    /// 新引擎键盘触发: 精确匹配键盘快捷键后执行 effect.
    /// 与旧组合键触发一致: 按下沿执行/进入 stateful 会话, 抬起沿释放 stateful 动作.
    private func processKeyboardRemapEngine(_ event: InputEvent) -> InputResult {
        if event.phase == .up {
            return releaseActiveBinding(for: event) ? .consumed : .passthrough
        }
        guard let remap = ButtonUtils.shared.keyboardRemap(for: event),
              let action = ShortcutExecutor.shared.resolve(effect: remap.effect) else {
            return .passthrough
        }

        if action.executionMode == .trigger {
            ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: event.modifiers)
            return .consumed
        }

        let key = TriggerKey(type: event.type, code: event.code)
        if let existing = activeBindings.removeValue(forKey: key) {
            ShortcutExecutor.shared.execute(
                action: existing.action,
                phase: .up,
                mouseSessionID: existing.mouseSessionID,
                inputModifiers: event.modifiers
            )
        }
        let executionResult = ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: event.modifiers)
        activeBindings[key] = ActiveBindingSession(
            action: action,
            mouseSessionID: executionResult.mouseSessionID,
            mosScrollTapReplay: nil
        )
        recomputeActiveModifierFlags()
        return .consumed
    }

    /// 旧引擎: 键盘/鼠标绑定 (新引擎未启用时的过渡路径)
    private func processLegacy(_ event: InputEvent) -> InputResult {
        let pendingClick = consumedTriggerClicks.isEmpty ? nil : NativeMouseClick(event)
        if let pendingClick {
            // A new down supersedes a lost up when a producer reuses an event number.
            let matched = consumedTriggerClicks.remove(pendingClick) != nil
            if matched && event.phase == .up {
                return .consumed
            }
        }

        if event.phase == .up {
            // Up 事件: 按 (type, code) 查表, 忽略 modifiers (用户可能已松开修饰键)
            if releaseActiveBinding(for: event) {
                return .consumed
            }
            return .passthrough
        }

        // Down 事件: 统一优先级解析唯一获胜绑定 (type + code + modifiers + deviceFilter)
        let key = TriggerKey(type: event.type, code: event.code)
        guard let binding = ButtonUtils.shared.resolveWinningBinding(for: event) else {
            return .passthrough
        }
        guard let action = ShortcutExecutor.shared.resolveAction(
                named: binding.systemShortcutName,
                binding: binding
              ) else {
            return .passthrough
        }

        if action.executionMode == .trigger {
            if let click = pendingClick ?? NativeMouseClick(event) {
                // Bound the state when another input tool drops releases.
                if consumedTriggerClicks.count >= Self.pendingTriggerClickLimit {
                    consumedTriggerClicks.removeAll(keepingCapacity: true)
                }
                consumedTriggerClicks.insert(click)
            }
            ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: event.modifiers)
            return .consumed
        }

        if let existing = activeBindings.removeValue(forKey: key) {
            ShortcutExecutor.shared.execute(
                action: existing.action,
                phase: .up,
                mouseSessionID: existing.mouseSessionID,
                inputModifiers: event.modifiers
            )
        }

        let executionResult = ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: event.modifiers)
        activeBindings[key] = ActiveBindingSession(
            action: action,
            mouseSessionID: executionResult.mouseSessionID,
            mosScrollTapReplay: mosScrollTapReplay(for: action, event: event)
        )
        recomputeActiveModifierFlags()
        return .consumed
    }

    private func releaseActiveBinding(for event: InputEvent) -> Bool {
        let key = TriggerKey(type: event.type, code: event.code)
        if let session = activeBindings.removeValue(forKey: key) {
            release(session, with: event)
            return true
        }
        return false
    }

    private func release(_ session: ActiveBindingSession, with event: InputEvent) {
        ShortcutExecutor.shared.execute(
            action: session.action,
            phase: .up,
            mouseSessionID: session.mouseSessionID,
            inputModifiers: event.modifiers
        )
        if let tapReplay = session.mosScrollTapReplay,
           shouldReplayMosScrollTap(tapReplay, releaseEvent: event) {
            ShortcutExecutor.shared.replayMouseTap(tapReplay.context)
        }
        recomputeActiveModifierFlags()
    }

    /// 标记 Mos Scroll 会话已经被真实滚动使用; 后续 mouseUp 不再重放原始点击。
    /// 已标记的会话不重复写回, 避免滚动高频路径上的无意义字典更新。
    func markMosScrollActionSessionsUsedForScroll() {
        for key in activeBindings.keys {
            guard var session = activeBindings[key],
                  var tapReplay = session.mosScrollTapReplay,
                  !tapReplay.didScroll else { continue }
            tapReplay.didScroll = true
            session.mosScrollTapReplay = tapReplay
            activeBindings[key] = session
        }
    }

    /// CG 鼠标按钮丢失 Up 事件时的兜底释放。
    /// 只在真实滚轮 delta 到达后调用, 因此不会给普通按键处理路径增加持续开销。
    func releaseMosScrollMouseSessionsIfPhysicalButtonsAreUp() {
        let releasedKeys = activeBindings.compactMap { key, session -> TriggerKey? in
            guard let tapReplay = session.mosScrollTapReplay,
                  let buttonNumber = tapReplay.releaseCheckButtonNumber,
                  !Self.isMouseButtonPressed(buttonNumber) else {
                return nil
            }
            return key
        }

        guard !releasedKeys.isEmpty else { return }

        for key in releasedKeys {
            guard let session = activeBindings.removeValue(forKey: key) else { continue }
            ShortcutExecutor.shared.execute(
                action: session.action,
                phase: .up,
                mouseSessionID: session.mouseSessionID
            )
        }
        recomputeActiveModifierFlags()
    }

    private func mosScrollTapReplay(for action: ResolvedAction, event: InputEvent) -> MosScrollTapReplay? {
        guard case .mosScroll = action,
              let context = ShortcutExecutor.shared.mouseTapReplayContext(for: event) else {
            return nil
        }
        return MosScrollTapReplay(
            context: context,
            releaseCheckButtonNumber: releaseCheckButtonNumber(for: event, context: context)
        )
    }

    private func releaseCheckButtonNumber(for event: InputEvent, context: MouseTapReplayContext) -> Int64? {
        guard event.type == .mouse,
              case .cgEvent = event.source else {
            return nil
        }
        return context.buttonNumber
    }

    private func shouldReplayMosScrollTap(_ tapReplay: MosScrollTapReplay, releaseEvent: InputEvent) -> Bool {
        guard !tapReplay.didScroll else {
            return false
        }
        guard let downLocation = tapReplay.context.location,
              case .cgEvent(let cgEvent) = releaseEvent.source else {
            return true
        }
        let upLocation = cgEvent.location
        let deltaX = downLocation.x - upLocation.x
        let deltaY = downLocation.y - upLocation.y
        let distance = hypot(deltaX, deltaY)
        return distance <= Self.mosScrollTapReplayMovementTolerance
    }

    private static func isMouseButtonPressed(_ buttonNumber: Int64) -> Bool {
        guard buttonNumber >= 0,
              buttonNumber < Int64(Int.bitWidth) else {
            return true
        }
        return (NSEvent.pressedMouseButtons & (1 << Int(buttonNumber))) != 0
    }
}

// MARK: - ClickCycleDelegate (新引擎)
extension InputProcessor: ClickCycleDelegate {

    func clickCycle(_ cycle: ClickCycle, maxLevelForButton button: UInt16, modifiers: CGEventFlags) -> Int {
        return ButtonUtils.shared.maxLevel(for: button, modifiers: modifiers)
    }

    func clickCycle(_ cycle: ClickCycle, remapForButton button: UInt16, level: Int, duration: ButtonTriggerDuration, modifiers: CGEventFlags) -> ButtonRemap? {
        return ButtonUtils.shared.remap(
            for: button,
            level: level,
            duration: duration,
            modifiers: modifiers
        )
    }

    func clickCycle(_ cycle: ClickCycle, isStatefulEffect effect: ButtonEffect) -> Bool {
        return ShortcutExecutor.shared.resolve(effect: effect)?.executionMode == .stateful
    }

    func clickCycle(_ cycle: ClickCycle, didCommit remap: ButtonRemap, phase: ClickCyclePhase, button: UInt16, modifiers: CGEventFlags) -> UUID? {
        guard let action = ShortcutExecutor.shared.resolve(effect: remap.effect) else { return nil }
        let result = ShortcutExecutor.shared.execute(action: action, phase: .down, inputModifiers: modifiers)
        recomputeActiveModifierFlags()
        return result.mouseSessionID
    }

    func clickCycle(_ cycle: ClickCycle, didRelease remap: ButtonRemap, button: UInt16, modifiers: CGEventFlags, sessionID: UUID?) {
        guard let action = ShortcutExecutor.shared.resolve(effect: remap.effect) else { return }
        ShortcutExecutor.shared.execute(action: action, phase: .up, mouseSessionID: sessionID, inputModifiers: modifiers)
        recomputeActiveModifierFlags()
    }

    func clickCycle(_ cycle: ClickCycle, isGestureUsedForButton button: UInt16) -> Bool {
        // 拖拽已启动 (位移超过阈值) 或本次按住期间发生过滚动 → 手势视为已使用
        if DragSessionManager.shared.hasStartedDrag {
            return true
        }
        if ScrollCore.shared.hasReceivedScrollInput {
            return true
        }
        return false
    }
}

// MARK: - 测试钩子
extension InputProcessor {
    /// 调整 ClickCycle 延时 (仅测试使用; 生产代码保持默认 0.25/0.26)
    func setClickCycleTestingDelays(hold: TimeInterval = 0.25, expiry: TimeInterval = 0.26) {
        clickCycle.holdDelay = hold
        clickCycle.levelExpiryDelay = expiry
    }
}
