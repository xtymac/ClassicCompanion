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
}
