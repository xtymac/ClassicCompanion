import XCTest
import WebKit
@testable import ClassicCompanion

/// 播放键脚本（AdapterScripts.readAloudReleaseMediaKeyUserScript）在真实 WebKit 里的三条路径。
/// 网页视图不放进窗口，不加载任何音频、不出声、不联网：没有音源的 audio 调 play() 之后也算“在播”，暂停时照样有 pause 事件。
/// “系统暂停”（播放键、控制中心）用脚本装上之前留下的原始 pause() 代替：和它一样，不经过页面能调到的 pause()。
/// 假页面像官方页面一样只记下自己收到的 pause 事件。
@MainActor
final class ReadAloudMediaKeyScriptTests: XCTestCase {
    private func page() async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        for source in ["window.systemPause = HTMLMediaElement.prototype.pause;", AdapterScripts.readAloudReleaseMediaKeyUserScript] {
            config.userContentController.addUserScript(WKUserScript(
                source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        web.loadHTMLString("<html><body></body></html>", baseURL: URL(string: "https://chatgpt.com/"))
        for _ in 0..<150 {
            if !web.isLoading, (try? await js(web, "document.readyState")) as? String == "complete" { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        _ = try await js(web, """
        window.t = { pauses: 0, make(connected) {
          const a = new Audio();
          if (connected) document.body.appendChild(a);
          a.addEventListener('pause', () => { this.pauses += 1; });
          this.a = a; return true;
        } }; true
        """)
        return web
    }

    private func js(_ web: WKWebView, _ script: String) async throws -> Any? {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(script, in: nil, in: .page) { result in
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

    private func wait(_ web: WKWebView, _ condition: String) async throws -> Bool {
        for _ in 0..<100 {
            if (try await js(web, condition)) as? Bool == true { return true }
            try await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    /// 朗读速度：设了以后，朗读用的播放器（不在文档里）开始播放时用它，页面改回去也再设上；文档里的播放器不碰。
    func testRateAppliesToTheDetachedPlayerOnly() async throws {
        let web = try await page()
        let set = try await js(web, "window[Symbol.for('cc.readAloudRate')](1.5)") as? Bool
        XCTAssertEqual(set, true)
        _ = try await js(web, "t.make(false); t.a.play().catch(() => {}); true")
        let rates = try await js(web, "[t.a.playbackRate, t.a.defaultPlaybackRate]") as? [Double]
        XCTAssertEqual(rates, [1.5, 1.5])
        _ = try await js(web, "t.a.playbackRate = 1; true")
        let back = try await wait(web, "t.a.playbackRate === 1.5")
        XCTAssertTrue(back, "页面改回 1 倍以后没有再设上")
        // 正在用的播放器：换速度马上生效；换回 1 倍也生效。
        _ = try await js(web, "window[Symbol.for('cc.readAloudRate')](2)")
        let now = try await js(web, "t.a.playbackRate") as? Double
        XCTAssertEqual(now, 2)
        _ = try await js(web, "window[Symbol.for('cc.readAloudRate')](1)")
        let one = try await js(web, "t.a.playbackRate") as? Double
        XCTAssertEqual(one, 1)
        let refused = try await js(web, "window[Symbol.for('cc.readAloudRate')](9)") as? Bool
        XCTAssertEqual(refused, false)
        _ = try await js(web, "window[Symbol.for('cc.readAloudRate')](1.5); t.make(true); t.a.play().catch(() => {}); true")
        let inDocument = try await js(web, "t.a.playbackRate") as? Double
        XCTAssertEqual(inDocument, 1)
    }

    /// 朗读出声时 html 上有 data-cc-read-aloud（速度按钮看它），停了就拿掉；文档里的播放器不算。
    func testSoundingAttributeFollowsTheDetachedPlayer() async throws {
        let web = try await page()
        _ = try await js(web, "t.make(false); t.a.play().catch(() => {}); t.a.dispatchEvent(new Event('playing')); true")
        let on = try await js(web, "document.documentElement.getAttribute('data-cc-read-aloud')") as? String
        XCTAssertEqual(on, "playing")
        // 小控制条的暂停：页面收不到 pause，状态是 paused；再点一次接着播。
        let toggled = try await js(web, "window[Symbol.for('cc.readAloudToggle')]()") as? Bool
        XCTAssertEqual(toggled, true)
        let paused = try await wait(web, "document.documentElement.getAttribute('data-cc-read-aloud') === 'paused'")
        XCTAssertTrue(paused)
        let state = try await js(web, "[t.a.paused, t.pauses === 0]") as? [Bool]
        XCTAssertEqual(state, [true, true])
        _ = try await js(web, "window[Symbol.for('cc.readAloudToggle')]()")
        let resumed = try await js(web, "t.a.paused") as? Bool
        XCTAssertEqual(resumed, false)
        _ = try await js(web, "t.a.dispatchEvent(new Event('ended')); true")
        let off = try await js(web, "document.documentElement.hasAttribute('data-cc-read-aloud')") as? Bool
        XCTAssertEqual(off, false)
        _ = try await js(web, "t.make(true); t.a.play().catch(() => {}); t.a.dispatchEvent(new Event('playing')); true")
        let inDocument = try await js(web, "document.documentElement.hasAttribute('data-cc-read-aloud')") as? Bool
        XCTAssertEqual(inDocument, false)
    }

    /// 页面 play() 之后马上 pause()：先排队的 play 事件比 pause 事件早到，页面仍要收到 pause，播放器静音让出播放键。
    func testPagePauseRightAfterPlayReachesPageAndMutes() async throws {
        let web = try await page()
        _ = try await js(web, "t.make(false); t.a.play().catch(() => {}); t.a.pause(); true")
        let got = try await wait(web, "t.pauses === 1")
        XCTAssertTrue(got, "页面没有收到自己要求的 pause")
        let muted = try await js(web, "t.a.muted") as? Bool
        XCTAssertEqual(muted, true)
    }

    /// 页面 play()、pause()、再 play()：中间那次 pause 照常送到页面，但播放器已经又在播，不能静音。
    func testPagePauseFollowedByPlayIsNotMuted() async throws {
        let web = try await page()
        _ = try await js(web, "t.make(false); t.a.play().catch(() => {}); t.a.pause(); t.a.play().catch(() => {}); true")
        let got = try await wait(web, "t.pauses === 1")
        XCTAssertTrue(got, "页面没有收到自己要求的 pause")
        let state = try await js(web, "[t.a.paused, t.a.muted]") as? [Bool]
        XCTAssertEqual(state, [false, false])
    }

    /// 朗读（不在文档里的 audio）被系统暂停：页面看不到 pause，不静音；页面之后自己停止时才静音。
    func testSystemPauseOfDetachedAudioIsHiddenFromPage() async throws {
        let web = try await page()
        _ = try await js(web, "t.make(false); t.a.play().catch(() => {}); true")
        try await Task.sleep(for: .milliseconds(100))
        _ = try await js(web, "t.a.addEventListener('pause', () => { t.seen = true; }, true); systemPause.call(t.a); true")
        try await Task.sleep(for: .milliseconds(300))
        let state = try await js(web, "[t.a.paused, t.pauses === 0, !t.seen, t.a.muted]") as? [Bool]
        XCTAssertEqual(state, [true, true, true, false])
        _ = try await js(web, "t.a.pause(); true")
        let muted = try await js(web, "t.a.muted") as? Bool
        XCTAssertEqual(muted, true)
    }

    /// 给代码块、表格的朗读让路：暂停页面看不到，继续后又在播；让路期间页面自己停止，就不再继续。
    func testHoldPausesWithoutThePageSeeingAndResumeContinues() async throws {
        let web = try await page()
        let none = try await js(web, "window[Symbol.for('cc.readAloudHold')]('hold')") as? Bool
        XCTAssertEqual(none, false, "没有在播的朗读时不该让路")
        _ = try await js(web, "t.make(false); t.a.play().catch(() => {}); true")
        try await Task.sleep(for: .milliseconds(100))
        let held = try await js(web, "window[Symbol.for('cc.readAloudHold')]('hold')") as? Bool
        XCTAssertEqual(held, true)
        try await Task.sleep(for: .milliseconds(300))
        let paused = try await js(web, "[t.a.paused, t.pauses === 0, t.a.muted]") as? [Bool]
        XCTAssertEqual(paused, [true, true, false])
        let resumed = try await js(web, "window[Symbol.for('cc.readAloudHold')]('resume')") as? Bool
        XCTAssertEqual(resumed, true)
        let playing = try await js(web, "[t.a.paused, t.a.muted]") as? [Bool]
        XCTAssertEqual(playing, [false, false])

        _ = try await js(web, "window[Symbol.for('cc.readAloudHold')]('hold'); t.a.pause(); true")
        let again = try await js(web, "window[Symbol.for('cc.readAloudHold')]('resume')") as? Bool
        XCTAssertEqual(again, false, "页面自己停止以后不该再继续")
        let stopped = try await js(web, "t.a.paused") as? Bool
        XCTAssertEqual(stopped, true)

        _ = try await js(web, "t.a.play().catch(() => {}); true")
        try await Task.sleep(for: .milliseconds(100))
        let dropped = try await js(web, "window[Symbol.for('cc.readAloudHold')]('hold'); window[Symbol.for('cc.readAloudHold')]('drop')") as? Bool
        XCTAssertEqual(dropped, false)
        let later = try await js(web, "window[Symbol.for('cc.readAloudHold')]('resume')") as? Bool
        XCTAssertEqual(later, false, "忘掉以后不该再继续")
    }

    /// 文档里的普通 audio 被系统暂停：pause 照常送到页面，脚本不静音。
    func testSystemPauseOfAudioInDocumentReachesPage() async throws {
        let web = try await page()
        _ = try await js(web, "t.make(true); t.a.play().catch(() => {}); true")
        try await Task.sleep(for: .milliseconds(100))
        _ = try await js(web, "systemPause.call(t.a); true")
        let got = try await wait(web, "t.pauses === 1")
        XCTAssertTrue(got, "普通音频的 pause 没有送到页面")
        let muted = try await js(web, "t.a.muted") as? Bool
        XCTAssertEqual(muted, false)
    }

    /// 关了又开网页增强（脚本拿掉再装上）时朗读还在播：新装的脚本把这个播放器接回来，控制条的状态和速度都能再设上。
    func testReinstallPicksUpThePlayingReadAloud() async throws {
        let web = try await page()
        _ = try await js(web, "window[Symbol.for('cc.readAloudRate')](1.5); t.make(false); t.a.play().catch(() => {}); t.a.dispatchEvent(new Event('playing')); true")
        var state = try await js(web, "[document.documentElement.getAttribute('data-cc-read-aloud'), t.a.playbackRate]") as? [Any]
        XCTAssertEqual(state?.first as? String, "playing")
        XCTAssertEqual(state?.last as? Double, 1.5)
        _ = try await js(web, "window[Symbol.for('cc.readAloudReleaseMediaKey')](); true")
        state = try await js(web, "[document.documentElement.hasAttribute('data-cc-read-aloud'), t.a.playbackRate]") as? [Any]
        XCTAssertEqual(state?.first as? Bool, false)
        XCTAssertEqual(state?.last as? Double, 1)
        _ = try await js(web, AdapterScripts.readAloudReleaseMediaKeyUserScript + "; true")
        _ = try await js(web, "window[Symbol.for('cc.readAloudRate')](1.5)")
        state = try await js(web, "[document.documentElement.getAttribute('data-cc-read-aloud'), t.a.playbackRate]") as? [Any]
        XCTAssertEqual(state?.first as? String, "playing")
        XCTAssertEqual(state?.last as? Double, 1.5)
        // 接回来的播放器照样能暂停、继续。
        let toggled = try await js(web, "window[Symbol.for('cc.readAloudToggle')]()") as? Bool
        XCTAssertEqual(toggled, true)
        let paused = try await wait(web, "document.documentElement.getAttribute('data-cc-read-aloud') === 'paused'")
        XCTAssertTrue(paused)
    }
}
