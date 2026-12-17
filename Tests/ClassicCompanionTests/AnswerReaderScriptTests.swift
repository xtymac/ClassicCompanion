import XCTest
import WebKit
import AVFoundation
@testable import ClassicCompanion

/// 整条回答的朗读（AdapterScripts.speakBlockUserScript 里“从这里读”的那一半）在真实 WebKit 里：回答怎么拆成段、
/// 从哪一段开始、读到哪段时高亮和控制条的状态、读的过程中跳段。网页视图不放进窗口、不联网、不出声（消息只收下来核对）。
@MainActor
final class AnswerReaderScriptTests: XCTestCase {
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
          <div data-user-message-bubble="true"><p id="mine">my own question</p></div>
          <p id="loose">words outside any answer</p>
          <div class="markdown">
            <h2 id="title">Plan overview</h2>
            <p id="intro">First sentence here. Second <b>bold</b> sentence here.</p>
            <ul><li id="item">Item one<ul><li id="sub">Nested item</li></ul></li><li><p id="loosep">Loose item</p></li></ul>
            <pre id="code"><div>python <button>Copy code</button></div><code>x = 1</code></pre>
            <table id="table"><thead><tr><th>Name</th><th>Price</th></tr></thead>
              <tbody><tr id="row"><td>Tea</td><td>3</td></tr></tbody></table>
            <p id="end">Last words.</p>
          </div>
        </main></body></html>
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

    private func hover(_ web: WKWebView, _ id: String) async throws -> Bool {
        try await js(web, """
        (document.querySelector('#\(id) code, #\(id) td') || document.getElementById('\(id)'))
          .dispatchEvent(new MouseEvent('mousemove', { bubbles: true }));
        document.getElementById('cc-speak-block').style.display !== 'none'
        """) as? Bool ?? false
    }

    /// 右键菜单“从这里朗读”：把 id 这个元素里的一个点交给页面脚本。返回脚本说有没有开始。
    @discardableResult
    private func readFrom(_ web: WKWebView, _ id: String) async throws -> Bool {
        inbox.messages = []
        let started = try await js(web, """
        (() => { const r = document.getElementById('\(id)').getBoundingClientRect(); return window.__ccReadFrom(r.left + 3, r.top + r.height / 2); })()
        """) as? Bool ?? false
        for _ in 0..<50 where started && inbox.messages.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        return started
    }

    private func click(_ web: WKWebView, _ selector: String = "#cc-speak-block") async throws {
        inbox.messages = []
        _ = try await js(web, "document.querySelector('\(selector)').click(); true")
        for _ in 0..<50 where inbox.messages.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    }

    private static let all = ["Plan overview", "First sentence here.", "Second bold sentence here.", "Item one", "Nested item",
                              "Loose item", "x = 1", "Name: Tea, Price: 3", "Last words."]

    /// 正文旁边不出按钮（用户 12-07：太碍事）；从右键菜单读，只对回答里的正文有效。
    func testTextHasNoButtonAndIsReadFromTheMenuOnlyInsideAnAnswer() async throws {
        let web = try await page()
        for id in ["mine", "loose"] {
            let shown = try await hover(web, id)
            XCTAssertFalse(shown, id)
        }
        let onTable = try await hover(web, "table")
        XCTAssertTrue(onTable)
        // 回答里的正文也出按钮，和表格的按钮在同一列（右边的外面），点一下从这一段读起。
        let column = "String(Math.round(document.getElementById('cc-speak-block').getBoundingClientRect().left))"
        let tableColumn = try await js(web, column) as? String
        let onText = try await hover(web, "intro")
        XCTAssertTrue(onText)
        let textColumn = try await js(web, column) as? String
        XCTAssertEqual(textColumn, tableColumn)
        try await click(web)
        XCTAssertEqual(inbox.messages.first?["type"] as? String, "readerStart")
        XCTAssertEqual(inbox.messages.first?["index"] as? Int, 1)
        for id in ["mine", "loose"] {
            let started = try await readFrom(web, id)
            XCTAssertFalse(started, id)
        }
        let started = try await readFrom(web, "intro")
        XCTAssertTrue(started)
    }

    func testReadFromHereHandsOverTheWholeAnswerInOrder() async throws {
        let web = try await page()
        try await readFrom(web, "intro")
        let message = try XCTUnwrap(inbox.messages.first)
        XCTAssertEqual(message["type"] as? String, "readerStart")
        XCTAssertEqual(message["segments"] as? [String], Self.all)
        XCTAssertEqual(message["index"] as? Int, 1)
        XCTAssertEqual(message["root"] as? String, ".markdown")
        XCTAssertEqual(message.count, 4)
    }

    func testReadingHighlightsTheSentenceAndShowsTheBar() async throws {
        let web = try await page()
        try await readFrom(web, "intro")
        let state = try await js(web, """
        window.__ccReaderState({ mode: 'reader', index: 2, count: 9, paused: false, rate: '1.5×' });
        const bar = document.getElementById('cc-reader-bar');
        const marked = Array.from(CSS.highlights.get('cc-reading') || []).map(r => r.toString());
        [bar.style.display, marked.join('|'), bar.querySelector('[data-cc=rate]').textContent, bar.querySelector('span').textContent]
        """) as? [String]
        XCTAssertEqual(state, ["flex", "Second bold sentence here.", "1.5×", "3/9"])
        // 控制条和高亮不依赖页面里的 style 元素：页面把 head 清掉也照样有。
        let robust = try await js(web, """
        document.head.innerHTML = '';
        const b = document.getElementById('cc-reader-bar');
        [getComputedStyle(b).position, String(document.adoptedStyleSheets.length), String(b.getBoundingClientRect().top)]
        """) as? [String]
        XCTAssertEqual(robust, ["fixed", "1", "58"])
        // 换到下一句：只留新的这一句。
        let moved = try await js(web, """
        window.__ccReaderState({ mode: 'reader', index: 3, count: 9, paused: false, rate: '1.5×' });
        Array.from(CSS.highlights.get('cc-reading') || []).map(r => r.toString()).join('|')
        """) as? String
        XCTAssertEqual(moved, "Item one")
        let after = try await js(web, """
        window.__ccReaderState({ mode: null, rate: '1.5×' });
        [document.getElementById('cc-reader-bar').style.display, String(CSS.highlights.has('cc-reading'))]
        """) as? [String]
        XCTAssertEqual(after, ["none", "false"])
    }

    /// 审查 2026-12-14：交给系统控制器（mode null、handedOver）后控制器没出现，应用退回自己读：还要能高亮。
    /// 真的读完或停下（handedOver false）以后才丢掉各段。
    func testFallingBackFromTheSystemControllerKeepsTheHighlight() async throws {
        let web = try await page()
        try await readFrom(web, "intro")
        let marked = "Array.from(CSS.highlights.get('cc-reading') || []).map(r => r.toString()).join('|')"
        let back = try await js(web, """
        window.__ccReaderState({ mode: null, index: 1, count: 9, paused: false, rate: '1×', handedOver: true });
        const during = String(CSS.highlights.has('cc-reading'));
        window.__ccReaderState({ mode: 'reader', index: 2, count: 9, paused: false, rate: '1×', handedOver: false });
        [during, \(marked)]
        """) as? [String]
        XCTAssertEqual(back, ["true", "Second bold sentence here."])
        let ended = try await js(web, """
        window.__ccReaderState({ mode: null, index: 0, count: 0, paused: false, rate: '1×', handedOver: false });
        window.__ccReaderState({ mode: 'reader', index: 2, count: 9, paused: false, rate: '1×', handedOver: false });
        \(marked)
        """) as? String
        XCTAssertEqual(ended, "")
    }

    func testWhileReadingTheButtonJumpsToThatPart() async throws {
        let web = try await page()
        try await readFrom(web, "title")
        XCTAssertEqual(inbox.messages.first?["index"] as? Int, 0)
        _ = try await js(web, "window.__ccReaderState({ mode: 'reader', index: 0, count: 9, paused: false, rate: '1×' }); true")
        _ = try await hover(web, "table")
        try await click(web)
        XCTAssertEqual(inbox.messages.first?["type"] as? String, "readerJump")
        XCTAssertEqual(inbox.messages.first?["index"] as? Int, 7)
        try await readFrom(web, "end")
        XCTAssertEqual(inbox.messages.first?["index"] as? Int, 8)
    }

    func testBarButtonsSendOnlyTheirType() async throws {
        let web = try await page()
        for (id, type) in [("prev", "readerPrev"), ("pause", "readerPause"), ("next", "readerNext"), ("stop", "readerStop")] {
            try await click(web, "#cc-reader-bar [data-cc=\(id)]")
            XCTAssertEqual(inbox.messages.first?["type"] as? String, type)
            XCTAssertEqual(inbox.messages.first?.count, 1)
        }
    }

    func testMixedSegmentsUseAVoiceThatReadsTheChinese() {
        let mixed = "Medical Associations（医学协会）：对医疗网站或内容的认可。"
        XCTAssertEqual(BlockSpeaker.speechLanguage(of: mixed, overall: .simplifiedChinese), .simplifiedChinese)
        XCTAssertEqual(BlockSpeaker.speechLanguage(of: mixed, overall: .english), .simplifiedChinese)
        XCTAssertEqual(BlockSpeaker.speechLanguage(of: mixed, overall: .traditionalChinese), .traditionalChinese)
        XCTAssertEqual(BlockSpeaker.speechLanguage(of: "Website の評価", overall: .english), .japanese)
        XCTAssertEqual(BlockSpeaker.speechLanguage(of: "Short text", overall: .simplifiedChinese), .simplifiedChinese)
        XCTAssertEqual(BlockSpeaker.speechLanguage(of: "This sentence is long enough to be recognised as English.", overall: .simplifiedChinese), .english)
    }

    func testWordHighlightFollowsThePositionInTheSpokenText() async throws {
        let web = try await page()
        try await readFrom(web, "intro")
        let marked = try await js(web, """
        const word = () => Array.from(CSS.highlights.get('cc-reading-word') || []).map(r => r.toString()).join('|');
        window.__ccReaderState({ mode: 'reader', index: 2, count: 9, paused: false, rate: '1×' });
        window.__ccReaderWord(2, 7, 4);
        const first = word();
        window.__ccReaderWord(2, 12, 8);
        const second = word();
        window.__ccReaderWord(1, 0, 5);
        const stale = word();
        window.__ccReaderState({ mode: 'reader', index: 3, count: 9, paused: false, rate: '1×' });
        [first, second, stale, word()]
        """) as? [String]
        XCTAssertEqual(marked, ["bold", "sentence", "sentence", ""])
    }

    /// 用户 12-14：朗读会跟着滚到正在读的句子，但第一句不会。原因：刚滚过 4 秒内不跟着滚，而点开始之前多半刚滚过。
    /// 用户自己点了开始后的第一句不受这个限制；之后的句子照旧。
    func testFirstSentenceIsScrolledToEvenRightAfterAWheel() async throws {
        let web = try await page()
        let started = try await readFrom(web, "title")
        XCTAssertTrue(started)
        let calls = try await js(web, """
        (() => {
          let n = 0;
          Element.prototype.scrollIntoView = function () { n++; };
          document.querySelector('main').style.marginTop = '3000px';
          const wheel = () => document.dispatchEvent(new WheelEvent('wheel', { bubbles: true, deltaY: 40 }));
          wheel();
          window.__ccReaderState({ mode: 'reader', index: 0, count: 9, paused: false, rate: '1×' });
          const first = n;
          wheel();
          window.__ccReaderState({ mode: 'reader', index: 1, count: 9, paused: false, rate: '1×' });
          return [first, n];
        })()
        """) as? [Int]
        XCTAssertEqual(calls, [1, 1])
        // 交给系统控制器读（mode 是 null、handedOver）时也一样。
        _ = try await js(web, "document.querySelector('main').style.marginTop = ''; true")
        let again = try await readFrom(web, "title")
        XCTAssertTrue(again)
        let handed = try await js(web, """
        (() => {
          let n = 0;
          Element.prototype.scrollIntoView = function () { n++; };
          document.querySelector('main').style.marginTop = '3000px';
          const wheel = () => document.dispatchEvent(new WheelEvent('wheel', { bubbles: true, deltaY: 40 }));
          wheel();
          window.__ccReaderState({ mode: null, index: 0, count: 9, paused: false, rate: '1×', handedOver: true });
          const first = n;
          wheel();
          window.__ccReaderState({ mode: null, index: 1, count: 9, paused: false, rate: '1×', handedOver: true });
          return [first, n];
        })()
        """) as? [Int]
        XCTAssertEqual(handed, [1, 1])
    }

    func testButtonFollowsThePointerWhenThePageScrolls() async throws {
        let web = try await page()
        // 鼠标停在代码块上；页面滚动（这里用把代码块拿掉来代替）后鼠标底下是表格：按钮换到表格旁边。
        let before = try await js(web, """
        const intro = document.getElementById('code'), r = intro.getBoundingClientRect();
        intro.dispatchEvent(new MouseEvent('mousemove', { bubbles: true, clientX: r.left + 5, clientY: r.top + 5 }));
        const was = document.getElementById('cc-speak-block').style.top;
        const t = document.getElementById('table');
        t.style.position = 'fixed'; t.style.left = r.left + 'px'; t.style.top = r.top + 'px'; t.style.margin = '0';
        intro.style.visibility = 'hidden';
        document.dispatchEvent(new Event('scroll'));
        was
        """) as? String
        try await Task.sleep(for: .milliseconds(200))
        let after = try await js(web, """
        const b = document.getElementById('cc-speak-block');
        [b.style.display, b.style.top]
        """) as? [String]
        XCTAssertEqual(after?.first, "block")
        XCTAssertNotNil(before)
        XCTAssertNotEqual(after?.last, before)
    }

    func testRateLabelsAndUtteranceRates() {
        XCTAssertEqual(BlockSpeaker.rateLabel(1), "1×")
        XCTAssertEqual(BlockSpeaker.rateLabel(1.25), "1.25×")
        XCTAssertEqual(BlockSpeaker.utteranceRate(1), AVSpeechUtteranceDefaultSpeechRate)
        XCTAssertLessThan(BlockSpeaker.utteranceRate(0.75), BlockSpeaker.utteranceRate(1))
        XCTAssertLessThan(BlockSpeaker.utteranceRate(1.5), BlockSpeaker.utteranceRate(2))
        XCTAssertLessThanOrEqual(BlockSpeaker.utteranceRate(2), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// 真的交给系统的两种语音读一遍，音量为 0（不出声）：一段读完接下一段，中途能跳段，读完告诉页面。
    func testSpeakerWalksThroughSegmentsSilently() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 200), configuration: config)
        web.loadHTMLString("<html><body></body></html>", baseURL: nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(30)) }
        _ = try await js(web, "window.seen = []; window.words = {}; window.__ccReaderWord = (i) => { window.words[i] = (window.words[i] || 0) + 1; }; window.seen = []; window.__ccReaderState = (s) => window.seen.push(s.mode + ':' + s.index + ':' + s.paused); true")
        let speaker = BlockSpeaker.shared
        speaker.volume = 0
        defer { speaker.stop(); speaker.volume = 1 }
        let chinese = "今天的天气非常好，我们一起去公园散步，然后顺便买一些水果和蔬菜回来做晚饭吧。"
        speaker.read(["One two three.", chinese, "Two.", "Three."], from: 0, for: web)
        var seen: [String] = []
        for _ in 0..<60 {
            seen = try await js(web, "window.seen") as? [String] ?? []
            if seen.contains("reader:1:false") { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertEqual(Array(seen.prefix(2)), ["reader:0:false", "reader:1:false"])
        // 两种语音都会报读到哪个词（逐词高亮靠它）：第 0 段是系统语音，第 1 段是中文语音。
        try await Task.sleep(for: .milliseconds(1500))
        let words = try await js(web, "[window.words[0] || 0, window.words[1] || 0]") as? [Int]
        print("word callbacks", words ?? [])
        XCTAssertGreaterThan(words?.first ?? 0, 0)
        XCTAssertGreaterThan(words?.last ?? 0, 0)
        // 换语速：这一段不重新排到别的段，接着读（状态里还是第 1 段）。
        speaker.setRate(1.5, for: web)
        defer { speaker.setRate(1, for: web) }
        try await Task.sleep(for: .milliseconds(600))
        speaker.togglePause(for: web)
        speaker.jump(to: 3, for: web)
        for _ in 0..<60 {
            seen = try await js(web, "window.seen") as? [String] ?? []
            if seen.last?.hasPrefix("null") == true { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        // 换语速、暂停时读到第几段要看语音有多快（Siri 语音读得快），这里只核对：最后跳到第 3 段，读完。
        let tail = Array(seen.suffix(4))
        XCTAssertEqual(tail.count, 4)
        XCTAssertEqual(Array(tail.suffix(2)), ["reader:3:false", "null:0:false"])
    }

    /// 整条回答的朗读按钮：鼠标在回答上时出现在底下那排按钮的右边，点一下从头读，读的时候点是停止；用户自己的消息上不出。
    func testAnswerButtonSitsAfterTheActionRowAndReadsFromTheTop() async throws {
        try await answerButton(copyMark: #"data-testid="copy-turn-action-button""#)
    }

    /// “复制”没有那个标识时（真实页面 2026-12-08）：按样子认出那一排小按钮，位置一样。
    func testAnswerButtonFindsTheActionRowWithoutTheCopyMark() async throws {
        try await answerButton(copyMark: "")
    }

    private func answerButton(copyMark: String) async throws {
        let web = try await page()
        _ = try await js(web, """
        (() => { const md = document.querySelector('.markdown'), turn = document.createElement('div');
          turn.setAttribute('data-turn-key', 'k1');
          md.replaceWith(turn);
          turn.insertAdjacentHTML('beforeend', '<h4 class="sr-only" data-conversation-role="user">You said:</h4><div><p id="asked">a question without the bubble mark</p>'
            + '<button data-testid="copy-turn-action-button" style="width:20px;height:20px;padding:0">c</button></div>'
            + '<h4 class="sr-only" data-conversation-role="assistant">ChatGPT said:</h4>');
          md.className = 'answer-body';
          turn.appendChild(md);
          turn.insertAdjacentHTML('beforeend', '<div><button id="copy" \(copyMark) style="width:20px;height:20px;padding:0">c</button>'
            + '<button id="share" style="width:20px;height:20px;padding:0">s</button></div>');
          return true; })()
        """)
        let probe = """
        (() => { const b = document.getElementById('cc-read-answer'), s = document.getElementById('share').getBoundingClientRect(), r = b.getBoundingClientRect();
          return [b.style.display, String(Math.round(r.left - s.right)), String(Math.abs((r.top + r.bottom) / 2 - (s.top + s.bottom) / 2) < 3), b.textContent]; })()
        """
        // 鼠标在自己的提问上：按钮不跟着提问走，过一会儿留在最后一条回答那里（读完还能再点一次）。
        _ = try await js(web, "document.getElementById('share').scrollIntoView({ block: 'center' }); document.getElementById('asked').dispatchEvent(new MouseEvent('mousemove', { bubbles: true })); true")
        try await Task.sleep(for: .milliseconds(900))
        var state = try await js(web, probe) as? [String]
        XCTAssertEqual(state, ["block", "6", "true", "▶"])
        _ = try await js(web, "document.getElementById('share').scrollIntoView({ block: 'center' }); document.getElementById('end').dispatchEvent(new MouseEvent('mousemove', { bubbles: true })); true")
        state = try await js(web, probe) as? [String]
        XCTAssertEqual(state, ["block", "6", "true", "▶"])
        try await click(web, "#cc-read-answer")
        XCTAssertEqual(inbox.messages.first?["type"] as? String, "readerStart")
        let eager = try await js(web, "document.getElementById('cc-read-answer').textContent") as? String
        XCTAssertEqual(eager, "■")
        // 这一轮里没有标记的提问也在交出去的各段里，但从回答的第一段读起。
        XCTAssertEqual(inbox.messages.first?["index"] as? Int, 1)
        XCTAssertEqual(inbox.messages.first?["segments"] as? [String], ["a question without the bubble mark"] + Self.all)
        _ = try await js(web, "window.__ccReaderState({ mode: 'reader', index: 1, count: 10, paused: false, rate: '1\\u00D7' }); true")
        state = try await js(web, probe) as? [String]
        XCTAssertEqual(state?.last, "■")
        try await click(web, "#cc-read-answer")
        XCTAssertEqual(inbox.messages.first?["type"] as? String, "readerStop")
    }

    private func blank() async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 200), configuration: config)
        web.loadHTMLString("<html><body></body></html>", baseURL: nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(30)) }
        return web
    }

    /// 暂停着换语速：不出声、还是暂停，停在这一段；点继续才用新语速接着读。
    func testRateChangeWhilePausedStaysPaused() async throws {
        let web = try await blank()
        _ = try await js(web, "window.seen = []; window.__ccReaderState = (s) => window.seen.push(s.mode + ':' + s.index + ':' + s.paused + ':' + s.rate); true")
        let speaker = BlockSpeaker.shared
        speaker.volume = 0
        defer { speaker.stop(); speaker.setRate(1, for: web); speaker.volume = 1 }
        speaker.read(["今天的天气非常好，我们一起去公园散步，然后顺便买一些水果和蔬菜回来做晚饭吧。", "Two."], from: 0, for: web)
        try await Task.sleep(for: .milliseconds(500))
        speaker.togglePause(for: web)
        speaker.setRate(1.5, for: web)
        try await Task.sleep(for: .milliseconds(1500))
        var seen = try await js(web, "window.seen") as? [String] ?? []
        XCTAssertEqual(seen.last, "reader:0:true:1.5×")
        speaker.togglePause(for: web)
        for _ in 0..<80 {
            seen = try await js(web, "window.seen") as? [String] ?? []
            if seen.last?.hasPrefix("null") == true { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTAssertEqual(Array(seen.suffix(3)), ["reader:0:false:1.5×", "reader:1:false:1.5×", "null:0:false:1.5×"])
    }

    /// 点控制条的停止：只读一块时，让路的官方朗读从原处继续；读整条回答时不接。
    func testStopResumesReadAloudAfterASingleBlockOnly() async throws {
        let web = try await blank()
        _ = try await web.evaluateJavaScript("window.holds = []; window[Symbol.for('cc.readAloudHold')] = (w) => { window.holds.push(w); }; true", in: nil, contentWorld: .page)
        let speaker = BlockSpeaker.shared
        speaker.volume = 0
        defer { speaker.stop(); speaker.volume = 1 }
        speaker.read(["One two three four five six seven."], from: 0, for: web, resumeAtEnd: true)
        speaker.userStop(for: web)
        speaker.read(["One two three four five six seven."], from: 0, for: web)
        speaker.userStop(for: web)
        try await Task.sleep(for: .milliseconds(300))
        let holds = try await web.evaluateJavaScript("window.holds", in: nil, contentWorld: .page) as? [String]
        XCTAssertEqual(holds, ["hold", "resume", "hold", "drop"])
    }

    /// 系统朗读服务的替身：测试决定“在不在读、控制器在不在”，不出声、不写系统设置。
    private final class FakeSystemSpeech {
        var speaking = false
        var controller = false
    }

    /// 走系统控制器那条路读两句，记下 Swift 发给页面的每个状态（mode:handedOver）。
    private func handOver(_ web: WKWebView, _ fake: FakeSystemSpeech) async throws -> BlockSpeaker {
        _ = try await js(web, "window.seen = []; window.__ccReaderState = (s) => window.seen.push(s.mode + ':' + s.handedOver); true")
        let speaker = BlockSpeaker.shared
        speaker.followSystemSpeech = true
        speaker.systemSpeechStub = { (fake.speaking, fake.controller) }
        speaker.read(["One two three.", "Four five six."], from: 0, for: web)
        return speaker
    }

    private func states(_ web: WKWebView, until last: String, seconds: Double = 3) async throws -> [String] {
        var seen: [String] = []
        for _ in 0..<Int(seconds * 20) {
            seen = try await js(web, "window.seen") as? [String] ?? []
            if seen.last == last { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        return seen
    }

    private func reset(_ speaker: BlockSpeaker) {
        speaker.stop()
        speaker.systemSpeechStub = nil
        speaker.followSystemSpeech = nil
        speaker.volume = 1
    }

    /// 审查 PR #61：系统控制器那边自然读完后，告诉页面的不再是“交出去了”；下一次用应用自己的语音读照常出控制条。
    func testSystemControllerFinishingEndsTheHandOver() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = try await handOver(web, fake)
        defer { reset(speaker) }
        fake.speaking = true
        fake.controller = true
        try await Task.sleep(for: .milliseconds(300))
        fake.speaking = false
        // 没点过控制器：第一句读完，马上接第二句。
        var seen = try await states(web, until: "null:false", seconds: 0.4)
        XCTAssertEqual(seen, ["null:true", "null:true"])
        fake.speaking = true
        try await Task.sleep(for: .milliseconds(300))
        fake.speaking = false
        fake.controller = false
        seen = try await states(web, until: "null:false")
        XCTAssertEqual(seen, ["null:true", "null:true", "null:false"])
        speaker.followSystemSpeech = false
        speaker.volume = 0
        speaker.read(["One two three."], from: 0, for: web)
        seen = try await states(web, until: "reader:false")
        XCTAssertEqual(Array(seen.prefix(4)), ["null:true", "null:true", "null:false", "reader:false"])
    }

    /// 审查 PR #61：在系统控制器上暂停再停止，和点应用的停止一样，最后告诉页面的都是“没在读、没交出去”。
    func testStoppingAHandOverEndsIt() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = try await handOver(web, fake)
        defer { reset(speaker) }
        fake.speaking = true
        fake.controller = true
        try await Task.sleep(for: .milliseconds(300))
        speaker.noteControllerClick(.unknown)
        fake.speaking = false
        try await Task.sleep(for: .milliseconds(400))
        var seen = try await js(web, "window.seen") as? [String]
        XCTAssertEqual(seen, ["null:true"], "暂停着：还是交出去的")
        fake.controller = false
        seen = try await states(web, until: "null:false")
        XCTAssertEqual(seen, ["null:true", "null:false"])
        // 应用自己的停止（控制条或关掉标签页）。
        _ = try await handOver(web, fake)
        fake.speaking = true
        fake.controller = true
        try await Task.sleep(for: .milliseconds(200))
        speaker.userStop(for: web)
        seen = try await states(web, until: "null:false")
        XCTAssertEqual(seen, ["null:true", "null:false"])
    }

    /// 用户 12-15：系统语音读的时候没有高亮。一句一句交给系统，没点控制器就接下一句；在控制器上暂停再继续，接着读完这一句。
    func testPausingOnTheSystemControllerThenContinuingGoesOn() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = try await handOver(web, fake)
        defer { reset(speaker) }
        fake.speaking = true
        fake.controller = true
        try await Task.sleep(for: .milliseconds(300))
        speaker.noteControllerClick(.unknown)
        fake.speaking = false
        try await Task.sleep(for: .milliseconds(1200))
        speaker.noteControllerClick(.unknown)
        fake.speaking = true
        try await Task.sleep(for: .milliseconds(900))
        var seen = try await js(web, "window.seen") as? [String]
        XCTAssertEqual(seen, ["null:true"], "还是第一句")
        XCTAssertEqual(speaker.selectionView.string, "One two three.")
        fake.speaking = false
        seen = try await states(web, until: "null:false", seconds: 0.4)
        XCTAssertEqual(seen, ["null:true", "null:true"])
        XCTAssertEqual(speaker.selectionView.string, "Four five six.")
    }

    /// 审查 PR #62：第一句还没有语速估计时按系统的朗读快捷键（⌥Esc）停止，不能接着读下一句。点控制器的停止也一样。
    func testStoppingInTheFirstSentenceDoesNotGoOn() async throws {
        for click in [false, true] {
            let web = try await blank()
            let fake = FakeSystemSpeech()
            let speaker = try await handOver(web, fake)
            defer { reset(speaker) }
            fake.speaking = true
            fake.controller = true
            try await Task.sleep(for: .milliseconds(300))
            if click { speaker.noteControllerClick(.stop) } else { speaker.noteStopRequest() }
            fake.speaking = false
            let seen = try await states(web, until: "null:false")
            XCTAssertEqual(seen, ["null:true", "null:false"], click ? "点停止" : "快捷键")
            XCTAssertFalse(speaker.watchingController)
        }
    }

    /// 停止正好落在两句之间：系统那边没有可停的，下一句已经交出去、读起来了，由应用来停。
    func testStoppingBetweenSentencesStopsTheNextOne() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = try await handOver(web, fake)
        defer { reset(speaker) }
        fake.speaking = true
        fake.controller = true
        try await Task.sleep(for: .milliseconds(300))
        fake.speaking = false
        _ = try await states(web, until: "never", seconds: 0.2)
        XCTAssertEqual(speaker.selectionView.string, "Four five six.")
        speaker.noteStopRequest()
        fake.speaking = true
        let seen = try await states(web, until: "null:false")
        XCTAssertEqual(seen, ["null:true", "null:true", "null:false"])
    }

    /// 审查 PR #62：快读完时调语速（语速按钮，再选菜单里的一项）或点继续，这一句读完以后照样接下一句。
    func testChangingTheRateOrContinuingNearTheEndGoesOn() async throws {
        for resume in [false, true] {
            let web = try await blank()
            let fake = FakeSystemSpeech()
            let speaker = try await handOver(web, fake)
            defer { reset(speaker) }
            fake.speaking = true
            fake.controller = true
            try await Task.sleep(for: .milliseconds(300))
            if resume {
                speaker.noteControllerClick(.pause)
                fake.speaking = false
                try await Task.sleep(for: .milliseconds(800))
                speaker.noteControllerClick(.pause)
                fake.speaking = true
            } else {
                speaker.noteControllerClick(.rate)
                speaker.noteControllerClick(.outside)
            }
            try await Task.sleep(for: .milliseconds(200))
            fake.speaking = false
            _ = try await states(web, until: "never", seconds: 0.3)
            let seen = try await js(web, "window.seen") as? [String]
            XCTAssertEqual(seen, ["null:true", "null:true"], resume ? "继续" : "语速")
            XCTAssertEqual(speaker.selectionView.string, "Four five six.")
        }
    }

    /// 审查 PR #62：系统控制器没出现、退回应用自己读以后，不再看鼠标和快捷键。
    func testFallingBackStopsWatchingTheController() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = try await handOver(web, fake)
        defer { reset(speaker) }
        XCTAssertTrue(speaker.watchingController)
        fake.speaking = true
        let seen = try await states(web, until: "reader:false")
        XCTAssertEqual(seen, ["null:true", "reader:false"])
        XCTAssertFalse(speaker.watchingController)
    }

    func testControllerPartsAreRecognisedOnlyInTheMeasuredLayout() {
        let size = CGSize(width: 864, height: 1027)
        func part(_ x: Double, _ y: Double, _ size: CGSize = size, rightToLeft: Bool = false) -> BlockSpeaker.ControllerPart {
            BlockSpeaker.controllerPart(at: CGPoint(x: x, y: y), in: size, rightToLeft: rightToLeft)
        }
        XCTAssertEqual([part(559, 792), part(604, 792), part(657, 792), part(711, 792), part(763, 792), part(813, 792)],
                       [.rate, .other, .pause, .stop, .other, .other])
        XCTAssertEqual(part(690, 750), .other, "面板上面的应用名")
        XCTAssertEqual(part(560, 600), .outside)
        XCTAssertEqual(part(711, 792, CGSize(width: 900, height: 1027)), .unknown)
        XCTAssertEqual(part(711, 792, rightToLeft: true), .unknown)
    }

    func testSpeechHotKeyFollowsTheSystemSetting() {
        let standard = BlockSpeaker.speechHotKey([:])
        XCTAssertEqual(standard?.key, 53)
        XCTAssertEqual(standard?.flags, .maskAlternate)
        let custom = BlockSpeaker.speechHotKey(["SpokenUIUseSpeakingHotKeyFlag": 1, "SpokenUIUseSpeakingHotKeyCombo": 0x1100 + 1])
        XCTAssertEqual(custom?.key, 1)
        XCTAssertEqual(custom?.flags, [.maskCommand, .maskControl])
        XCTAssertNil(BlockSpeaker.speechHotKey(["SpokenUIUseSpeakingHotKeyFlag": 0]))
    }

    /// 真的在后台线程问一会儿（不按任何键，问的是键盘上没有的键）：不崩，也不误报。
    func testWatchingAKeyRunsInTheBackground() async throws {
        var presses = 0
        let timer = BlockSpeaker.watch(key: 127, flags: []) { presses += 1 }
        try await Task.sleep(for: .milliseconds(300))
        timer.cancel()
        XCTAssertEqual(presses, 0)
    }

    /// 用户 12-17：系统语音读着读着自己停了。中文回答里的英文短句读得比按字数估的快得多，原来当成“被人停了”。
    /// 没点控制器、没按快捷键，一句读得再快也接下一句。
    func testASentenceReadMuchFasterThanTheOthersGoesOn() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = BlockSpeaker.shared
        speaker.followSystemSpeech = true
        speaker.systemSpeechStub = { (fake.speaking, fake.controller) }
        defer { reset(speaker) }
        let slow = "This sentence is read slowly.", fast = String(repeating: "Words that go by very fast. ", count: 4), last = "The last one."
        speaker.read([slow, fast, last], from: 0, for: web)
        fake.speaking = true
        fake.controller = true
        try await Task.sleep(for: .milliseconds(1500))
        fake.speaking = false
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(speaker.selectionView.string, fast.trimmingCharacters(in: .whitespaces))
        fake.speaking = true
        try await Task.sleep(for: .milliseconds(300))
        fake.speaking = false
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(speaker.selectionView.string, last, "控制器还在：不等它消失，直接接下一句")
        fake.controller = false
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(speaker.selectionView.string, last, "没有当成被停下")
    }

    func testHandedOverVerdict() {
        typealias V = BlockSpeaker.SelectionVerdict
        XCTAssertEqual(BlockSpeaker.handedOverVerdict(controller: true, clicked: false), V.finished)
        XCTAssertEqual(BlockSpeaker.handedOverVerdict(controller: false, clicked: false), V.finished)
        XCTAssertEqual(BlockSpeaker.handedOverVerdict(controller: true, clicked: true), V.wait, "点了暂停：等")
        XCTAssertEqual(BlockSpeaker.handedOverVerdict(controller: false, clicked: true), V.stopped)
    }

    /// 交给系统控制器时页面不出控制条，但标出正在读的句子；回答底下的按钮是停止。
    func testHandedOverReadingIsHighlightedWithoutTheBar() async throws {
        let web = try await page()
        let started = try await readFrom(web, "title")
        XCTAssertTrue(started)
        let seen = try await js(web, """
        (() => {
          const text = (name) => Array.from(CSS.highlights.get(name) || []).map(r => r.toString().replace(/\\s+/g, ' ').trim()).join('|');
          const say = (index, handedOver) => window.__ccReaderState({ mode: null, index, count: 9, paused: false, rate: '1×', handedOver });
          const out = [];
          say(1, true); window.__ccReaderWord(1, 0, 20);
          out.push(text('cc-reading'), text('cc-reading-word'));
          say(2, true); out.push(text('cc-reading'), text('cc-reading-word'));
          out.push(document.getElementById('cc-reader-bar').style.display, document.getElementById('cc-read-answer').getAttribute('aria-label'));
          say(0, false); out.push(text('cc-reading'));
          return out;
        })()
        """) as? [String]
        XCTAssertEqual(seen, ["First sentence here.", "First sentence here.", "Second bold sentence here.", "", "none", "Stop reading", ""])
    }

    /// 审查 PR #61：交给系统以后一直没开始读（1.5 秒），当读完处理，也要告诉页面“没交出去”。
    func testAHandOverThatNeverStartsEndsIt() async throws {
        let web = try await blank()
        let fake = FakeSystemSpeech()
        let speaker = try await handOver(web, fake)
        defer { reset(speaker) }
        let seen = try await states(web, until: "null:false", seconds: 4)
        XCTAssertEqual(seen, ["null:true", "null:false"])
    }

    /// 审查 2026-12-14：停下以后，交给系统朗读服务的那份正文不留在内存里。
    func testStopDropsTheTextHeldForTheSystemSpeechService() async throws {
        let web = try await blank()
        let speaker = BlockSpeaker.shared
        speaker.volume = 0
        defer { speaker.stop(); speaker.volume = 1 }
        speaker.read(["One two three."], from: 0, for: web)
        speaker.selectionView.string = "One two three."
        speaker.userStop(for: web)
        XCTAssertEqual(speaker.selectionView.string, "")
    }
}
