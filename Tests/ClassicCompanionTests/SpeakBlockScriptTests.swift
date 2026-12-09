import XCTest
import WebKit
@testable import ClassicCompanion

/// 代码块和表格旁边的朗读按钮（AdapterScripts.speakBlockUserScript）在真实 WebKit 里：按钮什么时候出现、点了交出什么文字。
/// 网页视图不放进窗口、不联网、不出声（消息只收下来核对，不交给 BlockSpeaker）。
@MainActor
final class SpeakBlockScriptTests: XCTestCase {
    private final class Inbox: NSObject, WKScriptMessageHandler {
        var messages: [[String: Any]] = []
        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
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
        web.loadHTMLString("""
        <html><body><main>
          <p id="prose">plain words</p>
          <pre id="code"><div>python <button>Copy code</button></div><code>print("hi")\nx = 1</code></pre>
          <table id="table"><thead><tr><th>Name</th><th>Price</th></tr></thead>
            <tbody><tr><td>Tea</td><td>3</td></tr><tr><td>Milk</td><td></td></tr></tbody></table>
          <form><pre id="draft">draft text</pre></form>
          <div class="markdown"><div contenteditable="true"><p id="editable">Editable words here.</p></div></div>
          <div class="cm-editor" id="cm"><div class="cm-content"><div class="cm-line">let a = 1</div></div></div>
        </main><pre id="outside">not in main</pre></body></html>
        """, baseURL: URL(string: "https://chatgpt.com/"))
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

    /// 鼠标移到 id 这个元素里，返回按钮显示着没有。
    private func hover(_ web: WKWebView, _ id: String) async throws -> Bool {
        try await js(web, """
        (document.querySelector('#\(id) code, #\(id) td') || document.getElementById('\(id)'))
          .dispatchEvent(new MouseEvent('mousemove', { bubbles: true }));
        document.getElementById('cc-speak-block').style.display !== 'none'
        """) as? Bool ?? false
    }

    private func click(_ web: WKWebView) async throws {
        inbox.messages = []
        _ = try await js(web, "document.getElementById('cc-speak-block').click(); true")
        for _ in 0..<50 where inbox.messages.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    }

    func testButtonShowsOnlyOnCodeAndTablesInTheAnswerArea() async throws {
        let web = try await page()
        let onCode = try await hover(web, "code")
        XCTAssertTrue(onCode)
        let onTable = try await hover(web, "table")
        XCTAssertTrue(onTable)
        _ = try await js(web, "window.__ccRemoveSpeakBlock(); true")
        let fresh = try await page()
        for id in ["prose", "draft", "outside"] {
            let shown = try await hover(fresh, id)
            XCTAssertFalse(shown, id)
        }
    }

    func testCodeBlockHandsOverOnlyTheCode() async throws {
        let web = try await page()
        _ = try await hover(web, "code")
        try await click(web)
        XCTAssertEqual(inbox.messages.count, 1)
        XCTAssertEqual(inbox.messages.first?["type"] as? String, "readerStart")
        XCTAssertEqual(inbox.messages.first?["segments"] as? [String], ["print(\"hi\")\nx = 1"])
        XCTAssertEqual(inbox.messages.first?["root"] as? String, "block")
    }

    /// 回答里可以直接改的文本块、不在 pre 里的代码编辑器（用户 12-06 的截图：这两种没有按钮）。
    func testEditableTextBlockAndBareCodeEditorGetTheButton() async throws {
        let web = try await page()
        inbox.messages = []
        let onText = try await js(web, """
        (() => { const r = document.getElementById('editable').getBoundingClientRect(); return window.__ccReadFrom(r.left + 3, r.top + r.height / 2); })()
        """) as? Bool
        XCTAssertEqual(onText, true)
        for _ in 0..<50 where inbox.messages.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(inbox.messages.first?["segments"] as? [String], ["Editable words here."])
        _ = try await js(web, "window.__ccReaderState(null); true")
        let onCode = try await hover(web, "cm")
        XCTAssertTrue(onCode)
        try await click(web)
        XCTAssertEqual(inbox.messages.first?["segments"] as? [String], ["let a = 1"])
        XCTAssertEqual(inbox.messages.first?["root"] as? String, "block")
    }

    func testTableIsReadRowByRowWithHeaders() async throws {
        let web = try await page()
        _ = try await hover(web, "table")
        try await click(web)
        XCTAssertEqual(inbox.messages.first?["segments"] as? [String], ["Name: Tea, Price: 3", "Name: Milk"])
        // 读到第二行：高亮在第二行上。
        let marked = try await js(web, """
        window.__ccReaderState({ mode: 'reader', index: 1, count: 2, paused: false, rate: '1×' });
        Array.from(CSS.highlights.get('cc-reading') || []).map(r => r.toString().replace(/\\s+/g, ' ').trim()).join('|')
        """) as? String
        XCTAssertEqual(marked, "Milk")
    }

    func testWhileSpeakingTheButtonAsksToStopAndStaysShown() async throws {
        let web = try await page()
        _ = try await hover(web, "code")
        _ = try await js(web, "window.__ccSpeakBlockState(true); true")
        let stillShown = try await hover(web, "prose")
        XCTAssertTrue(stillShown)
        try await click(web)
        XCTAssertEqual(inbox.messages.first?["type"] as? String, "speakBlockStop")
        XCTAssertEqual(inbox.messages.first?.count, 1)
    }

    func testRemoveTakesTheButtonAway() async throws {
        let web = try await page()
        let gone = try await js(web, "window.__ccRemoveSpeakBlock(); !document.getElementById('cc-speak-block') && !window.__ccSpeakBlockState") as? Bool
        XCTAssertEqual(gone, true)
    }

    func testSiriVoiceIsPreferredForALanguage() {
        let voices = [(identifier: "com.apple.voice.compact.zh-CN.Tingting", language: "zh-CN"),
                      (identifier: "com.apple.siri.natural.Linfei", language: "zh-CN"),
                      (identifier: "com.apple.siri.natural.en-US-G", language: "en-US"),
                      (identifier: "com.apple.voice.premium.ja-JP.Kyoko", language: "ja-JP")]
        XCTAssertEqual(BlockSpeaker.siriVoiceID(among: voices, prefixes: BlockSpeaker.voicePrefixes(for: .simplifiedChinese)), "com.apple.siri.natural.Linfei")
        XCTAssertEqual(BlockSpeaker.siriVoiceID(among: voices, prefixes: BlockSpeaker.voicePrefixes(for: .english)), "com.apple.siri.natural.en-US-G")
        XCTAssertNil(BlockSpeaker.siriVoiceID(among: voices, prefixes: BlockSpeaker.voicePrefixes(for: .japanese)))
        XCTAssertEqual(BlockSpeaker.shortVoiceName("com.apple.siri.natural.Linfei"), "Siri Linfei")
        let chosen: [Any] = ["cmn", ["voiceId": "com.apple.siri.natural.Linfei", "boundLanguage": "cmn"],
                             "ja", ["voiceId": "com.apple.voice.premium.ja-JP.Kyoko"], "en", ["voiceId": ""]]
        XCTAssertEqual(BlockSpeaker.chosenVoiceID(in: chosen, for: .simplifiedChinese), "com.apple.siri.natural.Linfei")
        XCTAssertEqual(BlockSpeaker.chosenVoiceID(in: chosen, for: .traditionalChinese), "com.apple.siri.natural.Linfei")
        XCTAssertEqual(BlockSpeaker.chosenVoiceID(in: chosen, for: .japanese), "com.apple.voice.premium.ja-JP.Kyoko")
        XCTAssertNil(BlockSpeaker.chosenVoiceID(in: chosen, for: .english))
        XCTAssertNil(BlockSpeaker.chosenVoiceID(in: [], for: .french))
        // 标记符号不念：换成等长的空格。正文里的减号、乘号、下划线名字不动。
        XCTAssertEqual(BlockSpeaker.speakable("## 注意事项"), "   注意事项")
        XCTAssertEqual(BlockSpeaker.speakable("- React\n  - TypeScript"), "  React\n    TypeScript")
        XCTAssertEqual(BlockSpeaker.speakable("**不要修改数据库**"), "  不要修改数据库  ")
        XCTAssertEqual(BlockSpeaker.speakable("use `npm run` now"), "use  npm run  now")
        XCTAssertEqual(BlockSpeaker.speakable("a - b * c, my_name, #1"), "a - b * c, my_name, #1")
        XCTAssertEqual(BlockSpeaker.speakable("## 标题").utf16.count, "## 标题".utf16.count)
        XCTAssertEqual(BlockSpeaker.speakable("items[0] = {a: 1}"), "items 0  =  a: 1 ")
    }

    func testPartsKeepLinesTogetherUpTo400Characters() {
        XCTAssertEqual(BlockSpeaker.parts(of: "a\n\n  b  \n"), ["a\nb"])
        let long = String(repeating: "x", count: 300)
        XCTAssertEqual(BlockSpeaker.parts(of: long + "\n" + long), [long, long])
        XCTAssertEqual(BlockSpeaker.parts(of: " \n "), [])
    }
}
