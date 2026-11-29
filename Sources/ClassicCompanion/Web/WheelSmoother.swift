import AppKit
import WebKit
import CompanionCore

/// 鼠标滚轮平滑滚动（2026-11-24）。
/// 普通滚轮鼠标的事件不带精确位移，WebKit 收到后一步滚到位；系统加速后一格能有十几行（几百像素），长对话里看起来是一格一格地跳。
/// 这里把这种事件拦下，把距离分到后面十几帧（WheelGlide），逐帧给网页视图发小的像素滚动事件。
/// 网页收到的仍是真实的滚轮事件，不改网页、不注入脚本。触控板和妙控鼠标（带阶段或精确位移）原样放行。
@MainActor
final class WheelSmoother {
    private var monitor: Any?
    private var timer: Timer?
    private var glideX = WheelGlide(), glideY = WheelGlide()
    private weak var target: WKWebView?
    /// 最近一次滚轮事件在窗口里的位置：滚动落在鼠标所在的那块内容上。
    private var location = CGPoint.zero
    private var flags: CGEventFlags = []
    private var lastTick = 0.0

    var isEnabled: Bool { monitor != nil }

    /// 哪些滚轮事件要拦下来改成平滑滚动：不带精确位移、不带阶段（不是触控板或妙控鼠标），没有按着 ⌃ ⌘ ⌥
    /// （⌃ 加滚轮是系统缩放，其余留给网页和系统）。⇧ 加滚轮系统已经换成横向位移，照样平滑。
    nonisolated static func shouldSmooth(precise: Bool, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase,
                                         modifiers: NSEvent.ModifierFlags) -> Bool {
        !precise && phase.isEmpty && momentumPhase.isEmpty && modifiers.intersection([.control, .command, .option]).isEmpty
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                nonisolated(unsafe) let wheel = event   // 本地事件监视只在主线程回调
                let consumed = MainActor.assumeIsolated { self?.take(wheel) ?? false }
                return consumed ? nil : event
            }
        } else {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            stopGliding()
        }
    }

    private func stopGliding() {
        timer?.invalidate()
        timer = nil
        glideX.reset()
        glideY.reset()
    }

    /// 鼠标下面的网页视图；不在网页上（标题栏、标签栏、设置窗口等）就不管。
    private func webView(under event: NSEvent) -> WKWebView? {
        guard let content = event.window?.contentView else { return nil }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        var view = content.hitTest(point)
        while let current = view {
            if let web = current as? WKWebView { return web }
            view = current.superview
        }
        return nil
    }

    private func take(_ event: NSEvent) -> Bool {
        guard Self.shouldSmooth(precise: event.hasPreciseScrollingDeltas, phase: event.phase, momentumPhase: event.momentumPhase,
                                modifiers: event.modifierFlags),
              let web = webView(under: event) else { return false }
        if target !== web { glideX.reset(); glideY.reset() }
        target = web
        location = event.locationInWindow
        flags = event.cgEvent?.flags ?? []
        glideX.add(event.scrollingDeltaX * WheelGlide.pixelsPerLine)
        glideY.add(event.scrollingDeltaY * WheelGlide.pixelsPerLine)
        if timer == nil, !(glideX.isIdle && glideY.isIdle) {
            lastTick = ProcessInfo.processInfo.systemUptime - 1.0 / 120
            let ticker = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(ticker, forMode: .common)
            timer = ticker
            tick()   // 第一步不等下一拍，手一动就有反应
        }
        return true
    }

    private func tick() {
        guard let web = target, web.window != nil else { return stopGliding() }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = min(now - lastTick, 0.1)
        lastTick = now
        let dx = glideX.step(elapsed: elapsed), dy = glideY.step(elapsed: elapsed)
        if glideX.isIdle && glideY.isIdle { timer?.invalidate(); timer = nil }
        guard dx != 0 || dy != 0,
              let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
        else { return }
        // 由 CGEvent 生成的 NSEvent 没有窗口，它的 locationInWindow 就是屏幕坐标（左下原点），WebKit 把这个值当窗口坐标用。
        // 所以让“屏幕坐标”的数值等于原事件的窗口坐标，滚动才落在鼠标所在的那块内容上（内层能滚的代码块、表格也一样）。
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        cg.location = CGPoint(x: location.x, y: primaryHeight - location.y)
        cg.flags = flags
        guard let synthetic = NSEvent(cgEvent: cg) else { return }
        web.scrollWheel(with: synthetic)   // 直接交给网页视图，不再经过上面的监视
    }
}
