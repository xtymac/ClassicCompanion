import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import ClassicCompanion

/// 在下面渲染的网页视图（备用的新对话页、在后台打开的标签页）里网页把焦点放进输入框时，WebKit 会让那个网页视图
/// 去拿窗口的键盘焦点（用户 11-29：新标签页打着字就没反应了，要重新点输入框——新增标签页 3 秒后建下一个备用页，
/// 它加载出来时 ChatGPT 聚焦输入框）。不是显示着的网页视图不拿键盘焦点；换上来时照常拿到。这些测试不显示窗口。
@MainActor
final class BackgroundFocusTests: XCTestCase {
    private func web() -> CompanionWebView {
        CompanionWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    }

    private func settle(_ seconds: Double) async throws {
        try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    private func focusIsIn(_ view: NSView, _ window: NSWindow) -> Bool {
        (window.firstResponder as? NSView)?.isDescendant(of: view) ?? false
    }

    func testAPageFocusingItsFieldInABackgroundWebViewDoesNotTakeTheKeyboardFocus() async throws {
        let shown = web(), behind = web()
        let controller = ChatWindowController(webView: shown, toolbar: EmptyView(), diagnostics: Diagnostics(),
                                              appearance: PageAppearance(defaults: UserDefaults()))
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.orderOut(nil) }
        window.makeFirstResponder(shown)
        XCTAssertTrue(focusIsIn(shown, window))

        controller.addBackgroundWebView(behind)
        behind.loadHTMLString("<textarea id=t autofocus></textarea><script>setTimeout(() => t.focus(), 200)</script>",
                              baseURL: URL(string: "https://example.com/"))
        try await settle(1.5)
        XCTAssertTrue(focusIsIn(shown, window), "键盘焦点还在显示着的网页视图里")
        XCTAssertFalse(window.makeFirstResponder(behind), "不是显示着的网页视图不拿键盘焦点")

        controller.replaceWebView(with: behind)
        XCTAssertTrue(focusIsIn(behind, window), "换上来时照常拿到键盘焦点")
    }
}
