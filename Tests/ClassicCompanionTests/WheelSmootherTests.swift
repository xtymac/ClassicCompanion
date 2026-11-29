import AppKit
import XCTest
@testable import ClassicCompanion

/// 鼠标滚轮平滑滚动：拦哪些滚轮事件。距离怎么分在 CompanionCoreTests/WheelGlideTests。
final class WheelSmootherTests: XCTestCase {
    private func smooth(precise: Bool = false, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [],
                        modifiers: NSEvent.ModifierFlags = []) -> Bool {
        WheelSmoother.shouldSmooth(precise: precise, phase: phase, momentumPhase: momentum, modifiers: modifiers)
    }

    func testPlainMouseWheelIsSmoothed() {
        XCTAssertTrue(smooth())
        XCTAssertTrue(smooth(modifiers: .shift), "⇧ 加滚轮是横向滚动，照样平滑")
        XCTAssertTrue(smooth(modifiers: [.capsLock, .numericPad]))
    }

    func testTrackpadAndMagicMouseAreLeftAlone() {
        XCTAssertFalse(smooth(precise: true))
        XCTAssertFalse(smooth(precise: true, phase: .changed))
        XCTAssertFalse(smooth(precise: true, momentum: .changed))
        XCTAssertFalse(smooth(phase: .began))
        XCTAssertFalse(smooth(momentum: .ended))
    }

    func testModifierWheelGesturesAreLeftAlone() {
        XCTAssertFalse(smooth(modifiers: .control), "⌃ 加滚轮是系统缩放")
        XCTAssertFalse(smooth(modifiers: .command))
        XCTAssertFalse(smooth(modifiers: .option))
        XCTAssertFalse(smooth(modifiers: [.shift, .command]))
    }

    @MainActor func testFollowsTheSetting() {
        let smoother = WheelSmoother()
        XCTAssertFalse(smoother.isEnabled)
        smoother.setEnabled(true)
        XCTAssertTrue(smoother.isEnabled)
        smoother.setEnabled(true)
        XCTAssertTrue(smoother.isEnabled)
        smoother.setEnabled(false)
        XCTAssertFalse(smoother.isEnabled)
    }
}
