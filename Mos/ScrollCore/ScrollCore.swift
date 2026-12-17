//
//  ScrollCore.swift
//  Mos
//  滚动事件截取与插值计算核心类
//  Created by Caldis on 2017/1/14.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

/// 滚动事件的来源层级与平滑帧的投递方式
enum ScrollRoute {
    /// Annotated Session tap 捕获, 平滑帧 CGEventPostToPid 投递到事件目标进程
    case standard
    /// 应用适配器在 session 层捕获, 平滑帧交给适配器的输出端
    case adapter(ScrollAdapterRoute)
}

class ScrollCore: ScrollActionPort, ScrollModificationPort {

    // 单例
    static let shared = ScrollCore()
    init() { NSLog("Module initialized: ScrollCore") }
    
    // 执行状态
    var isActive = false
    // 热键数据
    var dashScroll = false
    var dashAmplification = 1.0
    private var suppressPosterShiftingSync = false
    var toggleScroll = false {
        didSet {
            guard !suppressPosterShiftingSync else { return }
            activeScrollPoster.updateShifting(enable: toggleScroll)
        }
    }
    var blockSmooth = false
    // 滚动热键的按下状态 (CGEventTap 与 Logi HID++ 合并视图; 直接写 false 时同步清零底层状态)
    private var isSyncingKeyHeld = false
    var dashKeyHeld = false {
        didSet {
            guard !dashKeyHeld, !isSyncingKeyHeld else { return }
            clearCGInputs(for: ScrollUtils.shared.optionsDashKey(application: application))
            hidDashHeldCode = nil
        }
    }
    var toggleKeyHeld = false {
        didSet {
            guard !toggleKeyHeld, !isSyncingKeyHeld else { return }
            clearCGInputs(for: ScrollUtils.shared.optionsToggleKey(application: application))
            hidToggleHeldCode = nil
        }
    }
    var blockKeyHeld = false {
        didSet {
            guard !blockKeyHeld, !isSyncingKeyHeld else { return }
            clearCGInputs(for: ScrollUtils.shared.optionsBlockKey(application: application))
            hidBlockHeldCode = nil
        }
    }
    // Raw CGEventTap held inputs, separated from per-app role resolution so holding a trigger
    // across app boundaries preserves the active hold when returning to a matching app.
    private static let trackedModifierMasks: CGEventFlags = [
        .maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn
    ]
    private var heldCGModifierFlags: CGEventFlags = []
    private var deferredCGModifierFlags: CGEventFlags = []
    private var heldCGKeys: Set<UInt16> = []
    private var heldCGMouseButtons: Set<UInt16> = []
    private var mosDashActionCount = 0
    private var mosToggleActionCount = 0
    private var mosBlockActionCount = 0
    // Test seams for live OS state reads during scroll-time hotkey reconciliation.
    var activeVirtualModifierFlagsProvider: () -> UInt64 = { InputProcessor.shared.activeModifierFlags }
    var keyStateProvider: (UInt16) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) }
    var pressedMouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }
#if DEBUG
    var scrollPosterForTests: ScrollPoster?
    @inline(__always)
    private var activeScrollPoster: ScrollPoster { scrollPosterForTests ?? ScrollPoster.shared }
#else
    @inline(__always)
    private var activeScrollPoster: ScrollPoster { ScrollPoster.shared }
#endif
    // 例外应用数据
    var application: Application?
    var currentApplication: Application? // 用于区分按下热键及抬起时的作用目标
    // 滚动修饰 (按住按钮期间生效)
    private(set) var activeScrollModifications: Set<ScrollModificationKind> = []
    /// 滚动手势相位控制:
    /// 每个滚轮 tick 重启一个固定时长的动画 (zoom 250ms 缓出曲线 / pinch 180ms 线性),
    /// 动画自然完成发 ended; 方向改变取消动画并丢弃反向 tick
    private var scrollGestureActive = false
    /// 当前手势对应的输出类型
    private var scrollGestureKind: ScrollModificationKind?
    /// 60Hz 平滑输出定时器
    private var scrollGestureOutputTimer: Timer?
    /// 当前动画仍未交付的累计值 (输出单位)
    private var gesturePending: Double = 0
    /// 当前动画窗口内已交付值 (每个 tick 重启动画时清零)
    private var gestureDelivered: Double = 0
    /// 当前动画窗口总值 (pending 快照, 每个 tick 重启时更新)
    private var gestureAnimationTotal: Double = 0
    /// 当前动画窗口起点 (每个 tick 重启时更新)
    private var gestureAnimationStartTime: CFTimeInterval = 0
    /// 当前手势累计 delta (用于方向改变判定)
    private var gestureAccumulatedDelta: Double = 0
    /// 动画时长 (zoom 250ms / pinch 180ms)
    var scrollGestureZoomDuration: TimeInterval = 0.25
    var scrollGesturePinchDuration: TimeInterval = 0.18
    /// 平滑输出间隔 (60Hz)
    var scrollGestureOutputInterval: TimeInterval = 1.0 / 60.0
    /// 加速曲线参数 (中等速度档): 把滚动速度(ticks/s)映射为每格像素
    /// 输出灵敏度不依赖鼠标原始 delta 大小
    let scrollGestureAccelerationXMin = 1.0 / 0.16      // 6.25 ticks/s (consecutiveScrollTickIntervalMax)
    let scrollGestureAccelerationXMax = 1.0 / 0.015     // 66.67 ticks/s (AccelerationEnd)
    let scrollGestureAccelerationYMin = 60.0
    let scrollGestureAccelerationYMax = 120.0
    /// 上次手势输入时间戳 (计算 tick 间隔 → 滚动速度)
    private var lastScrollGestureInputTime: CFTimeInterval = 0
    /// 本次按住期间是否发生过滚动输入 (用于单击/手势干涉判定)
    private(set) var hasReceivedScrollInput = false
    private var lastScrollTargetRunningApplication: NSRunningApplication?
    private var optionsObserverInstalled = false
    private var nonModifierHotkeyCacheDirty = true
    private var cachedNonModifierKeyHotkeys: Set<UInt16> = []
    private var cachedNonModifierMouseHotkeys: Set<UInt16> = []
    private var retainsTrackpadIdentity = false
    private lazy var observeScrollOptions: Void = {
        optionsObserverInstalled = true
        Options.shared.observe([.scroll, .application]) { [weak self] _ in
            self?.nonModifierHotkeyCacheDirty = true
            self?.syncTrackpadIdentity()
            self?.reconcileHotkeyStatesAfterOptionsChange()
        }
    }()
    // 拦截层
    var scrollEventInterceptor: Interceptor?
    var hotkeyEventInterceptor: Interceptor?
    var mouseEventInterceptor: Interceptor?
    // 拦截掩码
    let scrollEventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
    let hotkeyEventMask: CGEventMask = {
        let flagsChanged = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let keyDown = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let keyUp = CGEventMask(1 << CGEventType.keyUp.rawValue)
        let otherMouseDown = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
        let otherMouseUp = CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
        return flagsChanged | keyDown | keyUp | otherMouseDown | otherMouseUp
    }()
    let mouseLeftEventMask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
    
    // MARK: - 滚动事件处理
    let scrollEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        _ = refcon
        // Tap 被系统禁用或重启边界时，强制清理 poster 上下文并失效历史异步帧
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            ScrollPoster.shared.stop(.TrackingEnd)
            return Unmanaged.passUnretained(event)
        }
        if type != .scrollWheel {
            return Unmanaged.passUnretained(event)
        }
        // 跳过 Mos 自己合成的平滑事件，避免重复进入平滑管线
        if ScrollUtils.shared.isSyntheticSmoothEvent(event) {
#if DEBUG
            ScrollPoster.shared.recordSkippedSyntheticEvent()
#endif
            return Unmanaged.passUnretained(event)
        }
        // 适配器已在 session 层处理过该事件 (放行的未平滑轴); 未激活适配器时只读取一个布尔值
        if ScrollAdapterCenter.shared.screenStandardScroll(event) {
            return Unmanaged.passUnretained(event)
        }
        return ScrollCore.shared.handleScroll(event, route: .standard)
    }

    /// 鼠标滚轮的翻转与平滑决策。返回 nil 表示原始事件已被平滑管线接管
    func handleScroll(_ event: CGEvent, route: ScrollRoute) -> Unmanaged<CGEvent>? {
        if ScrollMonitorTrace.isRecording {
            ScrollMonitorTrace.shared.recordCapture(event, route: route)
        }
        // 跳过 Mos 合成的其它滚动事件 (如双指滑动投递的滚轮事件), 不进修饰/平滑管线
        if event.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
            return Unmanaged.passUnretained(event)
        }
        // 滚动修饰 (返回 true = 事件已消费, 不再进入平滑管线)
        if applyActiveScrollModifications(to: event) {
            return nil
        }
        // 滚动事件
        let scrollEvent = ScrollEvent(with: event)
        let hasVerticalDelta = scrollEvent.Y.valid && scrollEvent.Y.usableValue != 0.0
        let hasHorizontalDelta = scrollEvent.X.valid && scrollEvent.X.usableValue != 0.0
        if hasVerticalDelta || hasHorizontalDelta {
            // 只有真实滚动才会取消 tap replay, 同时触发丢失 mouseUp 的轻量兜底释放。
            InputProcessor.shared.markMosScrollActionSessionsUsedForScroll()
            InputProcessor.shared.releaseMosScrollMouseSessionsIfPhysicalButtonsAreUp()
        }
        // 不处理触控板
        // 无法区分黑苹果, 因为黑苹果的触控板驱动直接模拟鼠标输入
        // 无法区分 Magic Mouse, 因为其滚动特征与内置的 Trackpad 一致
        if scrollEvent.isTrackpad() {
            return Unmanaged.passUnretained(event)
        }
        // 当事件来自远程桌面，且其发送的事件 isContinuous=1.0，此时跳过本地平滑
        if ScrollUtils.shared.isRemoteSmoothedEvent(event) {
            return Unmanaged.passUnretained(event)
        }
        // 当鼠标输入, 根据需要执行翻转方向/平滑滚动
        // 获取事件目标: session 层事件的目标 pid 为前台应用, 适配器路由直接使用适配器给出的应用
        let targetRunningApplication: NSRunningApplication?
        let adapterSink: ScrollOutputSink?
        switch route {
        case .standard:
            targetRunningApplication = ScrollUtils.shared.getRunningApplication(from: event)
            adapterSink = nil
        case .adapter(let adapterRoute):
            targetRunningApplication = adapterRoute.application
            adapterSink = adapterRoute.sink
        }
        // 获取列表中应用程序的列外设置信息
        let previousApplication = application
        lastScrollTargetRunningApplication = targetRunningApplication
        application = ScrollUtils.shared.getTargetApplication(from: targetRunningApplication)
        let targetAppChanged = application != previousApplication
        reconcileHotkeyStatesForScroll(
            event: event,
            application: application,
            syncPosterShifting: !targetAppChanged
        )
        // 平滑/翻转
        var enableSmooth = false,
            enableSmoothVertical = false,
            enableSmoothHorizontal = false,
            enableReverseVertical = false,
            enableReverseHorizontal = false
        var step = Options.shared.scroll.step,
            speed = Options.shared.scroll.speed,
            duration = Options.shared.scroll.durationTransition
        if let targetApplication = application {
            if targetApplication.appliesScroll(allowlistEnabled: Options.shared.application.allowlist) {
                enableSmooth = targetApplication.isSmooth(blockSmooth)
                enableSmoothVertical = targetApplication.isSmoothVertical(blockSmooth)
                enableSmoothHorizontal = targetApplication.isSmoothHorizontal(blockSmooth)
                enableReverseVertical = targetApplication.isReverseVertical()
                enableReverseHorizontal = targetApplication.isReverseHorizontal()
                step = targetApplication.getStep()
                speed = targetApplication.getSpeed()
                duration = targetApplication.getDuration()
            }
        } else if !Options.shared.application.allowlist {
            enableSmooth = Options.shared.scroll.smooth && !blockSmooth
            enableSmoothVertical = enableSmooth && Options.shared.scroll.smoothVertical
            enableSmoothHorizontal = enableSmooth && Options.shared.scroll.smoothHorizontal
            let allowReverse = Options.shared.scroll.reverse
            enableReverseVertical = allowReverse && Options.shared.scroll.reverseVertical
            enableReverseHorizontal = allowReverse && Options.shared.scroll.reverseHorizontal
        }
        // Launchpad 激活则强制屏蔽平滑
        if ScrollUtils.shared.getLaunchpadActivity(withRunningApplication: targetRunningApplication) {
            enableSmooth = false
            enableSmoothVertical = false
            enableSmoothHorizontal = false
        }
        let willShiftVerticalToHorizontal = toggleScroll && hasVerticalDelta && !hasHorizontalDelta
        let verticalReversePreference = willShiftVerticalToHorizontal ? enableReverseHorizontal : enableReverseVertical
        let reversedVertical = hasVerticalDelta && verticalReversePreference
        let reversedHorizontal = hasHorizontalDelta && enableReverseHorizontal
        if reversedVertical {
            ScrollEvent.reverseY(scrollEvent)
        }
        if reversedHorizontal {
            ScrollEvent.reverseX(scrollEvent)
        }

        let verticalPreference = willShiftVerticalToHorizontal ? enableSmoothHorizontal : enableSmoothVertical
        var shouldSmoothVertical = hasVerticalDelta && verticalPreference
        var shouldSmoothHorizontal = hasHorizontalDelta && enableSmoothHorizontal

        if !enableSmooth {
            shouldSmoothVertical = false
            shouldSmoothHorizontal = false
        }

        var smoothedY = 0.0
        var smoothedX = 0.0

        if shouldSmoothVertical {
            if scrollEvent.Y.usableValue.magnitude < step {
                ScrollEvent.normalizeY(scrollEvent, step)
            }
            smoothedY = scrollEvent.Y.usableValue
        }
        if shouldSmoothHorizontal {
            if scrollEvent.X.usableValue.magnitude < step {
                ScrollEvent.normalizeX(scrollEvent, step)
            }
            smoothedX = scrollEvent.X.usableValue
        }

        let needVerticalPassthrough = hasVerticalDelta && !shouldSmoothVertical
        let needHorizontalPassthrough = hasHorizontalDelta && !shouldSmoothHorizontal
        let needsPassthrough = needVerticalPassthrough || needHorizontalPassthrough
        let shouldSmoothAny = (smoothedY != 0.0) || (smoothedX != 0.0)

        if shouldSmoothAny {
            if targetAppChanged {
                activeScrollPoster.updateShifting(enable: toggleScroll)
            }
            activeScrollPoster.update(
                event: event,
                duration: duration,
                y: smoothedY,
                x: smoothedX,
                speed: speed,
                amplification: dashAmplification,
                route: adapterSink.map { .adapter($0) } ?? .process,
                targetPID: targetRunningApplication?.processIdentifier
            ).tryStart()
        }

        if needsPassthrough {
            if shouldSmoothVertical {
                ScrollEvent.clearY(scrollEvent)
            }
            if shouldSmoothHorizontal {
                ScrollEvent.clearX(scrollEvent)
            }
            if let sink = adapterSink {
                sink.preparePassthrough(event, reversedY: reversedVertical, reversedX: reversedHorizontal,
                                        clearedY: shouldSmoothVertical, clearedX: shouldSmoothHorizontal)
            }
            return Unmanaged.passUnretained(event)
        }

        if shouldSmoothAny && activeScrollPoster.isAvailable {
            return nil
        }
        if let sink = adapterSink {
            sink.preparePassthrough(event, reversedY: reversedVertical, reversedX: reversedHorizontal,
                                    clearedY: false, clearedX: false)
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - 滚动修饰

    func setScrollModification(_ kind: ScrollModificationKind, active: Bool) {
        assertMainThread()
        if active {
            activeScrollModifications.insert(kind)
        } else {
            activeScrollModifications.remove(kind)
            if activeScrollModifications.isEmpty {
                hasReceivedScrollInput = false
            }
            // 手势进行中若对应修饰被关闭 (松手), 立即结束手势
            if scrollGestureActive, scrollGestureKind == kind {
                finishScrollGesture()
            }
        }
    }

    /// 在滚动事件进入平滑管线前应用按钮滚动修饰 (直接改 CGEvent 轴数据与 flags)
    /// 返回 true 表示事件已被消费 (如四指捏合), 调用方应直接返回 nil
    @discardableResult
    func applyActiveScrollModifications(to event: CGEvent) -> Bool {
        guard !activeScrollModifications.isEmpty else { return false }
        // Mos 自身合成的滚动事件 (如双指滑动) 不应用滚动修饰
        if event.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
            return false
        }
        hasReceivedScrollInput = true

        if activeScrollModifications.contains(.fourFingerPinch) {
            handleFourFingerPinch(on: event)
            return true
        }
        if activeScrollModifications.contains(.zoom) {
            handleZoom(on: event)
            return true
        }

        return false
    }

    /// 四指捏合: 滚轮 delta 转为 dockSwipe pinch (显示桌面 / 启动台)
    private func handleFourFingerPinch(on event: CGEvent) {
        let dx = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        // 方向反转: 原生为 -(dx + dy)/600, 按用户要求反向 → +(dx + dy)/600
        handleScrollGestureInput(kind: .fourFingerPinch, orientedDelta: dx + dy, divisor: 600.0)
    }

    /// 双指捏合缩放: 滚轮 delta 转为 magnification 事件
    private func handleZoom(on event: CGEvent) {
        let dx = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        // 方向反转: 原生为 (dx + dy)/800, 按用户要求反向 → -(dx + dy)/800
        let orientedDelta = -(dx + dy)

        var firstFrameExtra = 0.0
        var firstFramePhase = GestureScrollPhase.began
        // Chromium 预热: 首帧先发小 began (应用忽略), changed 帧再叠加 380/800 或 250/800
        if !scrollGestureActive, orientedDelta != 0, isChromiumBrowserUnderPointer(event: event) {
            firstFrameExtra = orientedDelta > 0 ? 380.0 / 800.0 : -250.0 / 800.0
            firstFramePhase = .changed
        }
        handleScrollGestureInput(kind: .zoom, orientedDelta: orientedDelta, divisor: 800.0, firstFrameExtra: firstFrameExtra, firstFramePhase: firstFramePhase)
    }

    /// 加速曲线: 按滚动速度(tick/s)返回本格应输出的像素数
    /// 曲线为 BezierCappedAccelerationCurve (curvature 0.25) 的线性近似,
    /// x∈[6.25, 66.67] ticks/s, y∈[60, 120] px, 输出与鼠标原始 delta 大小无关
    private func scrollGesturePixelsPerTick(for rawDelta: Double) -> Double {
        guard rawDelta != 0 else { return 0 }

        let now = CFAbsoluteTimeGetCurrent()
        let interval: CFTimeInterval
        if scrollGestureActive && lastScrollGestureInputTime > 0 {
            interval = min(max(now - lastScrollGestureInputTime, 0.001), 0.16)
        } else {
            interval = 0.16
        }
        lastScrollGestureInputTime = now

        let speed = 1.0 / interval
        let clamped = min(max(speed, scrollGestureAccelerationXMin), scrollGestureAccelerationXMax)
        let progress = (clamped - scrollGestureAccelerationXMin) / (scrollGestureAccelerationXMax - scrollGestureAccelerationXMin)
        let pixels = scrollGestureAccelerationYMin + (scrollGestureAccelerationYMax - scrollGestureAccelerationYMin) * progress

        return rawDelta > 0 ? pixels : -pixels
    }

    /// Chromium 系浏览器 (Chrome/Chromium/Arc/Opera/Edge/Vivaldi/Brave) 对缩放 delta 不敏感
    private func isChromiumBrowserUnderPointer(event: CGEvent) -> Bool {
        guard let bundleID = ScrollUtils.shared.getRunningApplication(from: event)?.bundleIdentifier else {
            return false
        }
        let chromiumBundlePrefixes = [
            "com.google.Chrome",
            "org.chromium.Chromium",
            "company.thebrowser.Browser",
            "com.operasoftware.Opera",
            "com.microsoft.edgemac",
            "com.vivaldi.Vivaldi",
            "com.brave.Browser",
        ]
        return chromiumBundlePrefixes.contains { bundleID.hasPrefix($0) }
    }

    // MARK: - 滚动手势相位管理

    /// 处理一次手势输入:
    /// 每个 tick 经加速曲线算出像素并追加到动画; 方向改变取消动画并丢弃反向 tick
    private func handleScrollGestureInput(
        kind: ScrollModificationKind,
        orientedDelta: Double,
        divisor: Double,
        firstFrameExtra: Double = 0,
        firstFramePhase: GestureScrollPhase = .began
    ) {
        let inputDelta = scrollGesturePixelsPerTick(for: orientedDelta) / divisor
        guard inputDelta != 0 else { return }

        // 方向改变 → 取消当前动画 (发 ended), 丢弃反向 tick (需用户再次滚动)
        if scrollGestureActive,
           signOf(inputDelta) != 0,
           signOf(gestureAccumulatedDelta) != 0,
           signOf(inputDelta) != signOf(gestureAccumulatedDelta) {
            finishScrollGesture(postEnded: true)
            return
        }

        let isBeginning = !scrollGestureActive
        if isBeginning {
            scrollGestureActive = true
            scrollGestureKind = kind
            gestureAccumulatedDelta = 0
            gesturePending = 0
            gestureDelivered = 0
        }

        // 每个 tick 重启动画, total = 未交付 + 新 tick
        gesturePending += inputDelta
        gestureAccumulatedDelta += inputDelta
        gestureAnimationTotal = gesturePending
        gestureDelivered = 0
        gestureAnimationStartTime = CFAbsoluteTimeGetCurrent()

        startOutputTimer()

        // 首帧同步输出 (首帧 = 一个刷新周期, 相位 began)
        if isBeginning {
            outputFirstFrame(kind: kind, phase: firstFramePhase, extraDelta: firstFrameExtra)
        }
    }

    private func startOutputTimer() {
        scrollGestureOutputTimer?.invalidate()
        let timer = Timer(timeInterval: scrollGestureOutputInterval, repeats: true) { [weak self] _ in
            self?.outputTimerTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        scrollGestureOutputTimer = timer
    }

    private func outputTimerTick() {
        guard scrollGestureActive, let kind = scrollGestureKind else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let duration = gestureAnimationDuration(for: kind)
        let progress = min(max((now - gestureAnimationStartTime) / duration, 0), 1)
        let target = gestureAnimationCurve(kind, progress) * gestureAnimationTotal
        let frame = target - gestureDelivered
        gestureDelivered = target
        gesturePending -= frame

        let isLast = progress >= 1
        if frame != 0 {
            postGestureFrame(kind: kind, delta: frame, phase: isLast ? .ended : .changed)
        }
        if isLast {
            if frame == 0 {
                // 动画结束帧必然发 end 事件
                switch kind {
                case .fourFingerPinch:
                    TouchSimulator.postDockSwipe(delta: 0, axis: .pinch, phase: .ended, inverted: true)
                case .zoom:
                    TouchSimulator.postMagnification(magnification: 0, phase: .ended)
                }
            }
            resetScrollGesture()
        }
    }

    /// 首帧同步输出: 按一个刷新周期 (1/60s) 的曲线进度输出;
    /// Chromium 预热时先发 began (首帧值, 应用忽略), 再发 changed (首帧值 + 预热量)
    private func outputFirstFrame(kind: ScrollModificationKind, phase: GestureScrollPhase, extraDelta: Double) {
        let duration = gestureAnimationDuration(for: kind)
        let progress = min((1.0 / 60.0) / duration, 1)
        let target = gestureAnimationCurve(kind, progress) * gestureAnimationTotal
        let frame = target - gestureDelivered
        gestureDelivered = target
        gesturePending -= frame
        if extraDelta != 0 {
            postGestureFrame(kind: kind, delta: frame, phase: .began)
            postGestureFrame(kind: kind, delta: frame + extraDelta, phase: .changed)
        } else {
            postGestureFrame(kind: kind, delta: frame, phase: phase)
        }
    }

    private func postGestureFrame(kind: ScrollModificationKind, delta: Double, phase: GestureScrollPhase) {
        guard delta != 0 else { return }
        switch kind {
        case .fourFingerPinch:
            let dockPhase = DockSwipePhase(rawValue: phase.rawValue) ?? .changed
            TouchSimulator.postDockSwipe(delta: delta, axis: .pinch, phase: dockPhase, inverted: true)
        case .zoom:
            TouchSimulator.postMagnification(magnification: delta, phase: phase)
        }
    }

    /// 动画时长: zoom 250ms / pinch 180ms
    private func gestureAnimationDuration(for kind: ScrollModificationKind) -> TimeInterval {
        switch kind {
        case .zoom: return scrollGestureZoomDuration
        case .fourFingerPinch: return scrollGesturePinchDuration
        }
    }

    /// 动画曲线 (归一化进度 x ∈ [0,1] → 已交付比例):
    /// - zoom: 贝塞尔 [(0,0),(0,0),(0.5,1),(1,1)], 参数 t 满足 x=1.5t²-0.5t³, y=3t²-2t³
    /// - pinch: 线性 y=x
    private func gestureAnimationCurve(_ kind: ScrollModificationKind, _ progress: Double) -> Double {
        switch kind {
        case .zoom: return zoomTouchDriverCurveY(atX: progress)
        case .fourFingerPinch: return progress
        }
    }

    /// 缓出曲线: Newton 求 x(t)=1.5t²-0.5t³ 的参数 t, 返回 y=3t²-2t³
    private func zoomTouchDriverCurveY(atX x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        var t = x
        for _ in 0..<5 {
            let f = 1.5 * t * t - 0.5 * t * t * t - x
            let fp = 3.0 * t - 1.5 * t * t
            guard fp > 0.0001 else { break }
            t -= f / fp
        }
        return 3.0 * t * t - 2.0 * t * t * t
    }

    /// 结束手势: 发 ended(0) (取消/松手) 并复位
    private func finishScrollGesture(postEnded: Bool = true) {
        scrollGestureOutputTimer?.invalidate()
        scrollGestureOutputTimer = nil
        guard scrollGestureActive, let kind = scrollGestureKind else { return }
        if postEnded {
            switch kind {
            case .fourFingerPinch:
                TouchSimulator.postDockSwipe(delta: 0, axis: .pinch, phase: .ended, inverted: true)
            case .zoom:
                TouchSimulator.postMagnification(magnification: 0, phase: .ended)
            }
        }
        resetScrollGesture()
    }

    private func resetScrollGesture() {
        scrollGestureOutputTimer?.invalidate()
        scrollGestureOutputTimer = nil
        scrollGestureActive = false
        scrollGestureKind = nil
        gestureAccumulatedDelta = 0
        gesturePending = 0
        gestureDelivered = 0
        gestureAnimationTotal = 0
        gestureAnimationStartTime = 0
    }

    /// 测试清理: 取消未决定时器且不投递事件
    func cancelScrollGestureForTesting() {
        resetScrollGesture()
    }

    private func signOf(_ value: Double) -> Int {
        if value > 0 { return 1 }
        if value < 0 { return -1 }
        return 0
    }

    private func syncTrackpadIdentity() {
        guard #available(macOS 15.0, *) else { return }
        let options = Options.shared
        let applications = options.application.applications
        let shouldRetain = isActive && (
            (options.scroll.smooth && options.scroll.smoothSimTrackpad)
            || (0..<applications.count).contains { index in
                guard let app = applications.get(by: index), app.scrollMode == .custom else { return false }
                return app.scroll.smooth && app.scroll.smoothSimTrackpad
            }
        )
        guard shouldRetain != retainsTrackpadIdentity else { return }
        retainsTrackpadIdentity = shouldRetain
        let identity = VirtualTrackpadIdentity.shared
        if shouldRetain {
            identity.retain()
        } else {
            ScrollPoster.shared.endTrackpadSenderSession()
            ScrollDispatchContext.shared.afterPendingAdapterOutput { identity.release() }
        }
    }

    // MARK: - HID++ 滚动热键处理

    /// 跟踪当前由哪个 HID++ 按键码激活了热键状态
    /// key-up 时按 code 清除, 不依赖当前 app 的热键配置, 避免跨应用释放时状态卡死
    private var hidDashHeldCode: UInt16?
    private var hidToggleHeldCode: UInt16?
    private var hidBlockHeldCode: UInt16?

    func handleMosScrollAction(role: ScrollRole, isDown: Bool) {
        assertMainThread()
        switch role {
        case .dash:
            mosDashActionCount = updatedActionCount(mosDashActionCount, isDown: isDown)
            refreshDashState()
        case .toggle:
            mosToggleActionCount = updatedActionCount(mosToggleActionCount, isDown: isDown)
            refreshToggleState()
        case .block:
            mosBlockActionCount = updatedActionCount(mosBlockActionCount, isDown: isDown)
            refreshBlockState()
        }
    }

    private func updatedActionCount(_ count: Int, isDown: Bool) -> Int {
        if isDown {
            return count + 1
        }
        return max(0, count - 1)
    }

    private func effectiveCGModifierFlags() -> CGEventFlags {
        CGEventFlags(rawValue: heldCGModifierFlags.rawValue & ~deferredCGModifierFlags.rawValue)
    }

    private func isCGHotkeyActive(_ hotkey: ScrollHotkey?, modifiers: CGEventFlags) -> Bool {
        guard let hotkey = hotkey else { return false }
        if hotkey.isModifierKey {
            return modifiers.contains(hotkey.modifierMask)
        }
        switch hotkey.type {
        case .keyboard:
            return heldCGKeys.contains(hotkey.code)
        case .mouse:
            return heldCGMouseButtons.contains(hotkey.code)
        }
    }

    private func refreshDashState(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        let app = useExplicitTarget ? targetApplication : application
        let cgActive = isCGHotkeyActive(
            ScrollUtils.shared.optionsDashKey(application: app),
            modifiers: effectiveCGModifierFlags()
        )
        let newHeld = cgActive || hidDashHeldCode != nil
        if dashKeyHeld != newHeld {
            isSyncingKeyHeld = true
            dashKeyHeld = newHeld
            isSyncingKeyHeld = false
        }
        let newDash = newHeld || mosDashActionCount > 0
        if dashScroll != newDash {
            dashScroll = newDash
        }
        let newAmp = newDash ? 5.0 : 1.0
        if dashAmplification != newAmp {
            dashAmplification = newAmp
        }
    }

    private func refreshToggleState(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        let app = useExplicitTarget ? targetApplication : application
        let cgActive = isCGHotkeyActive(
            ScrollUtils.shared.optionsToggleKey(application: app),
            modifiers: effectiveCGModifierFlags()
        )
        let newHeld = cgActive || hidToggleHeldCode != nil
        if toggleKeyHeld != newHeld {
            isSyncingKeyHeld = true
            toggleKeyHeld = newHeld
            isSyncingKeyHeld = false
        }
        let newToggle = newHeld || mosToggleActionCount > 0
        if toggleScroll != newToggle {
            toggleScroll = newToggle
        }
    }

    private func refreshBlockState(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        let app = useExplicitTarget ? targetApplication : application
        let cgActive = isCGHotkeyActive(
            ScrollUtils.shared.optionsBlockKey(application: app),
            modifiers: effectiveCGModifierFlags()
        )
        let newHeld = cgActive || hidBlockHeldCode != nil
        if blockKeyHeld != newHeld {
            isSyncingKeyHeld = true
            blockKeyHeld = newHeld
            isSyncingKeyHeld = false
        }
        let newBlock = newHeld || mosBlockActionCount > 0
        if blockSmooth != newBlock {
            blockSmooth = newBlock
        }
    }

    private func refreshHotkeyStates(for targetApplication: Application? = nil, useExplicitTarget: Bool = false) {
        refreshDashState(for: targetApplication, useExplicitTarget: useExplicitTarget)
        refreshToggleState(for: targetApplication, useExplicitTarget: useExplicitTarget)
        refreshBlockState(for: targetApplication, useExplicitTarget: useExplicitTarget)
    }

    /// Reconciles CGEventTap hotkey states against the scroll event's live modifier flags and
    /// active non-modifier/mouse holds so dropped or malformed releases cannot latch scroll modes.
    func reconcileHotkeyStatesForScroll(
        event: CGEvent,
        application targetApplication: Application?,
        syncPosterShifting: Bool = true
    ) {
        let rawScrollModifiers = event.flags.intersection(Self.trackedModifierMasks)
        // Clear any deferred modifier once the scroll event flags no longer contain it.
        deferredCGModifierFlags.formIntersection(rawScrollModifiers)

        // Strip modifier bits that only exist due to Mos's own virtual modifier bindings.
        // We compare against heldCGModifierFlags (which skips MosEventMarker.syntheticCustom)
        // instead of CGEventSource.flagsState(.hidSystemState), because ShortcutExecutor.executeCustom
        // posts synthetic flagsChanged via .hidSystemState to .cghidEventTap.
        let activeVirtualModifiers = activeVirtualModifierFlagsProvider()
        let effectiveScrollModifiers: CGEventFlags
        if activeVirtualModifiers != 0 {
            let virtualOnly = activeVirtualModifiers & ~heldCGModifierFlags.rawValue
            effectiveScrollModifiers = CGEventFlags(rawValue: rawScrollModifiers.rawValue & ~virtualOnly)
        } else {
            effectiveScrollModifiers = rawScrollModifiers
        }

        heldCGModifierFlags = CGEventFlags(
            rawValue: effectiveScrollModifiers.rawValue & ~deferredCGModifierFlags.rawValue
        )

        // Live OS release fallback only runs when non-modifier keys or CG mouse buttons are tracked,
        // keeping default modifier hotkeys at zero extra syscalls. Like InputProcessor's CG mouse
        // fallback, this favors immediate lost-release recovery over a millisecond-scale queue race.
        if !heldCGKeys.isEmpty {
            var releasedKeys: [UInt16] = []
            for code in heldCGKeys where !keyStateProvider(code) {
                releasedKeys.append(code)
            }
            for code in releasedKeys {
                heldCGKeys.remove(code)
            }
        }
        if !heldCGMouseButtons.isEmpty {
            let pressedMask = pressedMouseButtonsProvider()
            var releasedButtons: [UInt16] = []
            for button in heldCGMouseButtons where !isCGMouseButtonPressed(button, in: pressedMask) {
                releasedButtons.append(button)
            }
            for button in releasedButtons {
                heldCGMouseButtons.remove(button)
            }
        }

        let previousSuppress = suppressPosterShiftingSync
        if !syncPosterShifting {
            suppressPosterShiftingSync = true
        }
        defer { suppressPosterShiftingSync = previousSuppress }
        refreshHotkeyStates(for: targetApplication, useExplicitTarget: true)
    }

    private func isCGMouseButtonPressed(_ buttonNumber: UInt16, in pressedMask: Int) -> Bool {
        let button = Int(buttonNumber)
        guard button >= 0, button < Int.bitWidth else { return true }
        return (pressedMask & (1 << button)) != 0
    }

    private func clearCGInputs(for hotkey: ScrollHotkey?) {
        guard let hotkey = hotkey else { return }
        if hotkey.isModifierKey {
            heldCGModifierFlags.remove(hotkey.modifierMask)
            deferredCGModifierFlags.remove(hotkey.modifierMask)
        } else if hotkey.type == .keyboard {
            heldCGKeys.remove(hotkey.code)
        } else if hotkey.type == .mouse {
            heldCGMouseButtons.remove(hotkey.code)
        }
    }

    func clearCGHotkeyStates() {
        let hadAny = !heldCGModifierFlags.isEmpty
            || !deferredCGModifierFlags.isEmpty
            || !heldCGKeys.isEmpty
            || !heldCGMouseButtons.isEmpty
        heldCGModifierFlags = []
        deferredCGModifierFlags = []
        heldCGKeys.removeAll(keepingCapacity: true)
        heldCGMouseButtons.removeAll(keepingCapacity: true)
        if hadAny {
            refreshHotkeyStates()
        }
    }

    func installOptionsObserverIfNeeded() {
        _ = observeScrollOptions
    }

    func reconcileHotkeyStatesAfterOptionsChange() {
        refreshCachedTargetApplication()
        refreshHotkeyStates()
    }

    private func refreshCachedTargetApplication() {
        if let runningApp = lastScrollTargetRunningApplication {
            application = ScrollUtils.shared.getTargetApplication(from: runningApp)
            return
        }
        if let existing = application {
            application = Options.shared.application.applications.get(by: existing.path)
        }
    }

    private func rebuildNonModifierHotkeyCache() {
        cachedNonModifierKeyHotkeys.removeAll(keepingCapacity: true)
        cachedNonModifierMouseHotkeys.removeAll(keepingCapacity: true)
        let record: (ScrollHotkey?) -> Void = { hotkey in
            guard let hotkey = hotkey, !hotkey.isModifierKey else { return }
            switch hotkey.type {
            case .keyboard:
                self.cachedNonModifierKeyHotkeys.insert(hotkey.code)
            case .mouse:
                self.cachedNonModifierMouseHotkeys.insert(hotkey.code)
            }
        }
        let global = Options.shared.scroll
        record(global.dash)
        record(global.toggle)
        record(global.block)
        let apps = Options.shared.application.applications
        for index in 0..<apps.count {
            guard let app = apps.get(by: index), app.scrollMode == .custom else { continue }
            let appScroll = app.scroll
            record(appScroll.dash)
            record(appScroll.toggle)
            record(appScroll.block)
        }
        nonModifierHotkeyCacheDirty = false
    }

    private func hasConfiguredNonModifierHotkey(type: EventType, code: UInt16) -> Bool {
        // When Options observer is active (production after enable()), use O(1) cached sets so
        // normal typing keyDown events never scan exception lists.
        if optionsObserverInstalled {
            if nonModifierHotkeyCacheDirty {
                rebuildNonModifierHotkeyCache()
            }
            let cachedMatch = (type == .keyboard)
                ? cachedNonModifierKeyHotkeys.contains(code)
                : cachedNonModifierMouseHotkeys.contains(code)
            if cachedMatch { return true }
            if let currentApp = application, currentApp.scrollMode == .custom {
                let s = currentApp.scroll
                let match: (ScrollHotkey?) -> Bool = { h in
                    guard let h = h, !h.isModifierKey else { return false }
                    return h.type == type && h.code == code
                }
                return match(s.dash) || match(s.toggle) || match(s.block)
            }
            return false
        }

        let matches: (ScrollHotkey?) -> Bool = { hotkey in
            guard let hotkey = hotkey, !hotkey.isModifierKey else { return false }
            return hotkey.type == type && hotkey.code == code
        }
        let global = Options.shared.scroll
        if matches(global.dash) || matches(global.toggle) || matches(global.block) {
            return true
        }
        if let currentApp = application, currentApp.scrollMode == .custom {
            let appScroll = currentApp.scroll
            if matches(appScroll.dash) || matches(appScroll.toggle) || matches(appScroll.block) {
                return true
            }
        }
        let apps = Options.shared.application.applications
        for index in 0..<apps.count {
            guard let app = apps.get(by: index), app.scrollMode == .custom else { continue }
            let appScroll = app.scroll
            if matches(appScroll.dash) || matches(appScroll.toggle) || matches(appScroll.block) {
                return true
            }
        }
        return false
    }

    /// 处理来自 Logitech HID++ 的按键事件, 匹配 dash/toggle/block 滚动热键
    @discardableResult
    func handleScrollHotkey(code: UInt16, isDown: Bool) -> Bool {
        assertMainThread()
        // Key-up: 按跟踪的 code 清除状态 (不依赖当前 app 配置, 防止焦点切换导致状态卡死)
        if !isDown {
            var matched = false
            if hidDashHeldCode == code {
                hidDashHeldCode = nil
                refreshDashState()
                matched = true
            }
            if hidToggleHeldCode == code {
                hidToggleHeldCode = nil
                refreshToggleState()
                matched = true
            }
            if hidBlockHeldCode == code {
                hidBlockHeldCode = nil
                refreshBlockState()
                matched = true
            }
            return matched
        }

        // Key-down: 刷新前台应用上下文 (HID++ 事件不经过滚动事件路径, application 可能陈旧)
        let frontmost = NSWorkspace.shared.frontmostApplication
        lastScrollTargetRunningApplication = frontmost
        application = ScrollUtils.shared.getTargetApplication(from: frontmost)

        let dashHotkey = ScrollUtils.shared.optionsDashKey(application: application)
        let toggleHotkey = ScrollUtils.shared.optionsToggleKey(application: application)
        let blockHotkey = ScrollUtils.shared.optionsBlockKey(application: application)

        var matched = false

        if let h = dashHotkey, h.type == .mouse, h.code == code {
            hidDashHeldCode = code
            refreshDashState()
            matched = true
        }
        if let h = toggleHotkey, h.type == .mouse, h.code == code {
            hidToggleHeldCode = code
            refreshToggleState()
            matched = true
        }
        if let h = blockHotkey, h.type == .mouse, h.code == code {
            hidBlockHeldCode = code
            refreshBlockState()
            matched = true
        }

        return matched
    }

    // MARK: - 热键事件处理 (CGEventTap)
    let hotkeyEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        _ = proxy
        _ = refcon
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            ScrollCore.shared.clearCGHotkeyStates()
            return nil
        }
        // 跳过 Mos 合成事件, 避免 executeCustom 的 flagsChanged 误触发 dash/toggle/block
        if event.getIntegerValueField(.eventSourceUserData) == MosEventMarker.syntheticCustom {
            return nil  // listenOnly tap 返回值无影响
        }
        return ScrollCore.shared.handleHotkeyCGEvent(type: type, event: event)
    }

    func handleHotkeyCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.keyCode
        let mouseButton = UInt16(event.getIntegerValueField(.mouseEventButtonNumber))

        let isKeyDown = (type == .keyDown || type == .otherMouseDown)
        let isFlagsChanged = (type == .flagsChanged)
        let modifierKeyMask = isFlagsChanged ? KeyCode.getKeyMask(keyCode) : []
        let isModifierPress = isFlagsChanged && !modifierKeyMask.isEmpty && event.flags.contains(modifierKeyMask)

        // 1. Always process releases first regardless of current app config or button-binding deferral.
        var changed = false
        if isFlagsChanged {
            let clearedHeld = heldCGModifierFlags.subtracting(event.flags)
            if !clearedHeld.isEmpty {
                heldCGModifierFlags.subtract(clearedHeld)
                changed = true
            }
            let clearedDeferred = deferredCGModifierFlags.subtracting(event.flags)
            if !clearedDeferred.isEmpty {
                deferredCGModifierFlags.subtract(clearedDeferred)
                changed = true
            }
        } else if type == .keyUp {
            if heldCGKeys.remove(keyCode) != nil {
                changed = true
            }
            let releasedModifierMask = KeyCode.getKeyMask(keyCode)
            if !releasedModifierMask.isEmpty && !event.flags.contains(releasedModifierMask) {
                if heldCGModifierFlags.remove(releasedModifierMask) != nil {
                    changed = true
                }
                if deferredCGModifierFlags.remove(releasedModifierMask) != nil {
                    changed = true
                }
            }
        } else if type == .otherMouseUp {
            if heldCGMouseButtons.remove(mouseButton) != nil {
                changed = true
            }
        }

        // 2. Handle press events.
        if isKeyDown || isModifierPress {
            if shouldDeferToMosScrollButtonBinding(event) {
                if isModifierPress {
                    deferredCGModifierFlags.insert(modifierKeyMask)
                    if heldCGModifierFlags.remove(modifierKeyMask) != nil {
                        changed = true
                    }
                }
                if changed { refreshHotkeyStates() }
                return nil
            }

            if isModifierPress {
                if !heldCGModifierFlags.contains(modifierKeyMask) {
                    heldCGModifierFlags.insert(modifierKeyMask)
                    changed = true
                }
            } else if type == .keyDown,
                      !KeyCode.modifierKeys.contains(keyCode),
                      event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if hasConfiguredNonModifierHotkey(type: .keyboard, code: keyCode),
                   heldCGKeys.insert(keyCode).inserted {
                    changed = true
                }
            } else if type == .otherMouseDown {
                if hasConfiguredNonModifierHotkey(type: .mouse, code: mouseButton),
                   heldCGMouseButtons.insert(mouseButton).inserted {
                    changed = true
                }
            }
        }

        if changed {
            refreshHotkeyStates()
        }
        return nil
    }

    private func shouldDeferToMosScrollButtonBinding(_ event: CGEvent) -> Bool {
        guard ButtonUtils.shared.hasMosScrollBindingsInActivePolicy() else {
            return false
        }
        let inputEvent = InputEvent(fromCGEvent: event)
        guard let winner = ButtonUtils.shared.resolveWinningBinding(for: inputEvent) else {
            return false
        }
        return ShortcutExecutor.isMosScrollActionIdentifier(winner.systemShortcutName)
    }
    
    // MARK: - 鼠标事件处理
    let mouseLeftEventCallBack: CGEventTapCallBack = { (proxy, type, event, refcon) in
        // 如果点击左键则停止滚动
        ScrollPoster.shared.stop()
        return nil
    }
    
    // MARK: - 事件运行管理
    // 启动
    func enable() {
        // Guard
        if isActive { return }
        isActive = true
        // 启动事件拦截层
        do {
            scrollEventInterceptor = try Interceptor(
                event: scrollEventMask,
                handleBy: scrollEventCallBack,
                listenOn: .cgAnnotatedSessionEventTap,
                placeAt: .tailAppendEventTap,
                for: .defaultTap
            )
            scrollEventInterceptor?.onRestart = {
                ScrollPoster.shared.stop(.TrackingEnd)
            }
            hotkeyEventInterceptor = try Interceptor(
                event: hotkeyEventMask,
                handleBy: hotkeyEventCallBack,
                listenOn: .cgAnnotatedSessionEventTap,
                placeAt: .tailAppendEventTap,
                for: .listenOnly
            )
            hotkeyEventInterceptor?.onRestart = {
                ScrollCore.shared.clearCGHotkeyStates()
            }
            mouseEventInterceptor = try Interceptor(
                event: mouseLeftEventMask,
                handleBy: mouseLeftEventCallBack,
                listenOn: .cgAnnotatedSessionEventTap,
                placeAt: .tailAppendEventTap,
                for: .listenOnly
            )
            // 初始化滚动事件发送器
            ScrollPoster.shared.create()
            ScrollPoster.shared.startKeeper()
            installOptionsObserverIfNeeded()
            syncTrackpadIdentity()
            // 应用滚动适配器: 只在目标应用运行时创建 session 层 tap
            ScrollAdapterCenter.shared.start()
        } catch {
            disable()
            print("[ScrollCore] Create Interceptor failure: \(error)")
        }
    }
    // 停止
    func disable() {
        heldCGModifierFlags = []
        deferredCGModifierFlags = []
        heldCGKeys.removeAll(keepingCapacity: true)
        heldCGMouseButtons.removeAll(keepingCapacity: true)
        hidDashHeldCode = nil
        hidToggleHeldCode = nil
        hidBlockHeldCode = nil
        mosDashActionCount = 0
        mosToggleActionCount = 0
        mosBlockActionCount = 0
        lastScrollTargetRunningApplication = nil
        nonModifierHotkeyCacheDirty = true
        refreshHotkeyStates()
        // Guard
        if !isActive {return}
        isActive = false
        // 停止滚动事件发送器
        ScrollPoster.shared.stop()
        ScrollPoster.shared.stopKeeper()
        syncTrackpadIdentity()
        // 停止截取事件
        ScrollAdapterCenter.shared.stop()
        scrollEventInterceptor?.stop()
        hotkeyEventInterceptor?.stop()
        mouseEventInterceptor?.stop()
        // 显式释放, 避免旧 tap 残留在对象图中
        scrollEventInterceptor = nil
        hotkeyEventInterceptor = nil
        mouseEventInterceptor = nil
    }
}
