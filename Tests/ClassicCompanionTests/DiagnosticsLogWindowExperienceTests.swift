import AppKit
import SwiftUI
import XCTest
@testable import ClassicCompanion

/// 诊断窗口的日志列表在真窗口里滚到哪里（窗口放在屏幕外）。LogFollow 的判断在 DiagnosticsLogTests 里测；
/// 这里看实际滚动：跟随时末端真的露出来，包括最后一行比列表还高的时候。
@MainActor
final class DiagnosticsLogWindowExperienceTests: XCTestCase {
    private func settle(_ seconds: Double = 0.6) async throws {
        try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    private func makeWindow(_ diagnostics: Diagnostics) -> NSWindow {
        let view = DiagnosticsView(diagnostics: diagnostics, build: "test", onCollect: {}, onExperiment: { _ in })
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .resizable]
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: -20000, y: -20000, width: 760, height: 760), display: true)
        window.orderFrontRegardless()
        addTeardownBlock { window.orderOut(nil) }
        return window
    }

    /// 日志列表（List 底下的 NSTableView）所在的滚动视图。
    private func logScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView is NSTableView { return scroll }
        for sub in view.subviews { if let found = logScrollView(in: sub) { return found } }
        return nil
    }

    /// 可见区域底边离内容末端还差多少点。
    private func distanceToEnd(_ scroll: NSScrollView) -> CGFloat {
        let doc = scroll.documentView!.frame.height + scroll.contentInsets.bottom
        return doc - scroll.contentView.documentVisibleRect.maxY
    }

    private func fill(_ diagnostics: Diagnostics, _ n: Int) {
        for i in 0..<n { diagnostics.log("test", "第 \(i) 行") }
    }

    func testFollowingShowsTheEndOfAShortLastLine() async throws {
        let diagnostics = Diagnostics()
        fill(diagnostics, 80)
        let window = makeWindow(diagnostics)
        try await settle()
        let scroll = try XCTUnwrap(logScrollView(in: window.contentView!))
        XCTAssertLessThanOrEqual(distanceToEnd(scroll), 2)
        diagnostics.log("test", "新的一行")
        try await settle()
        XCTAssertLessThanOrEqual(distanceToEnd(scroll), 2, "新行出来后还在末端")
    }

    func testFollowingShowsTheEndOfALastLineTallerThanTheList() async throws {
        let diagnostics = Diagnostics()
        fill(diagnostics, 80)
        let window = makeWindow(diagnostics)
        try await settle()
        let scroll = try XCTUnwrap(logScrollView(in: window.contentView!))
        let visible = scroll.contentView.documentVisibleRect.height
        diagnostics.log("test", (0..<600).map { "很长的一行\($0)" }.joined(separator: " ") + " 末尾")
        try await settle()
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        let rowHeight = (0..<table.numberOfRows).map { table.rect(ofRow: $0).height }.max() ?? 0
        XCTAssertGreaterThan(rowHeight, visible, "最后一行要比列表高，才测得到这种情况")
        XCTAssertLessThanOrEqual(distanceToEnd(scroll), 2, "最后一行的末尾露出来")
        window.setFrame(NSRect(x: -20000, y: -20000, width: 760, height: 700), display: true)
        try await settle()
        XCTAssertLessThanOrEqual(distanceToEnd(scroll), 2, "窗口变矮后末尾还露着")
    }
    /// 往上翻看旧行后，窗口变大小、来新行都不把列表拉回末端。（排队的那次滚动和用户上翻正好挤在同一轮的情况
    /// 这里造不出来，代码里在轮到它时再看一次是否还在跟随。）
    func testScrolledUpStaysPutThroughResizeAndNewLines() async throws {
        let diagnostics = Diagnostics()
        fill(diagnostics, 120)
        let window = makeWindow(diagnostics)
        try await settle()
        let scroll = try XCTUnwrap(logScrollView(in: window.contentView!))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        let top = scroll.contentView.bounds.origin.y
        window.setFrame(NSRect(x: -20000, y: -20000, width: 760, height: 700), display: true)
        try await settle()
        diagnostics.log("test", "新的一行")
        try await settle()
        XCTAssertGreaterThan(distanceToEnd(scroll), 200, "没有被拉回末端")
        XCTAssertEqual(scroll.contentView.bounds.origin.y, top, accuracy: 30)
    }
}
