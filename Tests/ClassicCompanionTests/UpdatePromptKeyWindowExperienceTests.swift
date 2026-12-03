import AppKit
import SwiftUI
import XCTest
@testable import ClassicCompanion

/// 更新确认窗口的主按钮：出现后的计时期间回车不确认，鼠标点击照常；计时结束后回车确认。
/// 事件先 NSApp.postEvent 再由 nextEvent 取出（这一步设定 NSApp.currentEvent，和真实按键、点击一样），然后直接交给窗口：
/// 测试进程成不了活跃应用，窗口当不了键盘焦点，NSApp.sendEvent 不会把按键送到这个窗口。窗口放在屏幕外，不抢焦点。
@MainActor
final class UpdatePromptKeyWindowExperienceTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() {
        window?.orderOut(nil)
        window = nil
        super.tearDown()
    }

    private func makeWindow(gate: UpdatePromptGate, onInstall: @escaping () -> Void) -> NSWindow {
        let view = UpdateReadyView(kind: .authorize, version: "0.1.0-test", notes: nil, gate: gate,
                                   onInstall: onInstall, onLater: {})
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -20000, y: 200))
        self.window = window
        window.orderFront(nil)
        spin(0.3)
        return window
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// 把事件放进队列，再一个个取出来交给窗口：按键走默认按钮的快捷键，鼠标按下和松开交给窗口。
    private func deliver(_ events: [NSEvent], to window: NSWindow) {
        events.forEach { NSApp.postEvent($0, atStart: false) }
        let deadline = Date().addingTimeInterval(2)
        var pending = events.map(\.type)
        while !pending.isEmpty, Date() < deadline,
              let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
            // 只认自己放进去的事件；别的（AppKit 自己给窗口的事件等）照常交给 NSApp。
            guard event.windowNumber == window.windowNumber, event.type == pending.first else {
                NSApp.sendEvent(event); continue
            }
            pending.removeFirst()
            switch event.type {
            case .keyDown:
                XCTAssertEqual(NSApp.currentEvent?.type, .keyDown)
                if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            case .keyUp: break
            default:
                window.sendEvent(event)
            }
        }
        XCTAssertTrue(pending.isEmpty, "没送完的事件：\(pending)")
        spin(0.2)
    }

    private func postReturn(to window: NSWindow) {
        let events = [NSEvent.EventType.keyDown, .keyUp].map { type in
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: "\r",
                             charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        }
        deliver(events, to: window)
    }

    /// 主按钮上的一点（窗口坐标）：按钮在最右下角，视图四周留 20 pt，按钮高约 20 pt、宽远超过 16 pt。
    private func installButtonPoint(in window: NSWindow) throws -> NSPoint {
        let content = try XCTUnwrap(window.contentView)
        let point = NSPoint(x: content.bounds.maxX - 20 - 8, y: 20 + 10)
        XCTAssertNotNil(content.hitTest(point), "主按钮的位置上没有视图")
        return point
    }

    private func postClick(at point: NSPoint, in window: NSWindow) {
        let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { type in
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        deliver(events, to: window)
        spin(0.2)
    }

    func testReturnIsIgnoredWhileHeldButAClickWorks() throws {
        let gate = UpdatePromptGate()
        var installs = 0
        var actionEvents: [NSEvent.EventType?] = []
        let window = makeWindow(gate: gate, onInstall: { installs += 1; actionEvents.append(NSApp.currentEvent?.type) })

        postReturn(to: window)
        XCTAssertEqual(installs, 1, "没在计时时回车确认（说明回车确实送到了按钮）")

        gate.hold(for: 60)
        postReturn(to: window)
        XCTAssertEqual(installs, 1, "计时期间的回车不确认")

        postClick(at: try installButtonPoint(in: window), in: window)
        XCTAssertEqual(installs, 2, "计时期间鼠标点击照常确认")

        gate.hold(for: 0.1)
        spin(0.3)
        postReturn(to: window)
        XCTAssertEqual(installs, 3, "计时结束后回车确认")
        XCTAssertEqual(actionEvents, [.keyDown, .leftMouseUp, .keyDown], "按钮动作里看到的当前事件")
    }
}
