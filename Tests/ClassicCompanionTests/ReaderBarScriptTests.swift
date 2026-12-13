import WebKit
import XCTest
@testable import ClassicCompanion

/// 朗读控制条（AdapterScripts.speakBlockUserScript 里的那一条）在真实 WebKit 里：应用自己的朗读和官方朗读用同一条，
/// 各自显示什么、滚轮和列表交出什么。
@MainActor
final class ReaderBarScriptTests: XCTestCase {
    private final class Inbox: NSObject, WKScriptMessageHandler {
        var messages: [[String: Any]] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append(body) }
        }
    }

    private let inbox = Inbox()

    private func page() async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(inbox, contentWorld: .defaultClient, name: "cc")
        config.userContentController.addUserScript(WKUserScript(
            source: AdapterScripts.speakBlockUserScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 500), configuration: config)
        web.loadHTMLString("<html><body><main>words</main></body></html>", baseURL: URL(string: "https://chatgpt.com/"))
        for _ in 0..<150 {
            if !web.isLoading, (try? await js(web, "!!window.__ccRemoveSpeakBlock")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        return web
    }

    private func js(_ web: WKWebView, _ script: String) async throws -> Any? {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    do { continuation.resume(returning: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) }
                    catch { continuation.resume(throwing: error) }
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private func settle() async throws {
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// [条显示没有, 上一句显示没有, 暂停按钮宽度, 暂停按钮上的字, 倍数, 列表显示没有, 只剩一条]
    private let probe = """
    (() => { const b = document.getElementById('cc-reader-bar'), q = (n) => b.querySelector('[data-cc=' + n + ']');
      return [b.style.display, q('prev').style.display, q('pause').style.width, q('pause').textContent, q('rate').textContent,
        q('preset').parentElement.parentElement.style.display, String(!document.getElementById('cc-read-aloud-speed'))]; })()
    """
    private func bar(_ web: WKWebView) async throws -> [String] { try await js(web, probe) as? [String] ?? [] }
    private func wheel(_ web: WKWebView, _ delta: Int) async throws {
        _ = try await js(web, "document.getElementById('cc-reader-bar').dispatchEvent(new WheelEvent('wheel', { deltaY: \(delta), bubbles: true, cancelable: true })); true")
    }
    private func click(_ web: WKWebView, _ selector: String) async throws {
        _ = try await js(web, "document.querySelector('#cc-reader-bar \(selector)').click(); true")
    }

    /// 官方朗读：出声才出现，只有倍数；鼠标移上去多出暂停；滚轮、列表、暂停都交给官方朗读那一边。
    func testOfficialReadAloudUsesTheSameBar() async throws {
        let web = try await page()
        var state = try await bar(web)
        XCTAssertEqual(state.first, "none")
        XCTAssertEqual(state.last, "true")
        _ = try await js(web, "window.__ccReadAloudSpeed('1.25\\u00D7', 1.25); document.documentElement.setAttribute('data-cc-read-aloud', 'playing'); true")
        try await settle()
        state = try await bar(web)
        XCTAssertEqual(Array(state.prefix(6)), ["flex", "none", "0px", "❚❚", "1.25×", "none"])
        _ = try await js(web, "document.getElementById('cc-reader-bar').dispatchEvent(new MouseEvent('mouseenter')); true")
        state = try await bar(web)
        XCTAssertEqual(state[2], "28px")
        try await click(web, "[data-cc=pause]")
        try await wheel(web, -24)                       // 往上滚一格：加快 0.05
        try await click(web, "[data-cc=rate]")
        state = try await bar(web)
        XCTAssertEqual(state[4], "1.3×")
        XCTAssertEqual(state[5], "block")
        try await click(web, "[data-cc=preset][data-rate=\"2\"]")
        try await settle()
        XCTAssertEqual(inbox.messages.map { $0["type"] as? String }, ["readAloudToggle", "readAloudRateSet", "readAloudRateSet"])
        XCTAssertEqual(inbox.messages.compactMap { $0["rate"] as? Double }, [1.3, 2])
        _ = try await js(web, "document.documentElement.setAttribute('data-cc-read-aloud', 'paused'); true")
        try await settle()
        _ = try await js(web, "document.getElementById('cc-reader-bar').dispatchEvent(new MouseEvent('mouseleave')); true")
        state = try await bar(web)
        XCTAssertEqual(Array(state[2...3]), ["28px", "▶"])   // 暂停着一直展开
        _ = try await js(web, "document.documentElement.removeAttribute('data-cc-read-aloud'); true")
        try await settle()
        state = try await bar(web)
        XCTAssertEqual(state.first, "none")
    }

    /// 应用自己在读：整条都在，操作交给应用自己的朗读；语速各记各的；读完回到官方朗读的样子。
    func testOwnReadingTakesTheBarOver() async throws {
        let web = try await page()
        _ = try await js(web, "window.__ccReadAloudSpeed('1.5\\u00D7', 1.5); document.documentElement.setAttribute('data-cc-read-aloud', 'paused'); true")
        _ = try await js(web, "window.__ccReaderState({ mode: 'reader', index: 0, count: 3, paused: false, rate: '1\\u00D7' }); true")
        try await settle()
        var state = try await bar(web)
        XCTAssertEqual(Array(state.prefix(5)), ["flex", "", "28px", "❚❚", "1×"])
        try await click(web, "[data-cc=pause]")
        try await wheel(web, 48)                        // 往下滚两格：减慢 0.1
        try await click(web, "[data-cc=stop]")
        try await settle()
        XCTAssertEqual(inbox.messages.map { $0["type"] as? String }, ["readerPause", "readerRateSet", "readerStop"])
        XCTAssertEqual(inbox.messages.compactMap { $0["rate"] as? Double }, [0.9])
        _ = try await js(web, "window.__ccReaderState({ mode: null, index: 0, count: 0, paused: false, rate: '0.9\\u00D7' }); true")
        state = try await bar(web)
        // 官方朗读暂停着：这一条展开，后退 / 前进 10 秒也在（用户 12-09 要的）。
        XCTAssertEqual(Array(state.prefix(5)), ["flex", "", "28px", "▶", "1.5×"])
        let label = try await js(web, "var b = document.querySelector('[data-cc=prev]'); b.getAttribute('aria-label') + '|' + b.querySelectorAll('svg').length + '|' + b.textContent") as? String
        XCTAssertEqual(label, "Back 10 seconds|1|10")
        try await click(web, "[data-cc=prev]")
        try await settle()
        XCTAssertEqual(inbox.messages.last?["type"] as? String, "readAloudSeek")
        XCTAssertEqual(inbox.messages.last?["seconds"] as? Double, -10)
    }
}
