import XCTest
import WebKit
@testable import ClassicCompanion

/// 折叠整条回答（AdapterScripts.collapseAnswerUserScript）在真实 WebKit 里：按钮什么时候出现、点了折叠和展开、
/// 页面把这一轮拿掉再挂上时还是折叠的、正在生成的那条不出按钮、还原后什么都不剩。
/// 网页视图不放进窗口、不联网；页面结构照 2026-11 登录后的页面（[data-turn-key] 一问一答，隐藏的“回答”小标题后面是 .markdown）。
@MainActor
final class CollapseAnswerScriptTests: XCTestCase {
    private static func turn(_ key: String) -> String {
        let words = (1...40).map { "<p>Line \($0) of the answer for \(key).</p>" }.joined()
        return """
        <section data-turn-key="\(key)">
          <div data-user-message-bubble="true"><div class="whitespace-pre-wrap">question \(key)</div></div>
          <h4 class="sr-only" data-conversation-role="assistant" style="position:absolute;width:1px;height:1px;overflow:hidden">ChatGPT said:</h4>
          <div class="markdown" id="a-\(key)" style="line-height:1.5">\(words)</div>
        </section>
        """
    }

    private func page() async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: AdapterScripts.collapseAnswerUserScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.loadHTMLString("""
        <html><body style="margin:0"><main><div id="thread" style="height:600px;overflow:auto">
          <div id="column" style="width:500px;margin:0 auto">\(Self.turn("t1"))\(Self.turn("t2"))</div>
        </div></main></body></html>
        """, baseURL: URL(string: "https://chatgpt.com/"))
        for _ in 0..<150 {
            if !web.isLoading, (try? await js(web, "!!window.__ccRemoveCollapse")) as? Bool == true { break }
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

    /// 鼠标移到 selector 这个元素看得见的那一段中间，返回按钮的说明（不显示时是 "hidden"）。
    private func hover(_ web: WKWebView, _ selector: String) async throws -> String {
        try await js(web, """
        (() => {
          const el = document.querySelector('\(selector)');
          const r = el.getBoundingClientRect();
          const y = (Math.max(r.top, 0) + Math.min(r.bottom, innerHeight)) / 2;
          el.dispatchEvent(new MouseEvent('mousemove', { bubbles: true, clientX: r.left + 5, clientY: y }));
          const b = document.getElementById('cc-collapse-answer');
          return b.style.display === 'none' ? 'hidden' : b.getAttribute('aria-label');
        })()
        """) as? String ?? "?"
    }

    private func height(_ web: WKWebView, _ id: String) async throws -> Double {
        try await js(web, "document.getElementById('\(id)').getBoundingClientRect().height") as? Double ?? -1
    }

    private func click(_ web: WKWebView) async throws {
        _ = try await js(web, "document.getElementById('cc-collapse-answer').click(); 0")
    }

    func testButtonShowsOnAnswersOnly() async throws {
        let web = try await page()
        let onAnswer = try await hover(web, "#a-t1 p")
        XCTAssertEqual(onAnswer, "Collapse answer")
        _ = try await js(web, "window.__ccRemoveCollapse(); 0")
        let fresh = try await page()
        let onQuestion = try await hover(fresh, "[data-turn-key=t1] [data-user-message-bubble]")
        XCTAssertEqual(onQuestion, "hidden", "用户自己的消息上不出按钮")
    }

    func testClickCollapsesAndExpandsTheWholeAnswer() async throws {
        let web = try await page()
        let full = try await height(web, "a-t1")
        _ = try await hover(web, "#a-t1 p")
        try await click(web)
        let shut = try await height(web, "a-t1")
        XCTAssertGreaterThan(full, 400)
        XCTAssertLessThan(shut, 120, "只留开头几行")
        let other = try await height(web, "a-t2")
        XCTAssertEqual(other, full, accuracy: 1, "别的回答不动")
        let label = try await hover(web, "#a-t1")
        XCTAssertEqual(label, "Expand answer")
        try await click(web)
        let open = try await height(web, "a-t1")
        XCTAssertEqual(open, full, accuracy: 1)
    }

    /// 页面把这一轮拿掉、再挂上一个同样 data-turn-key 的新元素（虚拟化）：还是折叠的。
    func testARemountedTurnStaysCollapsed() async throws {
        let web = try await page()
        _ = try await hover(web, "#a-t1 p")
        try await click(web)
        _ = try await js(web, """
        (() => {
          const old = document.querySelector('[data-turn-key=t1]');
          const html = old.outerHTML;
          old.remove();
          document.getElementById('column').insertAdjacentHTML('afterbegin', html);
          return 0;
        })()
        """)
        let shut = try await height(web, "a-t1")
        XCTAssertLessThan(shut, 120)
    }

    /// 收起时这条回答的开头在窗口上面：滚回来，收起后的几行露出来。
    func testCollapsingFromInsideALongAnswerScrollsItsStartBackIntoView() async throws {
        let web = try await page()
        _ = try await js(web, "document.getElementById('thread').scrollTop = 500; 0")
        let label = try await hover(web, "#a-t1 p:nth-child(30)")
        XCTAssertEqual(label, "Collapse answer")
        try await click(web)
        let top = try await js(web, "document.getElementById('a-t1').getBoundingClientRect().top") as? Double ?? -999
        XCTAssertGreaterThanOrEqual(top, 0)
        XCTAssertLessThan(top, 600)
    }

    /// 页面上有停止按钮：最后一轮（正在生成）不出按钮，前面的照常。
    func testTheAnswerBeingGeneratedGetsNoButton() async throws {
        let web = try await page()
        _ = try await js(web, "document.body.insertAdjacentHTML('beforeend', '<button data-testid=\"stop-button\">stop</button>'); 0")
        _ = try await js(web, "document.getElementById('a-t2').scrollIntoView(); 0")
        let onLast = try await hover(web, "#a-t2 p:nth-child(20)")
        XCTAssertEqual(onLast, "hidden")
        _ = try await js(web, "document.getElementById('a-t1').scrollIntoView(); 0")
        let onEarlier = try await hover(web, "#a-t1 p:nth-child(5)")
        XCTAssertEqual(onEarlier, "Collapse answer")
    }

    func testRemovalLeavesNothingAndExpandsEverything() async throws {
        let web = try await page()
        let full = try await height(web, "a-t1")
        _ = try await hover(web, "#a-t1 p")
        try await click(web)
        _ = try await js(web, "window.__ccRemoveCollapse(); 0")
        let left = try await js(web, """
        [document.querySelectorAll('#cc-collapse-answer, #cc-collapse-style').length, typeof window.__ccRemoveCollapse].join()
        """) as? String
        XCTAssertEqual(left, "0,undefined")
        let open = try await height(web, "a-t1")
        XCTAssertEqual(open, full, accuracy: 1)
    }
}
