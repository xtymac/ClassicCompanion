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

    /// 用户 12-14：按钮有时很难移上去。朝按钮移过去的路上经过表格，按钮留在代码块旁边；背着按钮移到表格上，马上换；
    /// 停在表格上，过一会儿也换。能点的范围比看得见的圆点大一圈。
    func testButtonStaysPutWhileThePointerHeadsForIt() async throws {
        let web = try await page()
        _ = try await hover(web, "code")
        // 按钮中心；表格里一个点 (x, y)。
        let setup = """
        const b = document.getElementById('cc-speak-block').getBoundingClientRect();
        const cx = b.left + b.width / 2, cy = b.top + b.height / 2;
        const cell = document.querySelector('#table td'), t = cell.getBoundingClientRect();
        const x = t.left + 4, y = t.top + t.height / 2;
        const move = (px, py) => cell.dispatchEvent(new MouseEvent('mousemove', { bubbles: true, clientX: px, clientY: py }));
        const topNow = () => document.getElementById('cc-speak-block').style.top;
        """
        let size = try await js(web, "(() => {" + setup + "return [b.width, b.height, getComputedStyle(document.getElementById('cc-speak-block')).borderTopWidth]; })()") as? [Any]
        XCTAssertEqual(size?[0] as? Double, 40)
        XCTAssertEqual(size?[1] as? Double, 40)
        XCTAssertEqual(size?[2] as? String, "8px")
        // 朝着按钮：从表格里沿着指向按钮的方向走两步，目标一直是表格里的单元格。
        let kept = try await js(web, "(() => {" + setup + """
        const was = topNow();
        const ux = (cx - x) / Math.hypot(cx - x, cy - y), uy = (cy - y) / Math.hypot(cx - x, cy - y);
        // 鼠标先在代码块里有一个位置（方向要有前一个位置才算得出来）。
        document.querySelector('#code code').dispatchEvent(new MouseEvent('mousemove', { bubbles: true, clientX: x - ux * 10, clientY: y - uy * 10 }));
        move(x, y); move(x + ux * 10, y + uy * 10); move(x + ux * 20, y + uy * 20);
        return topNow() === was; })()
        """) as? Bool
        XCTAssertEqual(kept, true)
        // 停下来：过一会儿按钮换到表格旁边。
        try await Task.sleep(for: .milliseconds(400))
        let afterRest = try await js(web, "(() => {" + setup + "window.__restTop = topNow(); return true; })()") as? Bool
        XCTAssertEqual(afterRest, true)
        _ = try await hover(web, "code")
        let codeTop = try await js(web, "document.getElementById('cc-speak-block').style.top") as? String
        let restTop = try await js(web, "window.__restTop") as? String
        XCTAssertNotEqual(restTop, codeTop)
        // 背着按钮：马上换。
        let switched = try await js(web, "(() => {" + setup + """
        const was = topNow();
        const ux = (cx - x) / Math.hypot(cx - x, cy - y), uy = (cy - y) / Math.hypot(cx - x, cy - y);
        move(x + ux * 20, y + uy * 20); move(x + ux * 10, y + uy * 10); move(x, y);
        return topNow() !== was; })()
        """) as? Bool
        XCTAssertEqual(switched, true)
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

    /// 写进系统朗读设置的语速：每个语言的语音都换，别的内容不动；已经是这个值就不用写。
    func testSystemSpeechRateIsWrittenIntoEveryVoiceSelection() throws {
        let list: [Any] = ["cmn", ["voiceId": "a", "boundLanguage": "cmn", "rate": 0.55], "en", ["voiceId": "b"]]
        let changed = try XCTUnwrap(BlockSpeaker.selections(list, withRate: 0.6))
        XCTAssertEqual(changed[0] as? String, "cmn")
        XCTAssertEqual((changed[1] as? [String: Any])?["rate"] as? Double, 0.6)
        XCTAssertEqual((changed[1] as? [String: Any])?["boundLanguage"] as? String, "cmn")
        XCTAssertEqual((changed[3] as? [String: Any])?["rate"] as? Double, 0.6)
        XCTAssertNil(BlockSpeaker.selections(changed, withRate: 0.6))
    }

    /// 系统控制器上的暂停、停止（用户 12-11：点了以后马上又接着读）。数字来自 2026-12-13 的实测。
    func testSystemControllerPauseAndStopAreNotTakenForTheEndOfASentence() {
        typealias V = BlockSpeaker.SelectionVerdict
        func verdict(_ controller: Bool, _ spoke: Double, _ waited: Double, _ estimate: Double?) -> V {
            BlockSpeaker.selectionVerdict(controller: controller, spoke: spoke, waited: waited, estimate: estimate)
        }
        // 没开控制器：一停下来就是读完了，不等。
        XCTAssertEqual(verdict(false, 1, 0, nil), .finished)
        XCTAssertEqual(verdict(false, 1, 0, 10), .finished)
        // 读够了时间：不等控制器消失，直接接下一句。
        XCTAssertEqual(verdict(true, 4.2, 0, 5), .finished)
        // 没读够：先等。控制器一直留着是暂停；消失了，明显没读够才算被停下。
        XCTAssertEqual(verdict(true, 2, 0.3, 10), .wait)
        XCTAssertEqual(verdict(true, 2, 1.0, 10), .paused)
        XCTAssertEqual(verdict(false, 2, 0.3, 10), .stopped)
        XCTAssertEqual(verdict(false, 6, 0.3, 10), .finished)
        // 还没学到这种语言读多快：等控制器，消失了当读完（不会误停），留着是暂停。
        XCTAssertEqual(verdict(true, 2, 0.3, nil), .wait)
        XCTAssertEqual(verdict(false, 2, 0.4, nil), .finished)
        XCTAssertEqual(verdict(true, 2, 1.0, nil), .paused)
        // 很短的句子估不准：不当作被停下。
        XCTAssertEqual(verdict(false, 0.4, 0.3, 1.5), .finished)
    }
}
