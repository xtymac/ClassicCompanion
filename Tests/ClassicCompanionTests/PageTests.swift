import Carbon.HIToolbox
import SwiftUI
import XCTest
import WebKit
@testable import ClassicCompanion

@MainActor
final class PageTests: XCTestCase {
    private final class Recorder: NSObject, WKScriptMessageHandler {
        var types: [String] = []
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any], let type = body["type"] as? String { types.append(type) }
        }
    }

    private func page(_ html: String, recorder: Recorder? = nil, path: String = "/",
                      origin: String = "https://chatgpt.com") async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if let recorder { config.userContentController.add(recorder, contentWorld: .defaultClient, name: "cc") }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 720, height: 520), configuration: config)
        web.loadHTMLString(html, baseURL: URL(string: origin + path))
        for _ in 0..<100 {
            if !web.isLoading, (try? await js(web, "document.readyState")) as? String == "complete" { return web }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Fixture did not load")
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

    private func asyncJS(_ web: WKWebView, _ body: String) async throws -> Any? {
        try await web.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .defaultClient)
    }

    private let fixture = """
    <html><body><div id="shell">
    <aside id="history"><a href="/c/private">PRIVATE HISTORY</a></aside>
    <div><button aria-label="Show sidebar" id="toggle">Sidebar</button>
    <main id="chat"><p>Current conversation</p><span hidden id="hidden">Hidden content</span></main>
    <form><textarea name="prompt" id="composer"></textarea></form></div></div></body></html>
    """

    // 输入法组词或候选中按 Esc：只取消输入法状态，不得请求隐藏窗口，也不得让网页弹层收到这次 Esc（0219：图片预览被一起关掉）。
    // WebKit 可能在 compositionend 之后才派发 keyCode 229 的 keydown。
    func testEscapeDuringIMECompositionNeverReachesPageOrHidesWindow() async throws {
        let recorder = Recorder()
        let web = try await page(fixture, recorder: recorder)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, """
            // 模拟官方弹层：在 document 捕获阶段监听 Esc（与 Radix 相同）
            document.addEventListener('keydown', e => { if (e.key === 'Escape' || e.code === 'Escape') window.__pageSeen = (window.__pageSeen || 0) + 1; }, true);
            const t = document.getElementById('composer'); t.focus(); t.value = 'SECRET-DRAFT';
            t.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: 'SECRET-IME' }));
            t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', isComposing: true, bubbles: true, cancelable: true }));
            t.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '' }));
            t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Process', code: 'Escape', keyCode: 229, bubbles: true, cancelable: true }));
            t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 229, bubbles: true, cancelable: true }));
            true
            """)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(recorder.types.contains("escape"), "组词中的 Esc 不得隐藏窗口")
        let seenDuringIME = try await js(web, "window.__pageSeen || 0") as? Int
        XCTAssertEqual(seenDuringIME, 0, "输入法用掉的 Esc 不得传给网页")
        // 组词结束后的普通 Esc：网页照常收到，并按设置请求隐藏
        _ = try await js(web, "document.getElementById('composer').dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true })); true")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.types.filter { $0 == "escape" }.count, 1)
        let seenAfter = try await js(web, "window.__pageSeen || 0") as? Int
        XCTAssertEqual(seenAfter, 1)
        _ = try await js(web, "window.dispatchEvent(new Event('resize')); true")
        try await Task.sleep(for: .milliseconds(900))
        let trace = try await js(web, "JSON.stringify(window.__ccEscLog)") as? String ?? ""
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(trace.utf8)) as? [[String: Any]])
        let keyed = entries.filter { ["esc", "comp-start", "comp-end"].contains($0["kind"] as? String ?? "") }
        XCTAssertEqual(keyed.map { $0["kind"] as? String }, ["comp-start", "esc", "comp-end", "esc", "esc", "esc"], "重复注入不重复记录")
        XCTAssertEqual(keyed.compactMap { $0["action"] as? String }, ["ime-swallowed", "ime-swallowed", "ime-swallowed", "hide-request"])
        XCTAssertEqual(keyed.first?["target"] as? String, "composer")
        XCTAssertNotNil(keyed.last?["after"], "600ms 后补记关闭结果")
        let resize = entries.filter { ($0["kind"] as? String)?.hasPrefix("resize") == true }
        XCTAssertEqual(resize.map { $0["kind"] as? String }, ["resize-start", "resize-end"])
        XCTAssertTrue(["end", "unfocused"].contains(resize.last?["caret"] as? String ?? ""), "光标只记类别")
        XCTAssertFalse(trace.contains("SECRET"), "轨迹不含输入内容")
    }

    // 0219 实测：官方输入框把每次 Esc 都标记为已处理，导致普通聊天状态 Esc 无反应。
    func testComposerEscapeHandledByPageHidesOnlyWhenNothingIsOpen() async throws {
        let recorder = Recorder()
        let web = try await page(fixture, recorder: recorder)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        func escapes() -> Int { recorder.types.filter { $0 == "escape" }.count }
        _ = try await js(web, """
            const t = document.getElementById('composer'); t.focus();
            t.addEventListener('keydown', e => { if (e.key === 'Escape') e.preventDefault(); });
            t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true }));
            true
            """)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(escapes(), 1, "输入框中、没有任何弹层时，网页标记已处理的 Esc 仍按设置隐藏窗口")
        // 菜单打开时（网页用 Esc 关闭它）不隐藏窗口
        _ = try await js(web, """
            document.body.insertAdjacentHTML('beforeend', '<div role="menu" id="menu" style="position:fixed;top:0;left:0;width:50px;height:50px">m</div>');
            document.getElementById('composer').dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true }));
            true
            """)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(escapes(), 1)
        // 生成回答期间不隐藏
        _ = try await js(web, """
            document.getElementById('menu').remove();
            document.body.insertAdjacentHTML('beforeend', '<button data-testid="stop-button" id="stop">stop</button>');
            document.getElementById('composer').dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true }));
            true
            """)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(escapes(), 1)
        // 网页在输入框以外处理的 Esc 仍归网页
        _ = try await js(web, """
            document.getElementById('stop').remove();
            const b = document.getElementById('toggle'); b.addEventListener('keydown', e => e.preventDefault());
            b.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true }));
            true
            """)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(escapes(), 1)
    }

    // K10：登录页面没有消息选择器；关闭预览前后的滚动位置要靠结构找到滚动区，且输入法 Esc 要记下预览是否开着。
    /// 把小窗拉到 900 及以上就切到完整模式，窗口保持拖到的大小（用户决定，2026-11-05）。
    func testDraggingQuickWideEntersFullAndKeepsSize() throws {
        let controller = ChatWindowController(webView: WKWebView(), toolbar: EmptyView(), diagnostics: Diagnostics())
        defer { controller.window?.orderOut(nil) }
        let window = try XCTUnwrap(controller.window)
        var shown: [ChatWindowController.Mode] = []
        controller.onWillShow = { mode in shown.append(mode) }
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: window))

        window.setFrame(NSRect(x: 100, y: 100, width: 899, height: 700), display: false)
        controller.enterFullIfDraggedWide()
        XCTAssertEqual(controller.mode, .quick, "不到 900 不切换")
        XCTAssertEqual(shown, [])

        window.setFrame(NSRect(x: 100, y: 100, width: 900, height: 700), display: false)
        XCTAssertEqual(controller.mode, .quick, "不是手动拖动（切模式动画、绿色按钮、系统平铺）不切换")
        controller.enterFullIfDraggedWide()
        XCTAssertEqual(controller.mode, .full)
        XCTAssertEqual(shown, [.full])
        XCTAssertEqual(window.frame.size, NSSize(width: 900, height: 700), "不跳到 1100×800")
    }

    /// 用户：完整模式拖动窗口时按 ⌃⌘F，切到小窗后立刻被当成“拉大”切回完整模式，窗口却是小窗大小。
    func testDragStartedInFullNeverSwitchesAfterGoingQuick() throws {
        let controller = ChatWindowController(webView: WKWebView(), toolbar: EmptyView(), diagnostics: Diagnostics())
        defer { controller.window?.orderOut(nil) }
        let window = try XCTUnwrap(controller.window)
        controller.show(mode: .full)
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: window))
        controller.show(mode: .quick)
        window.setFrame(NSRect(x: 100, y: 100, width: 1000, height: 700), display: false)
        controller.enterFullIfDraggedWide()
        XCTAssertEqual(controller.mode, .quick)
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
    }

    /// 切回小窗的缩放动画也算 live resize，起点宽度超过 900 时不能被当成“拉大”。
    func testShrinkingAnimationToQuickStaysQuick() throws {
        let controller = ChatWindowController(webView: WKWebView(), toolbar: EmptyView(), diagnostics: Diagnostics())
        defer { controller.window?.orderOut(nil) }
        controller.show(mode: .full)
        controller.show(mode: .quick)
        XCTAssertEqual(controller.mode, .quick)
        XCTAssertEqual(controller.window?.frame.size, ChatWindowController.quickSize)
    }

    /// 用户 2026-12-07：小窗被系统平铺拉宽成完整模式，拖离屏幕边后系统还原成小窗大小，按钮还当它是完整窗口、要点两次。
    /// 回到拉宽前的大小时模式跟着回到小窗，窗口不动。
    func testSystemRestoreAfterWideningReturnsToQuick() throws {
        let controller = ChatWindowController(webView: WKWebView(), toolbar: EmptyView(), diagnostics: Diagnostics())
        defer { controller.window?.orderOut(nil) }
        let window = try XCTUnwrap(controller.window)
        var shown: [ChatWindowController.Mode] = []
        controller.onWillShow = { mode in shown.append(mode) }
        let before = window.frame
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: window))
        window.setFrame(NSRect(x: 0, y: 0, width: 1920, height: 1000), display: false)
        controller.enterFullIfDraggedWide()
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        XCTAssertEqual(controller.mode, .full)

        let restored = NSRect(origin: NSPoint(x: 300, y: 200), size: before.size)
        window.setFrame(restored, display: false)
        XCTAssertEqual(controller.mode, .quick)
        XCTAssertEqual(shown, [.full, .quick])
        XCTAssertEqual(window.frame, restored, "只改模式，窗口不动")
    }

    /// 我们自己切过模式以后，之前拉宽的记录作废：完整窗口碰巧被拖成那个大小也不切回小窗。
    func testOwnModeSwitchForgetsTheWidening() throws {
        let controller = ChatWindowController(webView: WKWebView(), toolbar: EmptyView(), diagnostics: Diagnostics())
        defer { controller.window?.orderOut(nil) }
        let window = try XCTUnwrap(controller.window)
        let before = window.frame.size
        controller.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: window))
        window.setFrame(NSRect(x: 0, y: 0, width: 1920, height: 1000), display: false)
        controller.enterFullIfDraggedWide()
        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        controller.show(mode: .quick)
        controller.show(mode: .full)
        window.setFrame(NSRect(origin: window.frame.origin, size: before), display: false)
        XCTAssertEqual(controller.mode, .full)
    }

    /// 反方向不自动：完整模式缩小后仍是完整模式，要回小窗用 ⌃⌘F。
    func testDraggingFullNarrowStaysFull() throws {
        let controller = ChatWindowController(webView: WKWebView(), toolbar: EmptyView(), diagnostics: Diagnostics())
        defer { controller.window?.orderOut(nil) }
        let window = try XCTUnwrap(controller.window)
        controller.show(mode: .full)
        window.setFrame(NSRect(x: 100, y: 100, width: 700, height: 700), display: false)
        controller.enterFullIfDraggedWide()
        XCTAssertEqual(controller.mode, .full)
    }

    // MARK: - 缩放时保持阅读位置

    /// 宽度按窗口算，缩放时文字重新换行、每行高度都变，和真实对话一样。
    private func zoomFixture() async throws -> WKWebView {
        let rows = (0..<120).map { "<div id=\"row\($0)\" style=\"padding:8px\">\(String(repeating: "word ", count: 40 + $0 % 30))</div>" }.joined()
        let web = try await page("""
            <html><body style="margin:0"><main id="chat"><div id="scroll" style="height:60vh;width:100%;overflow-y:auto">\(rows)</div></main></body></html>
            """)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        return web
    }

    private func rowAtReadingLine(_ web: WKWebView) async throws -> String? {
        try await js(web, """
            (() => { const s = document.getElementById('scroll'), b = s.getBoundingClientRect(), y = b.top + b.height * 0.25;
              return [...s.children].find(r => { const q = r.getBoundingClientRect(); return q.top <= y && q.bottom > y; })?.id ?? 'none'; })()
            """) as? String
    }

    private func zoom(_ web: WKWebView, to level: Double) async throws {
        _ = try await js(web, "window.__ccReadingHold.save(); 0")
        web.pageZoom = level
        _ = try await js(web, "window.__ccReadingHold.restore(); 0")
    }

    /// xctest 不运行 NSApp，网页始终是 hidden，requestAnimationFrame 不会触发：这里只测脚本逻辑，帧换成定时器。
    /// 真实的帧要在真实窗口里验证（见 docs/phase0/gate-verification.md）。
    @MainActor private func onScreen(_ web: WKWebView) async throws -> NSWindow {
        let window = NSWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        web.autoresizingMask = [.width, .height]
        window.contentView = web
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil) }
        _ = try await js(web, "window.requestAnimationFrame = frame => setTimeout(frame, 16); 0")
        return window
    }

    @MainActor private final class Flag { var value = false }

    @MainActor private func waitForLayout(_ web: WKWebView, width: Int) -> Flag {
        let flag = Flag()
        web.callAsyncJavaScript(AdapterScripts.layoutReadyScript, arguments: ["width": width], in: nil, in: .defaultClient) { _ in
            MainActor.assumeIsolated { flag.value = true }
        }
        return flag
    }

    /// 还没到目标宽度就回答的话，窗口会在新排版画好之前放大，空白又回来了。
    @MainActor func testLayoutReadyWaitsForTheTargetWidth() async throws {
        let web = try await zoomFixture()
        let window = try await onScreen(web)
        let ready = waitForLayout(web, width: 1000)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(ready.value)
        window.setContentSize(NSSize(width: 1000, height: 520))
        // 隐藏页面里连续的定时器会被限速到约每秒一次，所以这里等得比较久。
        for _ in 0..<400 where !ready.value { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready.value)
    }

    /// 用户（1347）：“开始播放动画之前有延迟”。日志要能看出时间花在哪一段：到达目标宽度、排版、放回阅读位置。
    /// 只报毫秒数和可滚动高度，不读正文。
    @MainActor func testLayoutReadyReportsHowLongEachStepTook() async throws {
        let web = try await zoomFixture()
        let window = try await onScreen(web)
        window.setContentSize(NSSize(width: 1000, height: 520))
        let result = try await web.callAsyncJavaScript(AdapterScripts.layoutReadyScript, arguments: ["width": 1000],
                                                        in: nil, contentWorld: .defaultClient)
        let steps = try XCTUnwrap(result as? [String: Any])
        for key in ["match", "layout", "restore", "height"] {
            XCTAssertNotNil(steps[key] as? NSNumber, key)
        }
        XCTAssertEqual(Set(steps.keys), ["match", "layout", "restore", "height"], "只有数字，没有页面内容")
    }

    /// 窗口放大时用户看到的第一帧就该是原来读到的地方。
    @MainActor func testLayoutReadyPutsTheReadingPositionBackFirst() async throws {
        let web = try await zoomFixture()
        let window = try await onScreen(web)
        _ = try await js(web, "document.getElementById('scroll').scrollTop = 3000; 0")
        // 比较这一行的顶部：窗口变宽后这一行变矮，阅读线可能落到下一行，那不算跑位。
        let reading = try await rowAtReadingLine(web)
        let row = try XCTUnwrap(reading)
        let top = "document.getElementById('\(row)').getBoundingClientRect().top"
        let before = try await js(web, top) as? Double
        _ = try await js(web, "window.__ccReadingHold.save(); 0")
        window.setContentSize(NSSize(width: 1000, height: 520))
        let ready = waitForLayout(web, width: 1000)
        for _ in 0..<100 where !ready.value { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready.value)
        let after = try await js(web, top) as? Double
        XCTAssertEqual(try XCTUnwrap(after), try XCTUnwrap(before), accuracy: 1)
    }

    func testPageWidthFollowsPageZoom() {
        XCTAssertEqual(WebRuntime.cssWidth(points: 1242, zoom: 1), 1242)
        XCTAssertEqual(WebRuntime.cssWidth(points: 1280, zoom: 1.25), 1024)
        XCTAssertEqual(WebRuntime.cssWidth(points: 640, zoom: 0.8), 800)
    }

    /// 用户：放大和缩小的时候会出现位移。0058 实测 ⌘+ 后视图跳到前面很远，⌘- 也回不来。
    func testZoomKeepsTheContentBeingRead() async throws {
        let web = try await zoomFixture()
        _ = try await js(web, "document.getElementById('scroll').scrollTop = 3000; 0")
        let before = try await rowAtReadingLine(web)
        try await zoom(web, to: 1.5)
        try await Task.sleep(for: .milliseconds(1200))
        let zoomedIn = try await rowAtReadingLine(web)
        XCTAssertEqual(zoomedIn, before)
        try await zoom(web, to: 1)
        try await Task.sleep(for: .milliseconds(1200))
        let zoomedBack = try await rowAtReadingLine(web)
        XCTAssertEqual(zoomedBack, before)
    }

    /// 连按 ⌘+ 时沿用第一次记下的内容，否则误差会一档档累积。
    func testRapidZoomKeepsTheFirstAnchor() async throws {
        let web = try await zoomFixture()
        _ = try await js(web, "document.getElementById('scroll').scrollTop = 3000; 0")
        let before = try await rowAtReadingLine(web)
        for level in [1.1, 1.25, 1.5] { try await zoom(web, to: level) }
        try await Task.sleep(for: .milliseconds(1200))
        let after = try await rowAtReadingLine(web)
        XCTAssertEqual(after, before)
    }

    func testZoomStaysAtTheBottomOfTheConversation() async throws {
        let web = try await zoomFixture()
        _ = try await js(web, "const s = document.getElementById('scroll'); s.scrollTop = s.scrollHeight; 0")
        try await zoom(web, to: 1.5)
        try await Task.sleep(for: .milliseconds(1200))
        let gap = try await js(web, "const b = document.getElementById('scroll'); b.scrollHeight - b.clientHeight - b.scrollTop") as? Double
        XCTAssertLessThan(try XCTUnwrap(gap), 2)
    }

    /// 用户自己滚动后要立刻放手，不能被拉回去。
    func testUserScrollingCancelsTheZoomHold() async throws {
        let web = try await zoomFixture()
        _ = try await js(web, "document.getElementById('scroll').scrollTop = 3000; 0")
        try await zoom(web, to: 1.5)
        _ = try await js(web, """
            const s = document.getElementById('scroll');
            s.dispatchEvent(new WheelEvent('wheel', { bubbles: true, deltaY: -100 }));
            s.scrollTop = 40; 0
            """)
        try await Task.sleep(for: .milliseconds(1200))
        let top = try await js(web, "document.getElementById('scroll').scrollTop") as? Double
        XCTAssertEqual(top, 40)
    }

    /// 2026-11-24 在真实页面上量到的结构：编辑框和底部输入框是同一种组件（form 里的 contenteditable，role=textbox），
    /// 编辑框排在前面；滚动条在编辑框外面包的一层上；只有底部输入框的 form 带 data-chatgpt-composer。
    private let editFixture = """
        <html><body style="margin:0"><main><div id="scroll" style="height:400px;overflow-y:auto">
        <p id="above" style="height:300px;margin:0">earlier</p>
        <form><div id="box" style="max-height:100px;overflow-y:auto">
        <div id="edit" contenteditable="true" role="textbox" style="height:400px">draft</div></div></form>
        <p style="height:600px;margin:0">later</p></div>
        <form data-chatgpt-composer><div id="composer" contenteditable="true" role="textbox">x</div></form></main></body></html>
        """

    /// 用户 2026-11-24：编辑以前发的消息时，编辑框滚到头会带着整页滚走。返回各种情况下滚轮是否被拦下。
    func testWheelStaysInsideTheMessageBeingEdited() async throws {
        let web = try await page(editFixture)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        let result = try await js(web, """
            const box = document.getElementById('box'), edit = document.getElementById('edit');
            const stopped = (el, deltaY) => !el.dispatchEvent(new WheelEvent('wheel', { bubbles: true, cancelable: true, deltaY }));
            const out = {};
            const over = el => el.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
            out.away = stopped(edit, -100);
            over(edit);
            out.pointerOnly = stopped(edit, -100);
            over(document.getElementById('above'));
            out.pointerLeft = stopped(edit, -100);
            edit.focus();
            out.topUp = stopped(edit, -100);
            out.topDown = stopped(edit, 100);
            box.scrollTop = 150;
            out.middleUp = stopped(edit, -100);
            out.middleDown = stopped(edit, 100);
            box.scrollTop = box.scrollHeight;
            out.bottomDown = stopped(edit, 100);
            out.bottomUp = stopped(edit, -100);
            out.outside = stopped(document.getElementById('above'), 100);
            document.getElementById('composer').focus();
            out.composerFocused = stopped(edit, 100);
            edit.focus();
            window.__ccRemoveEscape();
            out.removed = stopped(edit, 100);
            out
            """) as? [String: Bool]
        XCTAssertEqual(result, [
            "away": false, "pointerOnly": true, "pointerLeft": false, "topUp": true, "topDown": false, "middleUp": false, "middleDown": false,
            "bottomDown": true, "bottomUp": false, "outside": false, "composerFocused": false, "removed": false,
        ])
    }

    /// 用户 2026-11-27：编辑以前发的消息时编辑框太小。ChatGPT 把它的滚动层限制在窗口高度的 25%，这里放到一半。
    /// 结构按 2026-11-24 实测：滚动层是 contenteditable 外面那层 role=presentation，底部输入框的 form 带 data-chatgpt-composer。
    func testTheMessageEditBoxAndTheComposerAreTallerAndDialogsAreNot() async throws {
        let box = { (id: String) in
            "<div id=\"\(id)\" role=\"presentation\" style=\"max-height:100px;overflow-y:auto\">"
                + "<div contenteditable=\"true\" role=\"textbox\" style=\"height:900px\">x</div></div>"
        }
        let web = try await page("""
            <html><body style="margin:0"><main><div data-turn-key="t1"><form>\(box("edit"))</form></div>
            <div role="dialog"><form>\(box("dialog"))</form></div>
            <form data-chatgpt-composer>\(box("composer"))</form></main></body></html>
            """)
        let ids = "['edit', 'dialog', 'composer']"
        let heights = ids + ".map(id => document.getElementById(id).clientHeight)"
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        // 没碰之前不改；光标或指针到过之后消息编辑框变高，光标进过的底部输入框也变高（用户 2026-12-02），弹窗里的不动。
        let before = try await js(web, heights) as? [Int]
        XCTAssertEqual(before, [100, 100, 100])
        _ = try await js(web, ids + ".forEach(id => { const f = document.querySelector('#' + id + ' [contenteditable]');"
            + " f.dispatchEvent(new MouseEvent('mouseover', { bubbles: true })); f.focus(); }); 0")
        let taller = try await js(web, heights) as? [Int]
        XCTAssertEqual(taller?.prefix(2), [260, 100])
        XCTAssertGreaterThan(taller?.last ?? 0, 300, "底部输入框放到窗口高度的 70%")
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
        let removed = try await js(web, heights) as? [Int]
        XCTAssertEqual(removed, [100, 100, 100])
    }

    /// 用户 2026-12-09：长草稿不打字时缩回网页自己的高度；光标回来、按键或点一下再变高。
    func testTheTallComposerRestsWhileTheUserIsNotTyping() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><div id="thread" style="height:200px">thread</div>
            <div data-turn-key="t1"><form><div id="edit" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="e" contenteditable="true" role="textbox" style="height:900px">x</div></div></form></div>
            <form data-chatgpt-composer><div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="f" contenteditable="true" role="textbox" style="height:900px">x</div></div></form>
            <input id="other"></main></body></html>
            """)
        let height = "document.getElementById('box').clientHeight"
        let wheel = { (id: String) in
            "document.getElementById('\(id)').dispatchEvent(new WheelEvent('wheel', { deltaY: -40, bubbles: true })); 0"
        }
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, "document.getElementById('e').focus(); document.getElementById('f').focus(); 0")
        let first = try await js(web, height) as? Int
        let grown = try XCTUnwrap(first)
        XCTAssertGreaterThan(grown, 300)
        // 在输入框里滚动不缩。
        _ = try await js(web, wheel("f"))
        let inside = try await js(web, height) as? Int
        XCTAssertEqual(inside, grown)
        // 在对话上滚动：缩回网页的上限，光标还在输入框里；消息编辑框不受影响。
        _ = try await js(web, wheel("thread"))
        let reading = try await js(web, height) as? Int
        XCTAssertEqual(reading, 100)
        let edit = try await js(web, "document.getElementById('edit').clientHeight") as? Int
        XCTAssertEqual(edit, 260)
        // 按键、点一下都再变高。
        _ = try await js(web, "document.getElementById('f').dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowUp', bubbles: true })); 0")
        let typed = try await js(web, height) as? Int
        XCTAssertEqual(typed, grown)
        _ = try await js(web, wheel("thread"))
        _ = try await js(web, "document.getElementById('f').dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })); 0")
        let clicked = try await js(web, height) as? Int
        XCTAssertEqual(clicked, grown)
        // 光标离开输入框就缩，回来再变高。
        _ = try await js(web, "document.getElementById('other').focus(); 0")
        let away = try await js(web, height) as? Int
        XCTAssertEqual(away, 100)
        _ = try await js(web, "document.getElementById('f').focus(); 0")
        let back = try await js(web, height) as? Int
        XCTAssertEqual(back, grown)
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
    }

    /// 审查 2026-12-11：粘贴后马上去读对话，粘贴留下的再看一次不能把输入框又放大。
    func testReadingRightAfterAPasteKeepsTheComposerSmall() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><div id="thread" style="height:200px">thread</div>
            <form data-chatgpt-composer><div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="f" contenteditable="true" role="textbox" style="height:900px">x</div></div></form></main></body></html>
            """)
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, """
            const f = document.getElementById('f'); f.focus();
            f.dispatchEvent(new Event('paste', { bubbles: true }));
            document.getElementById('thread').dispatchEvent(new WheelEvent('wheel', { deltaY: -40, bubbles: true })); 0
            """)
        try await Task.sleep(for: .milliseconds(600))
        let height = try await js(web, "document.getElementById('box').clientHeight") as? Int
        XCTAssertEqual(height, 100)
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
    }

    /// 审查 2026-12-11：在一个对话里点过展开 / 收起，换到另一个对话后那边的长草稿照常自动变高。
    func testTheSizeButtonChoiceStaysWithItsConversation() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><form data-chatgpt-composer>
            <div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="f" contenteditable="true" role="textbox" style="height:900px">x</div></div>
            <button id="size" type="button" aria-pressed="false">Expand</button></form></main></body></html>
            """, path: "/c/a")
        let height = "document.getElementById('box').clientHeight"
        let input = "document.getElementById('f').dispatchEvent(new InputEvent('input', { bubbles: true })); 0"
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, "document.getElementById('f').focus(); document.getElementById('size').click(); 0")
        _ = try await js(web, input)
        let same = try await js(web, height) as? Int
        XCTAssertEqual(same, 100, "同一个对话里听用户的")
        _ = try await js(web, "history.pushState({}, '', '/c/b'); 0")
        _ = try await js(web, input)
        let other = try await js(web, height) as? Int
        XCTAssertGreaterThan(other ?? 0, 300, "换了对话照常变高")
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
    }

    /// 审查 2026-12-14：表单没有 data-chatgpt-composer（备用结构）时会自动变高，点展开 / 收起也要能收回网页的上限。
    func testTheSizeButtonWorksInAComposerWithoutTheMarker() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><form>
            <div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="f" contenteditable="true" role="textbox" style="height:900px">x</div></div>
            <button id="size" type="button" aria-pressed="false">Expand</button></form></main></body></html>
            """)
        let height = "document.getElementById('box').clientHeight"
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, "document.getElementById('f').focus(); 0")
        let grown = try await js(web, height) as? Int
        XCTAssertGreaterThan(grown ?? 0, 300)
        _ = try await js(web, "document.getElementById('size').click(); document.getElementById('f').dispatchEvent(new InputEvent('input', { bubbles: true })); 0")
        let byPage = try await js(web, height) as? Int
        XCTAssertEqual(byPage, 100)
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
    }

    /// 审查 PR #61：没有 form、只有 role=presentation 那一层时，点了展开 / 收起，接着打字也不能又放大。
    func testTheSizeButtonWorksInAComposerWithoutAForm() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main>
            <div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="prompt-textarea" contenteditable="true" role="textbox" style="height:900px">x</div>
            <button id="size" type="button" aria-pressed="false">Expand</button></div></main></body></html>
            """)
        let height = "document.getElementById('box').clientHeight"
        let input = "document.getElementById('prompt-textarea').dispatchEvent(new InputEvent('input', { bubbles: true })); 0"
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, "document.getElementById('prompt-textarea').focus(); 0")
        let grown = try await js(web, height) as? Int
        XCTAssertGreaterThan(grown ?? 0, 300)
        _ = try await js(web, "document.getElementById('size').click(); 0")
        _ = try await js(web, input)
        let byPage = try await js(web, height) as? Int
        XCTAssertEqual(byPage, 100)
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
    }

    /// 审查 2026-12-11：表单没有 data-chatgpt-composer（备用结构）时，在草稿里面滚动也不算去读对话。
    func testWheelInsideAComposerWithoutTheMarkerKeepsItTall() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><div id="thread" style="height:200px">thread</div>
            <form><div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="prompt-textarea" contenteditable="true" role="textbox" style="height:900px">x</div></div></form></main></body></html>
            """)
        let height = "document.getElementById('box').clientHeight"
        let wheel = { (id: String) in
            "document.getElementById('\(id)').dispatchEvent(new WheelEvent('wheel', { deltaY: -40, bubbles: true })); 0"
        }
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, "document.getElementById('prompt-textarea').focus(); 0")
        _ = try await js(web, wheel("prompt-textarea"))
        let inside = try await js(web, height) as? Int
        XCTAssertGreaterThan(inside ?? 0, 300)
        _ = try await js(web, wheel("thread"))
        let outside = try await js(web, height) as? Int
        XCTAssertEqual(outside, 100)
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
    }

    /// 用户 2026-12-04：点了网页自己的展开 / 收起按钮（底部输入框里唯一带 aria-pressed 的按钮）后，高度交给网页；
    /// 按钮消失（文字发出去）后，下一段长文字再按 70% 自动变高。
    func testTheComposerSizeButtonHandsTheHeightBackToThePage() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><form data-chatgpt-composer>
            <button id="other" type="button">model</button>
            <div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="f" contenteditable="true" role="textbox" style="height:900px">x</div></div>
            <button id="size" type="button" aria-pressed="false">Expand</button></form></main></body></html>
            """)
        let height = "document.getElementById('box').clientHeight"
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        _ = try await js(web, "document.getElementById('f').focus(); 0")
        let first = try await js(web, height) as? Int
        let grown = try XCTUnwrap(first)
        XCTAssertGreaterThan(grown, 300)
        // 别的按钮不影响。
        _ = try await js(web, "document.getElementById('other').click(); document.getElementById('f').dispatchEvent(new InputEvent('input', { bubbles: true })); 0")
        let afterOther = try await js(web, height) as? Int
        XCTAssertEqual(afterOther, grown)
        // 点了展开 / 收起：回到网页自己的上限，接着打字也不再放大。
        _ = try await js(web, "document.getElementById('size').click(); document.getElementById('f').dispatchEvent(new InputEvent('input', { bubbles: true })); 0")
        let byPage = try await js(web, height) as? Int
        XCTAssertEqual(byPage, 100)
        // 网页收起时换掉这一层、光标回到新的一层里：也不再放大。
        _ = try await js(web, """
            const old = document.getElementById('box'), box = old.cloneNode(true);
            old.replaceWith(box); document.getElementById('f').focus();
            document.getElementById('f').dispatchEvent(new InputEvent('input', { bubbles: true })); 0
            """)
        let replaced = try await js(web, height) as? Int
        XCTAssertEqual(replaced, 100)
        // 按钮消失（文字发出去了）后，再打字又自动变高。
        _ = try await js(web, "document.getElementById('size').remove(); document.getElementById('f').dispatchEvent(new InputEvent('input', { bubbles: true })); 0")
        let again = try await js(web, height) as? Int
        XCTAssertEqual(again, grown)
        _ = try await js(web, "window.__ccRemoveEscape(); 0")
        let removed = try await js(web, height) as? Int
        XCTAssertEqual(removed, 100)
    }

    /// 用户 2026-11-27：变高后编辑框上半截压在页头下面，要自己找，而且滚到编辑框顶后也滚不上去。
    /// 变高后把上边露出来；上边还被挡着时，滚到编辑框顶的滚轮交给整页。
    func testTheTallerEditBoxShowsItsTopBelowTheHeader() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main><div id="scroll" style="height:400px;overflow-y:auto">
            <div style="position:sticky;top:0;height:60px;background:#fff;z-index:1">title</div>
            <p style="height:600px;margin:0">earlier</p>
            <div data-turn-key="t1"><form><div id="box" role="presentation" style="max-height:100px;overflow-y:auto">
            <div id="edit" contenteditable="true" role="textbox" style="height:900px">draft</div></div></form></div>
            <p style="height:600px;margin:0">later</p></div>
            <form data-chatgpt-composer><div contenteditable="true" role="textbox">x</div></form></main></body></html>
            """)
        _ = try await js(web, AdapterScripts.escapeUserScript + "\n0")
        // 编辑框上边在页头下面 40 像素处被挡住。
        _ = try await js(web, "document.getElementById('scroll').scrollTop = 640; document.getElementById('edit').focus(); 0")
        try await Task.sleep(for: .milliseconds(500))
        let top = try await js(web, "document.getElementById('box').getBoundingClientRect().top") as? Double
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(top), 60)
        XCTAssertLessThan(try XCTUnwrap(top), 80)
        let result = try await js(web, """
            const s = document.getElementById('scroll'), edit = document.getElementById('edit');
            const stopped = deltaY => !edit.dispatchEvent(new WheelEvent('wheel', { bubbles: true, cancelable: true, deltaY }));
            s.scrollTop = 640;
            const covered = stopped(-100);
            s.scrollTop = 600;
            const shown = stopped(-100);
            ({ covered, shown })
            """) as? [String: Bool]
        XCTAssertEqual(result, ["covered": false, "shown": true])
    }

    /// 2026-11-24 实测：“编辑消息”按钮和点开后的编辑框在同一个 [data-turn-key] 里；按钮点完就从页面上拿掉了。
    private func caretFixture() async throws -> WKWebView {
        let web = try await page("""
            <html><body><main><div data-turn-key="t1"><div id="turn"></div>
            <button id="pencil">edit</button><button id="other">other</button><button id="share">share</button></div>
            <button id="settings">settings</button><input id="search">
            <form data-chatgpt-composer><div id="composer" contenteditable="true" role="textbox">x</div></form></main>
            <script>
            const later = fn => setTimeout(fn, 30);
            document.getElementById('pencil').onclick = e => later(() => {
              document.getElementById('turn').innerHTML = '<form><div id="edit" contenteditable="true" role="textbox">draft</div></form>';
              e.target.style.display = 'none';
            });
            // 弹窗挂在 body 下，里面有文本框，网页把焦点放在弹窗的按钮上。
            const dialog = () => later(() => {
              document.body.insertAdjacentHTML('beforeend',
                '<div role="dialog"><form><textarea id="note"></textarea><button type="button" id="ok">ok</button></form></div>');
              document.getElementById('ok').focus();
            });
            document.getElementById('share').onclick = dialog;
            document.getElementById('settings').onclick = dialog;
            </script></body></html>
            """)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, "document.getElementById('composer').focus(); 0")
        return web
    }

    private func activeID(_ web: WKWebView, after action: String) async throws -> String? {
        _ = try await js(web, action + "; 0")
        try await Task.sleep(for: .milliseconds(1000))
        return try await js(web, "document.activeElement.id") as? String
    }

    /// 用户 2026-11-24：点“编辑消息”后光标没有进编辑框。网页没放的时候由脚本放进去，停在末尾。
    func testANewEditBoxGetsTheCaret() async throws {
        let web = try await caretFixture()
        let untouched = try await activeID(web, after: "document.getElementById('other').click()")
        XCTAssertEqual(untouched, "composer")
        _ = try await activeID(web, after: "document.getElementById('pencil').click()")
        // 光标在末尾：选区收起，停在编辑框全部内容之后。
        let focused = try await js(web, """
            (() => { const el = document.activeElement, r = getSelection().getRangeAt(0), pre = document.createRange();
              pre.selectNodeContents(el); pre.setEnd(r.endContainer, r.endOffset);
              return el.id + ':' + (r.collapsed ? pre.toString().length : -1); })()
            """) as? String
        XCTAssertEqual(focused, "edit:5")
    }

    /// PR #29 复审：按钮打开的是别的表单（弹窗里的文本框）时，不能把焦点从网页选的地方挪走。消息里的按钮和消息外的按钮都一样。
    func testOtherFormsOpenedByAButtonKeepThePagesFocus() async throws {
        for button in ["share", "settings"] {
            let web = try await caretFixture()
            let active = try await activeID(web, after: "document.getElementById('\(button)').click()")
            XCTAssertEqual(active, "ok", button)
        }
    }

    /// PR #29 复审：点了编辑之后用户自己又点了别处或按了键，就听用户的，不再把光标挪进编辑框。
    func testTheUsersOwnChoiceAfterClickingEditIsKept() async throws {
        for gesture in ["mousedown", "keydown"] {
            let web = try await caretFixture()
            let active = try await activeID(web, after: """
                document.getElementById('pencil').click();
                const c = document.getElementById('composer');
                c.dispatchEvent(new Event('\(gesture)', { bubbles: true })); c.focus()
                """)
            XCTAssertEqual(active, "composer", gesture)
        }
    }

    /// PR #29 复审：关掉网页增强（卸载脚本）后，已经排好的检查不能再动光标。
    func testRemovingTheScriptCancelsThePendingCaretMove() async throws {
        let web = try await caretFixture()
        let active = try await activeID(web, after: "document.getElementById('pencil').click(); window.__ccRemoveEscape()")
        XCTAssertEqual(active, "composer")
    }

    /// 同一件事用真的滚轮事件走一遍 WebKit：编辑框已在顶上，指针在编辑框上往上滚。不加脚本时外层会跟着滚，加了以后不动。
    func testRealWheelAtTheTopOfTheEditBoxLeavesThePageInPlace() async throws {
        func outerTopAfterWheel(script: Bool) async throws -> Double {
            let web = try await page(editFixture)
            let window = NSWindow(contentRect: CGRect(x: -30000, y: -30000, width: 720, height: 520), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.contentView = web
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            if script { _ = try await js(web, AdapterScripts.escapeUserScript) }
            _ = try await js(web, "document.getElementById('scroll').scrollTop = 250; document.getElementById('edit').focus(); 0")
            try await Task.sleep(for: .milliseconds(200))
            // 编辑框在网页里的 y 50…150。NSEvent(cgEvent:) 没有窗口，位置按屏幕坐标算，所以直接给窗口里的点。
            let screenHeight = try XCTUnwrap(NSScreen.screens.first).frame.height
            for _ in 0..<5 {
                let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0, wheel3: 0))
                cg.location = CGPoint(x: 200, y: screenHeight - (520 - 100))
                web.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
                try await Task.sleep(for: .milliseconds(60))
            }
            try await Task.sleep(for: .milliseconds(400))
            let top = try await js(web, "document.getElementById('scroll').scrollTop") as? Double
            return try XCTUnwrap(top)
        }
        let plain = try await outerTopAfterWheel(script: false)
        XCTAssertLessThan(plain, 250, "没加脚本时外层应该跟着滚，否则这个测试没在测东西")
        let kept = try await outerTopAfterWheel(script: true)
        XCTAssertEqual(kept, 250)
    }

    func testZoomHoldIsHarmlessWithoutAConversation() async throws {
        let web = try await page("<html><body><main><p>empty</p></main></body></html>")
        _ = try await js(web, AdapterScripts.escapeUserScript)
        let saved = try await js(web, "window.__ccReadingHold.save()") as? Bool
        XCTAssertEqual(saved, false)
        _ = try await js(web, "window.__ccReadingHold.restore(); 0")
    }

    /// 官方页面现在可能有两个 main（探针显示 main=2），对话不一定在第一个里，只看第一个时位置全是空的（第 5 组记录失败）。
    func testScrollIsFoundInAnyMain() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main id="other"></main><main id="chat"><div id="scroll" style="height:200px;overflow-y:auto"><div style="height:1000px"></div></div></main></body></html>
            """)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        let scroll = try await js(web, "document.getElementById('scroll').scrollTop = 120; JSON.stringify(window.__ccScroll())") as? String
        XCTAssertEqual(scroll, #"{"top":120,"max":800,"view":200}"#)
    }

    func testEscapeTraceRecordsScrollWithoutMessageSelectorsAndModalsDuringIME() async throws {
        let web = try await page("""
            <html><body style="margin:0"><main id="chat"><div id="scroll" style="height:200px;overflow-y:auto"><div style="height:900px">x</div></div>
            <form><textarea name="prompt" id="composer"></textarea></form></main></body></html>
            """)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, """
            document.getElementById('scroll').scrollTop = 120;
            document.body.insertAdjacentHTML('beforeend', '<div role="dialog" style="position:fixed;top:0;left:0;width:50px;height:50px">d</div>');
            const t = document.getElementById('composer');
            t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 229, bubbles: true, cancelable: true }));
            t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true }));
            true
            """)
        try await Task.sleep(for: .milliseconds(750))
        let trace = try await js(web, "JSON.stringify(window.__ccEscLog.filter(e => e.kind === 'esc'))") as? String ?? ""
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(trace.utf8)) as? [[String: Any]])
        XCTAssertEqual(entries.first?["action"] as? String, "ime-swallowed")
        XCTAssertEqual(entries.first?["modals"] as? Int, 1, "输入法 Esc 也要记录弹层是否开着")
        XCTAssertEqual(entries.last?["scroll"] as? Int, 120)
        XCTAssertEqual((entries.last?["after"] as? [String: Any])?["scroll"] as? Int, 120)
    }

    // 1216 实测：隐藏时光标在末尾，唤醒后同一输入框的光标在开头。只纠正这一种情况，且不触碰用户已改动的内容。
    private let caretPage = """
    <html><body><main><form><div contenteditable="true" role="textbox" id="composer"><p>SECRET one</p><p>two</p></div></form></main></body></html>
    """
    private let caretHelpers = """
    window.__vis = 'visible';
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => window.__vis });
    window.__setVis = v => { window.__vis = v; document.dispatchEvent(new Event('visibilitychange')); };
    window.__place = at => {
      const el = document.getElementById('composer'); el.focus();
      const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT); let left = at, n = null;
      while (w.nextNode()) { n = w.currentNode; if (left <= n.length) break; left -= n.length; }
      const r = document.createRange(); r.setStart(n, left); r.collapse(true);
      const s = getSelection(); s.removeAllRanges(); s.addRange(r);
    };
    window.__at = () => {
      const el = document.getElementById('composer'), r = getSelection().getRangeAt(0);
      const p = document.createRange(); p.selectNodeContents(el); p.setEnd(r.startContainer, r.startOffset);
      return p.toString().length;
    };
    true
    """

    // MARK: - 小窗里藏起 ChatGPT 自己的侧栏和新建按钮

    /// 用户（1524）：小窗里点 Toggle Sidebar 会卡住，旁边还有个新建按钮，“小窗里面就不要有这两个按钮了”。
    /// 用户破例同意为这两个按钮改网页（2026-11-08）：只加一条样式，窄排版（不到 768 CSS 像素）里不显示，完整窗口照常。
    private let chatHeader = """
    <header>
      <button data-testid="open-sidebar-button">s</button>
      <a data-testid="create-new-chat-button" href="/" onclick="document.body.dataset.opened = '1'; return false">n</a>
      <button data-testid="model-switcher-dropdown-button">m</button>
    </header><main>x</main>
    """

    private func displays(_ web: WKWebView) async throws -> [String] {
        try await js(web, """
            ['open-sidebar-button', 'create-new-chat-button', 'model-switcher-dropdown-button']
              .map(id => getComputedStyle(document.querySelector(`[data-testid="${id}"]`)).display)
            """) as? [String] ?? []
    }

    func testCodeBlocksUseTheBodyTextSize() async throws {
        let web = try await page("""
            <main><p id="p">text <code id="inline" style="font-size:14px">x</code></p>
            <pre style="font-size:14px"><div id="head">js</div><code id="code" style="font-size:14px">let a = 1</code></pre>
            <pre><div class="cm-content" id="cm" style="font-size:13px">let b</div></pre></main>
            <pre><code id="outside" style="font-size:14px">no</code></pre>
            """)
        _ = try await js(web, AdapterScripts.codeFontUserScript + "\n0")
        _ = try await js(web, AdapterScripts.codeFontUserScript + "\n0")
        let sizes = try await js(web, """
            ['p', 'code', 'cm', 'inline', 'head', 'outside'].map(id => getComputedStyle(document.getElementById(id)).fontSize)
            """) as? [String] ?? []
        XCTAssertEqual(sizes, ["16px", "16px", "16px", "14px", "14px", "14px"])
        let left = try await js(web, "window.__ccRemoveCodeFont(); document.querySelectorAll('#cc-code-font').length") as? Int
        XCTAssertEqual(left, 0)
    }

    func testCodeFontRuleStaysOffTheSignInPages() async throws {
        let web = try await page("<main><pre><code id=\"code\" style=\"font-size:13px\">x</code></pre></main>",
                                 origin: "https://auth.openai.com")
        _ = try await js(web, AdapterScripts.codeFontUserScript + "\n0")
        let size = try await js(web, "getComputedStyle(document.getElementById('code')).fontSize") as? String
        XCTAssertEqual(size, "13px")
        let styles = try await js(web, "window.__ccRemoveCodeFont(); document.querySelectorAll('#cc-code-font').length") as? Int
        XCTAssertEqual(styles, 0)
    }

    func testQuickWindowHidesChatGPTsSidebarAndNewChatButtonsOnly() async throws {
        let web = try await page(chatHeader)   // 720 宽：小窗
        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        let narrow = try await displays(web)
        XCTAssertEqual(narrow[0], "none", "侧栏按钮")
        XCTAssertEqual(narrow[1], "none", "新建按钮")
        XCTAssertNotEqual(narrow[2], "none", "别的按钮不动")

        web.frame.size.width = 1100   // 完整窗口
        for _ in 0..<50 {
            if (try await js(web, "innerWidth") as? Int ?? 0) >= 1000 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let wide = try await displays(web)
        XCTAssertFalse(wide.contains("none"), "完整窗口不藏")
    }

    /// 把网页视图拉到这么宽，等页面量到的宽度跟上（最多约 1 秒）。
    private func widen(_ web: WKWebView, to width: CGFloat) async throws {
        web.frame.size.width = width
        for _ in 0..<50 {
            if (try await js(web, "innerWidth") as? Int ?? 0) >= Int(width) - 10 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - ⌘B 切换页面的侧栏（用户 11-28，AdapterScripts.toggleSidebar）

    // 2026-11-28 真实页面，收起状态下新加载（Chrome 里复现过）：只有左边一列图标（data-sidebar-destination），
    // 面板和切换按钮都不在页面里。页面自己的快捷键 ⌘⇧S 能展开（Chrome 里脚本发的按键也有效）。
    private let railOnlySidebar = """
    <html><body><div id="app-shell-sidebar">
    <nav><button data-sidebar-destination="builtin:home" aria-expanded="false"
      onclick="document.body.dataset.home = 'clicked'">Home</button></nav>
    </div><main><p>New chat</p></main>
    <script>
    addEventListener('keydown', e => {
      if (!(e.metaKey && e.shiftKey && e.code === 'KeyS')) return;
      e.preventDefault();
      document.body.dataset.shortcut = +(document.body.dataset.shortcut || 0) + 1;
      const panel = document.getElementById('panel');
      if (panel) { panel.remove(); return; }
      document.getElementById('app-shell-sidebar').insertAdjacentHTML('beforeend',
        '<div id="panel"><button aria-label="Toggle sidebar" aria-controls="app-shell-sidebar" aria-expanded="true">S</button></div>');
    });
    </script></body></html>
    """

    /// ⌘B 的脚本：按页面自己的 ⌘⇧S，一次展开、再一次收起；焦点不动。
    func testTheToggleScriptPressesThePageShortcut() async throws {
        let web = try await page(railOnlySidebar)
        try await widen(web, to: 1100)
        _ = try await asyncJS(web, AdapterScripts.toggleSidebar)
        let opened = try await js(web, "!!document.getElementById('panel')") as? Bool
        XCTAssertEqual(opened, true)
        _ = try await asyncJS(web, AdapterScripts.toggleSidebar)
        let closed = try await js(web, "!!document.getElementById('panel')") as? Bool
        XCTAssertEqual(closed, false)
    }

    // MARK: - 滚动时收起输入框（用户 11-29：标签栏不动，只收输入框）

    /// 和 2026-11-28 登录后的页面一样：对话在 main 里的一个滚动的 div 里，输入框那一条（absolute bottom-0）也在里面。
    private let threadPage = """
    <html><body style="margin:0"><main><div id="scroller" style="height:500px; overflow-y:auto; position:relative">
    <div style="height:3000px">thread</div>
    <div id="dock" style="position:sticky; bottom:0; height:76px"><div><form data-chatgpt-composer>
    <textarea id="composer"></textarea></form></div></div>
    </div></main><input id="other"></body></html>
    """

    /// 像用户滚动一样：先来一个滚轮事件（方向和距离照这次滚动），再改滚动位置。
    private func scroll(_ web: WKWebView, to top: Int) async throws {
        _ = try await asyncJS(web, """
        const sc = document.getElementById('scroller');
        sc.firstElementChild.dispatchEvent(new WheelEvent('wheel', { deltaY: \(top) - sc.scrollTop, bubbles: true, cancelable: true }));
        sc.scrollTop = \(top);
        await new Promise(r => setTimeout(r, 60));
        """)
    }

    /// 页面自己改滚动位置，没有滚轮。
    private func jump(_ web: WKWebView, to top: Int) async throws {
        _ = try await asyncJS(web, "document.getElementById('scroller').scrollTop = \(top); await new Promise(r => setTimeout(r, 60));")
    }

    private func composerOut(_ web: WKWebView) async throws -> Bool? {
        try await js(web, "document.documentElement.hasAttribute('data-cc-tucked')") as? Bool
    }

    /// 页面告诉应用的收起、放出来（输入框的消息；标签栏的消息已经没有了，有就也列出来、让测试失败）。
    private func barMessages(_ recorder: Recorder) -> [String] {
        recorder.types.filter { $0.hasPrefix("composer") || $0.hasPrefix("tabBar") }
    }

    private func threadWithAutoHide(_ recorder: Recorder, width: CGFloat = 1100, at top: Int = 1500) async throws -> WKWebView {
        let web = try await page(threadPage, recorder: recorder)
        try await widen(web, to: width)
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        try await jump(web, to: top)
        return web
    }

    /// 往回翻（内容往下走）：输入框滑下去；接着往后读（内容往上走）：输入框马上出来；一直往后读也不发任何标签栏的消息。
    func testGoingBackTucksTheComposerAndReadingOnOnlyShowsIt() async throws {
        let recorder = Recorder()
        let web = try await threadWithAutoHide(recorder)
        for top in [1460, 1420, 1380] { try await scroll(web, to: top) }
        let v1 = try await composerOut(web)
        XCTAssertEqual(v1, true)
        let marked = try await js(web, "document.getElementById('dock').hasAttribute('data-cc-dock')") as? Bool
        XCTAssertEqual(marked, true)
        // 那一条自己不动，滑的是它里面的内容；整条不接鼠标。
        let own = try await js(web, "getComputedStyle(document.getElementById('dock')).transform") as? String
        XCTAssertEqual(own, "none")
        let inner = try await js(web, "document.getElementById('cc-auto-hide').sheet.cssRules[1].cssText") as? String
        XCTAssertTrue(inner?.contains("[data-cc-dock] > *") == true && inner?.contains("translateY") == true, inner ?? "")
        let clickable = try await js(web, "getComputedStyle(document.getElementById('composer')).pointerEvents") as? String
        XCTAssertEqual(clickable, "none")
        XCTAssertEqual(barMessages(recorder), ["composerTuck"])
        try await scroll(web, to: 1400)
        let v2 = try await composerOut(web)
        XCTAssertEqual(v2, false)
        for top in [1440, 1480] { try await scroll(web, to: top) }
        try await scroll(web, to: 1470)
        let v3 = try await composerOut(web)
        XCTAssertEqual(v3, false, "往回翻 10 像素还不收输入框")
        for top in [1600, 1800, 2000] { try await scroll(web, to: top) }
        XCTAssertEqual(barMessages(recorder), ["composerTuck", "composerShowDown"], "往后读不收标签栏")
    }

    /// 页面自己改滚动位置（长对话往上翻时 ChatGPT 在上面补挂内容、把位置往下挪）不算用户的方向：什么都不收。
    func testThePagesOwnScrollJumpsDoNotTuck() async throws {
        let recorder = Recorder()
        let web = try await threadWithAutoHide(recorder)
        for top in [1200, 900, 1300, 1800] { try await jump(web, to: top) }
        XCTAssertTrue(barMessages(recorder).isEmpty)
    }

    /// 滚到底输入框出来，在底部往回翻不到 48 像素不收；回到最上面、在最上面往后读，什么都不发。
    func testTheBottomShowsTheComposer() async throws {
        let recorder = Recorder()
        let web = try await threadWithAutoHide(recorder)
        for top in [1400, 1300] { try await scroll(web, to: top) }
        try await jump(web, to: 2560)
        let v1 = try await composerOut(web)
        XCTAssertEqual(v1, false)
        try await jump(web, to: 1500)
        for top in [1600, 1800] { try await scroll(web, to: top) }
        try await jump(web, to: 60)
        try await scroll(web, to: 110)
        XCTAssertEqual(barMessages(recorder), ["composerTuck", "composerShowBottom"])
    }

    /// 鼠标真的移到窗口底部时放出来；同一个位置的鼠标移动（滚动、换尺寸后 WebKit 补发的）、刚滚完 300 毫秒里的不算。
    /// 鼠标到顶部、从顶上出了网页什么都不发。在输入框里按键、应用让它放出来，也马上出来。
    func testPointerAtTheBottomTypingAndTheAppBringTheComposerBack() async throws {
        let recorder = Recorder()
        let web = try await threadWithAutoHide(recorder)
        func pointer(_ y: String) async throws {
            _ = try await js(web, "document.dispatchEvent(new MouseEvent('mousemove', { clientX: 300, clientY: \(y), bubbles: true })); 0")
        }
        for top in [1400, 1300] { try await scroll(web, to: top) }
        try await pointer("innerHeight - 20")
        let v1 = try await composerOut(web)
        XCTAssertEqual(v1, true, "刚滚完")
        try await Task.sleep(for: .milliseconds(350))
        try await pointer("innerHeight - 20")
        let v2 = try await composerOut(web)
        XCTAssertEqual(v2, true, "位置没变")
        try await pointer("200")
        let v3 = try await composerOut(web)
        XCTAssertEqual(v3, true, "中间")
        try await pointer("innerHeight - 30")
        let v4 = try await composerOut(web)
        XCTAssertEqual(v4, false)
        for top in [1400, 1500] { try await scroll(web, to: top) }
        try await Task.sleep(for: .milliseconds(350))
        try await pointer("2")
        _ = try await js(web, "document.dispatchEvent(new MouseEvent('mouseout', { clientX: 300, clientY: 0, bubbles: true })); 0")
        for top in [1400, 1300] { try await scroll(web, to: top) }
        _ = try await js(web, """
        const c = document.getElementById('composer'); c.focus();
        c.dispatchEvent(new KeyboardEvent('keydown', { key: 'a', bubbles: true })); 0
        """)
        _ = try await js(web, "document.getElementById('other').focus(); 0")
        for top in [1400, 1500, 1400, 1300] { try await scroll(web, to: top) }
        _ = try await js(web, "window.__ccAutoHide.show(); 0")
        XCTAssertEqual(barMessages(recorder), ["composerTuck", "composerShowEdge", "composerTuck", "composerShowTyped",
                                               "composerTuck", "composerShowApp"])
    }

    /// 停着不动也收（用户 12-06）；往后读就出来。输入框里有字、在生成回答、开着菜单、在底部时不收；光标在空的输入框里、鼠标停在底边不动也收。
    /// 用户 12-07：快到底部时不用收，留点余量。滚动区域最多滚到 2576。
    func testNearTheBottomTheComposerStays() async throws {
        let recorder = Recorder()
        let web = try await page(threadPage, recorder: recorder)
        _ = try await js(web, "window.__ccAutoHideIdleMs = 150; 0")
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        try await jump(web, to: 2576)
        try await scroll(web, to: 2426)
        let v1 = try await composerOut(web)
        XCTAssertEqual(v1, false, "从底部往回滚 150 px 不收")
        try await Task.sleep(for: .milliseconds(400))
        let v2 = try await composerOut(web)
        XCTAssertEqual(v2, false, "离底部 150 px 停着也不收")
        try await jump(web, to: 2300)
        try await Task.sleep(for: .milliseconds(400))
        let v3 = try await composerOut(web)
        XCTAssertEqual(v3, true, "离底部远了才收")
    }

    func testStayingStillTucksTheComposer() async throws {
        let recorder = Recorder()
        let web = try await page(threadPage, recorder: recorder)
        // 页面里一直放着的、没有显示的菜单和对话框不算开着。
        _ = try await js(web, """
        window.__ccAutoHideIdleMs = 150;
        document.body.insertAdjacentHTML('beforeend', '<div role="menu" style="display:none"></div><section role="dialog" style="display:none"></section>'); 0
        """)
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        try await jump(web, to: 1500)
        // 鼠标在底边以外移动不算操作。
        for x in [300, 320, 340, 360] {
            _ = try await js(web, "document.dispatchEvent(new MouseEvent('mousemove', { clientX: \(x), clientY: 200, bubbles: true })); 0")
            try await Task.sleep(for: .milliseconds(100))
        }
        let v1 = try await composerOut(web)
        XCTAssertEqual(v1, true, "停着，鼠标在中间动")
        try await scroll(web, to: 1520)
        let v2 = try await composerOut(web)
        XCTAssertEqual(v2, false, "往后读就出来")
        _ = try await js(web, "document.getElementById('composer').value = 'x'; 0")
        try await Task.sleep(for: .milliseconds(400))
        let v3 = try await composerOut(web)
        XCTAssertEqual(v3, false, "有字")
        _ = try await js(web, """
        document.getElementById('composer').value = '';
        const b = document.createElement('button'); b.id = 'stop'; b.setAttribute('data-testid', 'stop-button'); document.body.appendChild(b); 0
        """)
        try await Task.sleep(for: .milliseconds(400))
        let v4 = try await composerOut(web)
        XCTAssertEqual(v4, false, "在生成回答")
        _ = try await js(web, """
        document.getElementById('stop').remove();
        const m = document.createElement('div'); m.id = 'menu'; m.setAttribute('role', 'menu'); m.textContent = 'menu'; document.body.appendChild(m); 0
        """)
        try await Task.sleep(for: .milliseconds(400))
        let v4b = try await composerOut(web)
        XCTAssertEqual(v4b, false, "开着菜单")
        _ = try await js(web, """
        document.getElementById('menu').remove();
        document.getElementById('composer').focus();
        document.dispatchEvent(new MouseEvent('mousemove', { clientX: 300, clientY: innerHeight - 20, bubbles: true })); 0
        """)
        try await Task.sleep(for: .milliseconds(400))
        let v5 = try await composerOut(web)
        XCTAssertEqual(v5, true, "光标在空的输入框里、鼠标停在底边不动")
        _ = try await js(web, "document.dispatchEvent(new MouseEvent('mousemove', { clientX: 300, clientY: 200, bubbles: true })); 0")
        try await Task.sleep(for: .milliseconds(400))
        let v6 = try await composerOut(web)
        XCTAssertEqual(v6, true, "鼠标到中间不放出来")
        try await jump(web, to: 2560)
        try await Task.sleep(for: .milliseconds(400))
        let v7 = try await composerOut(web)
        XCTAssertEqual(v7, false, "在底部不收")
        XCTAssertEqual(barMessages(recorder), ["composerTuckIdle", "composerShowDown", "composerTuckIdle", "composerShowBottom"])
        _ = try await js(web, "window.__ccRemoveAutoHide(); 0")
    }

    /// 应用让输入框放出来（切回标签页）时重新计时：快到点时放出来，不会刚露出就又收。
    func testTheAppShowingTheComposerRestartsTheWait() async throws {
        let recorder = Recorder()
        let web = try await page(threadPage, recorder: recorder)
        _ = try await js(web, "window.__ccAutoHideIdleMs = 400; 0")
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        try await jump(web, to: 1500)
        // 等到收起（知道计时刚到点），再过 300 毫秒（离下一次到点 100 毫秒）放出来，200 毫秒后看。
        let soon = try await asyncJS(web, """
        const tucked = () => document.documentElement.hasAttribute('data-cc-tucked');
        if (!tucked()) await new Promise(r => new MutationObserver((_, o) => { if (tucked()) { o.disconnect(); r(); } })
          .observe(document.documentElement, { attributes: true }));
        await new Promise(r => setTimeout(r, 300));
        window.__ccAutoHide.show();
        await new Promise(r => setTimeout(r, 200));
        return tucked();
        """) as? Bool
        XCTAssertEqual(soon, false, "放出来 200 毫秒")
        try await Task.sleep(for: .milliseconds(500))
        let later = try await composerOut(web)
        XCTAssertEqual(later, true, "放出来后停满了才收")
    }

    /// 拖滚动条（只有滚动，没有滚轮、按键）时不收，最后一次滚动之后停满了才收。
    func testScrollingWithoutTheWheelPutsOffTheTuck() async throws {
        let recorder = Recorder()
        let web = try await page(threadPage, recorder: recorder)
        _ = try await js(web, "window.__ccAutoHideIdleMs = 300; 0")
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        for top in stride(from: 1500, to: 1000, by: -50) { try await jump(web, to: top) }
        let moving = try await composerOut(web)
        XCTAssertEqual(moving, false, "滚了 600 毫秒以上，还在动")
        try await Task.sleep(for: .milliseconds(700))
        let still = try await composerOut(web)
        XCTAssertEqual(still, true)
        XCTAssertEqual(barMessages(recorder), ["composerTuckIdle"])
    }

    /// 有没有草稿只看长度：空的可编辑区（<p><br></p>）收；只有空格、分成几段的草稿都不收。
    func testADraftInTheEditorKeepsTheComposer() async throws {
        let recorder = Recorder()
        let web = try await page(threadPage, recorder: recorder)
        _ = try await js(web, """
        window.__ccAutoHideIdleMs = 150;
        document.getElementById('composer').outerHTML = '<div id="composer" contenteditable="true"><p><br></p></div>'; 0
        """)
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        try await jump(web, to: 1500)
        func after(_ html: String) async throws -> Bool? {
            _ = try await js(web, "document.getElementById('composer').innerHTML = '\(html)'; window.__ccAutoHide.show(); 0")
            try await Task.sleep(for: .milliseconds(400))
            return try await composerOut(web)
        }
        let empty = try await after("<p><br></p>")
        XCTAssertEqual(empty, true, "空的")
        let spaces = try await after("<p>  </p>")
        XCTAssertEqual(spaces, false, "只有空格")
        let paragraphs = try await after("<p><br></p><p>second</p>")
        XCTAssertEqual(paragraphs, false, "几段")
        let cleared = try await after("<p><br></p>")
        XCTAssertEqual(cleared, true, "清空了")
    }

    /// 页面里换过对话后前面留着一个藏起来的输入框（不在对话滚动区域里，里面还可能有旧的字）：照样收显示着的那个。
    func testAHiddenLeftoverComposerDoesNotStopTheTuck() async throws {
        let recorder = Recorder()
        let web = try await page(threadPage, recorder: recorder)
        _ = try await js(web, """
        window.__ccAutoHideIdleMs = 150;
        document.body.insertAdjacentHTML('afterbegin',
          '<div style="display:none"><form data-chatgpt-composer><div contenteditable="true"><p>old</p></div></form></div>'); 0
        """)
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        try await jump(web, to: 1500)
        try await Task.sleep(for: .milliseconds(400))
        let tucked = try await composerOut(web)
        XCTAssertEqual(tucked, true)
        XCTAssertEqual(barMessages(recorder), ["composerTuckIdle"])
    }

    /// 窄排版（小窗）也收（用户 11-29）。
    func testTheNarrowLayoutTucksToo() async throws {
        let recorder = Recorder()
        let web = try await threadWithAutoHide(recorder, width: 720)
        for top in [1400, 1300] { try await scroll(web, to: top) }
        let v1 = try await composerOut(web)
        XCTAssertEqual(v1, true)
        try await scroll(web, to: 1340)
        XCTAssertEqual(barMessages(recorder), ["composerTuck", "composerShowDown"])
    }

    /// 别的滚动区域（侧栏的列表这类，里面没有输入框）不算。
    func testOtherScrollingAreasAreIgnored() async throws {
        let recorder = Recorder()
        let web = try await page("""
        <html><body style="margin:0"><nav id="list" style="height:300px; overflow-y:auto"><div style="height:3000px"></div></nav>
        <form data-chatgpt-composer><textarea></textarea></form></body></html>
        """, recorder: recorder)
        try await widen(web, to: 1100)
        _ = try await js(web, AdapterScripts.autoHideUserScript)
        _ = try await asyncJS(web, "document.getElementById('list').scrollTop = 2000; await new Promise(r => setTimeout(r, 60));")
        for top in [1800, 1600, 1800, 2000] {
            _ = try await asyncJS(web, """
            const l = document.getElementById('list');
            l.dispatchEvent(new WheelEvent('wheel', { deltaY: \(top) - l.scrollTop, bubbles: true }));
            l.scrollTop = \(top); await new Promise(r => setTimeout(r, 60));
            """)
        }
        XCTAssertTrue(barMessages(recorder).isEmpty)
    }

    func testQuickHideCanBeInjectedTwiceAndRemoved() async throws {
        let web = try await page(chatHeader)
        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        let styles = try await js(web, "document.querySelectorAll('#cc-quick-hide').length") as? Int
        XCTAssertEqual(styles, 1)
        _ = try await js(web, "window.__ccRemoveQuickHide(); 0")
        let shown = try await displays(web)
        XCTAssertFalse(shown.contains("none"), "关闭网页增强时恢复原样")
    }

    /// 顶部“新建对话”点的就是这个官方入口：藏起来以后也要能用。
    func testTopBarNewChatStillWorksWhenTheOfficialButtonIsHidden() async throws {
        let web = try await page(chatHeader)
        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        let value = try await asyncJS(web, AdapterScripts.newChat)
        XCTAssertTrue(try XCTUnwrap(value as? String).contains(#""clicked":true"#))
        let opened = try await js(web, "document.body.dataset.opened") as? String
        XCTAssertEqual(opened, "1")
    }

    /// 诊断报告里能看出藏没藏住：样式在不在、藏了几个、页面宽度；认不出时列出顶部控件的 data-testid（不含文字）。
    func testProbeReportsWhetherTheButtonsAreHidden() async throws {
        let web = try await page(chatHeader)
        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        let probe = try await asyncJS(web, AdapterScripts.probe)
        let json = try XCTUnwrap(probe as? String)
        let hits = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["hits"] as? [String: String])
        XCTAssertEqual(hits["quickHide"], "1/2/720")
        XCTAssertEqual(hits["headerIds"], "model-switcher-dropdown-button", "藏起来的不列，只列看得见的")
    }

    /// 1551 实测：真实页头的控件都没有 data-testid，新建按钮是 `button[aria-label="New chat"]`。
    /// 1606 实测：侧栏按钮的说明是“Show sidebar”，页头有两个看得见的这种元素（标签类型未知，所以一个用 button、一个用 role=button）。
    private let labelledHeader = """
    <header>
      <button aria-label="Show sidebar"><svg width="16" height="16"></svg></button>
      <div role="button" aria-label="Show sidebar"><svg width="16" height="16"></svg></div>
      <button aria-label="New chat"><svg width="16" height="16"></svg></button>
      <button aria-label="Model selector">Model 9</button>
      <button aria-label="Open conversation options"><svg width="16" height="16"></svg></button>
    </header><main>x</main>
    """

    /// 页头那一条里网页放进来的别的图标按钮（说明里是标题之类的内容）：只记 other，说明的原文不进探针的结果。
    func testProbeNeverCopiesUnknownIconLabels() async throws {
        let web = try await page("""
        <header><button aria-label="New chat"><svg width="16" height="16"></svg></button></header>
        <main style="position:fixed;top:0;left:200px">
          <button aria-label="Private sample title 4711"><svg width="16" height="16"></svg></button>
          <button><svg width="16" height="16"></svg></button>
        </main>
        """)
        let result = try await asyncJS(web, AdapterScripts.probe)
        let raw = try XCTUnwrap(result as? String)
        let hits = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["hits"] as? [String: String])
        XCTAssertEqual(hits["headerIcons"], "New chat|other|-")
        XCTAssertFalse(raw.contains("Private sample title"), "不认得的说明不出去")
        XCTAssertFalse(raw.contains("4711"))
    }

    func testQuickWindowHidesTheButtonsByTheirLabelsWhenThereAreNoTestIDs() async throws {
        let web = try await page(labelledHeader)
        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        let shown = try await js(web, "[...document.querySelectorAll('header > *')].map(b => getComputedStyle(b).display)") as? [String] ?? []
        XCTAssertEqual(shown.count, 5)
        XCTAssertEqual(shown[0], "none", "侧栏按钮")
        XCTAssertEqual(shown[1], "none", "侧栏按钮（role=button）")
        XCTAssertEqual(shown[2], "none", "新建按钮")
        XCTAssertNotEqual(shown[3], "none", "模型按钮不动")
        XCTAssertNotEqual(shown[4], "none", "别的图标按钮不动")
    }

    /// 认不出侧栏按钮时，探针列出页头看得见的图标按钮的说明（ChatGPT 自己的按钮名，不是用户内容）；带文字的控件只记一个 T，不读文字。
    func testProbeListsIconButtonLabelsButNeverText() async throws {
        let web = try await page(labelledHeader)
        let before = try await asyncJS(web, AdapterScripts.probe)
        let hits = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(XCTUnwrap(before as? String).utf8)) as? [String: Any])?["hits"] as? [String: String])
        XCTAssertEqual(hits["headerIcons"], "Show sidebar|Show sidebar|New chat|T|Open conversation options")
        XCTAssertFalse(try XCTUnwrap(before as? String).contains("Model 9"), "不读文字")

        _ = try await js(web, AdapterScripts.quickHideUserScript + "\n0")
        let after = try await asyncJS(web, AdapterScripts.probe)
        let hidden = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(XCTUnwrap(after as? String).utf8)) as? [String: Any])?["hits"] as? [String: String])
        XCTAssertEqual(hidden["headerIcons"], "T|Open conversation options")
        XCTAssertEqual(hidden["quickHide"], "1/3/720")
    }

    func testNewChatClicksOfficialControl() async throws {
        let web = try await page("""
        <main><a data-testid="create-new-chat-button" href="/" onclick="document.body.dataset.opened = '1'; return false">x</a></main>
        """)
        let value = try await asyncJS(web, AdapterScripts.newChat)
        let result = try XCTUnwrap(value as? String)
        XCTAssertTrue(result.contains(#""clicked":true"#), result)
        let opened = try await js(web, "document.body.dataset.opened") as? String
        XCTAssertEqual(opened, "1")
    }

    func testNewChatFallsBackToHomeLinkAndReportsMissingControl() async throws {
        let home = try await page(#"<a href="/" onclick="document.body.dataset.opened = '1'; return false">x</a>"#)
        let value = try await asyncJS(home, AdapterScripts.newChat)
        let found = try XCTUnwrap(value as? String)
        XCTAssertTrue(found.contains(#""hits":[0,0,0,0,1]"#), found)
        let opened = try await js(home, "document.body.dataset.opened") as? String
        XCTAssertEqual(opened, "1")

        let missing = try await page("<main>x</main>")
        let nothing = try await asyncJS(missing, AdapterScripts.newChat)
        let none = try XCTUnwrap(nothing as? String)
        XCTAssertTrue(none.contains(#""clicked":false"#), none)
    }

    private func newChatAdapter(_ web: WKWebView) -> ChatGPTAdapter {
        let name = "NewChatTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return ChatGPTAdapter(webView: web, diagnostics: Diagnostics(),
                              settings: AppSettings(defaults: UserDefaults(suiteName: name)!))
    }

    // The official UI can expose a composer before its URL reaches / (or use a different route).
    // A fast paste must not be followed by the caller's full-page fallback after one second.
    func testNewChatSlowRouteKeepsPastedDraftAndDoesNotRequestReload() async throws {
        let web = try await page("""
        <button data-testid="create-new-chat-button" onclick="document.querySelector('textarea').value = 'FAST-PASTE'">New</button>
        <textarea name="prompt"></textarea>
        """, path: "/c/old")
        let adapter = newChatAdapter(web)
        let handled = await adapter.openNewChatInPage()
        XCTAssertTrue(handled, "A dispatched click must never trigger the caller's full-page fallback")
        XCTAssertEqual(web.url?.path, "/c/old", "Simulate a route that has not reached the home URL")
        let draft = try await js(web, "document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "FAST-PASTE")
    }

    func testConcurrentNewChatRequestsClickOnlyOnce() async throws {
        let web = try await page("""
        <button data-testid="create-new-chat-button" onclick="this.dataset.clicks = Number(this.dataset.clicks || 0) + 1">New</button>
        """, path: "/c/old")
        let adapter = newChatAdapter(web)
        async let first = adapter.openNewChatInPage()
        async let second = adapter.openNewChatInPage()
        let results = await [first, second]
        XCTAssertEqual(results, [true, true])
        let clicks = try await js(web, "document.querySelector('button').dataset.clicks") as? String
        XCTAssertEqual(clicks, "1")
    }

    func testNewChatUnknownScriptResultDoesNotRequestReload() async throws {
        let web = try await page("""
        <button data-testid="create-new-chat-button" onclick="document.body.dataset.clicked = 'yes'">New</button>
        """, path: "/c/old")
        // Simulate losing the result after a successful click in the isolated content world.
        _ = try await js(web, "JSON.stringify = () => undefined; true")
        let handled = await newChatAdapter(web).openNewChatInPage()
        XCTAssertTrue(handled, "An unknown result is not evidence that it is safe to reload")
        let clicked = try await js(web, "document.body.dataset.clicked") as? String
        XCTAssertEqual(clicked, "yes")
    }

    func testNewChatMissingControlStillAllowsFallback() async throws {
        let web = try await page("<main>No new-chat control</main>", path: "/c/old")
        let handled = await newChatAdapter(web).openNewChatInPage()
        XCTAssertFalse(handled)
    }

    // Normal case: the official control switches to / in the page. A second request on / does not click again,
    // and a draft typed on the new page stays.
    func testNewChatInPageSwitchSucceedsAndRepeatOnHomeIsANoOp() async throws {
        let web = try await page("""
        <button data-testid="create-new-chat-button" onclick="this.dataset.clicks = Number(this.dataset.clicks || 0) + 1; history.pushState({}, '', '/')">New</button>
        <textarea name="prompt"></textarea>
        """, path: "/c/old")
        let adapter = newChatAdapter(web)
        let first = await adapter.openNewChatInPage()
        XCTAssertTrue(first)
        XCTAssertEqual(web.url?.path, "/")
        _ = try await js(web, "document.querySelector('textarea').value = 'NEW-DRAFT'; true")
        let second = await adapter.openNewChatInPage()
        XCTAssertTrue(second)
        let clicks = try await js(web, "document.querySelector('button').dataset.clicks") as? String
        XCTAssertEqual(clicks, "1", "Already on the new-chat page: no second click")
        let draft = try await js(web, "document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "NEW-DRAFT")
    }

    // Script timeout: the page's main thread is busy longer than the adapter's 2.5 s limit. The result is unknown,
    // so the caller must not reload; a draft typed after the page recovers stays.
    func testNewChatScriptTimeoutDoesNotRequestReload() async throws {
        let web = try await page("""
        <button data-testid="create-new-chat-button" onclick="const t = Date.now(); while (Date.now() - t < 3200) {}">New</button>
        <textarea name="prompt"></textarea>
        """, path: "/c/old")
        let started = Date()
        let handled = await newChatAdapter(web).openNewChatInPage()
        XCTAssertTrue(handled, "A timed-out click is not evidence that it is safe to reload")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0, "The adapter gives up at its own timeout")
        try await Task.sleep(for: .milliseconds(1200))
        _ = try await js(web, "document.querySelector('textarea').value = 'AFTER-TIMEOUT'; true")
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(web.url?.path, "/c/old", "Result unknown: the page is left as it is, not counted as a new chat")
        let draft = try await js(web, "document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "AFTER-TIMEOUT")
    }

    // Page change while waiting for the route (AppDelegate invalidates the adapter on every main-frame path change):
    // stop waiting at once and do not ask for a reload.
    func testNewChatPageChangeWhileWaitingDoesNotRequestReload() async throws {
        let web = try await page("""
        <button data-testid="create-new-chat-button" onclick="document.body.dataset.clicked = 'yes'">New</button>
        <textarea name="prompt"></textarea>
        """, path: "/c/old")
        let adapter = newChatAdapter(web)
        let started = Date()
        async let handled = adapter.openNewChatInPage()
        try await Task.sleep(for: .milliseconds(300))
        _ = try await js(web, "history.pushState({}, '', '/c/other'); document.querySelector('textarea').value = 'SWITCHED-DRAFT'; true")
        adapter.invalidate()
        let result = await handled
        XCTAssertTrue(result)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.9, "Stops waiting as soon as the page changes")
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(web.url?.path, "/c/other")
        let draft = try await js(web, "document.querySelector('textarea').value") as? String
        XCTAssertEqual(draft, "SWITCHED-DRAFT")
    }

    func testCaretRestoredAfterWakeWhenItJumpedToStart() async throws {
        let web = try await page(caretPage)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, caretHelpers)
        // 中间位置也要恢复，并跨越每次显示时的重复注入
        _ = try await js(web, "window.__place(12); window.__setVis('hidden'); true")
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, "window.__place(0); window.__setVis('visible'); true")
        try await Task.sleep(for: .milliseconds(1100))
        let at = try await js(web, "window.__at()") as? Int
        XCTAssertEqual(at, 12)
        let trace = try await js(web, "JSON.stringify(window.__ccEscLog)") as? String ?? ""
        XCTAssertTrue(trace.contains("caret-restored"))
        XCTAssertFalse(trace.contains("SECRET"), "轨迹不含内容")
        XCTAssertFalse(trace.contains("\"at\""), "轨迹不含偏移量")
    }

    func testCaretLeftAloneWhenUserTypedComposedOrItDidNotJump() async throws {
        let web = try await page(caretPage)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, caretHelpers)
        func cycle(_ duringHidden: String) async throws -> Int? {
            _ = try await js(web, "window.__place(5); window.__setVis('hidden'); \(duringHidden) window.__setVis('visible'); true")
            try await Task.sleep(for: .milliseconds(1100))
            return try await js(web, "window.__at()") as? Int
        }
        let moved = try await cycle("window.__place(3);")
        XCTAssertEqual(moved, 3, "光标不在开头：不是这个问题，不动")
        let typed = try await cycle("document.querySelector('p').append('x'); window.__place(0);")
        XCTAssertEqual(typed, 0, "内容变了：不恢复")
        _ = try await js(web, "document.getElementById('composer').dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true })); true")
        let composing = try await cycle("window.__place(0);")
        XCTAssertEqual(composing, 0, "组词中：不动")
    }

    func testPlainEscapeMatching() throws {
        func key(_ flags: NSEvent.ModifierFlags, _ code: UInt16 = 53) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(ChatWindowController.isPlainEscape(try key([])))
        XCTAssertTrue(ChatWindowController.isPlainEscape(try key(.capsLock)))
        XCTAssertFalse(ChatWindowController.isPlainEscape(try key(.command)))
        XCTAssertFalse(ChatWindowController.isPlainEscape(try key(.shift)))
        XCTAssertFalse(ChatWindowController.isPlainEscape(try key([], 13)))
    }

    func testModeShortcutMatching() throws {
        func key(_ chars: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 3))
        }
        let standard = HotKeyCombo.modeStandard
        XCTAssertTrue(ChatWindowController.isModeShortcut(try key("f", [.command, .control]), combo: standard))
        XCTAssertTrue(ChatWindowController.isModeShortcut(try key("f", [.command, .control, .function]), combo: standard), "部分键盘带 fn 标志")
        XCTAssertTrue(ChatWindowController.isModeShortcut(try key("f", [.command, .control, .capsLock]), combo: standard))
        XCTAssertFalse(ChatWindowController.isModeShortcut(try key("f", .command), combo: standard), "⌘F 留给网页查找")
        XCTAssertFalse(ChatWindowController.isModeShortcut(try key("F", [.command, .shift]), combo: standard))
        XCTAssertFalse(ChatWindowController.isModeShortcut(try key("f", [.command, .control, .option]), combo: standard))
    }

    /// 用户改了切换键之后，只认新的组合。按键位匹配，和录制时一致，不随输入法或键盘布局变。
    func testModeShortcutFollowsTheSetting() throws {
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: code))
        }
        let controlOptionJ = HotKeyCombo(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: UInt32(controlKey | optionKey))
        XCTAssertTrue(ChatWindowController.isModeShortcut(try key(UInt16(kVK_ANSI_J), [.control, .option]), combo: controlOptionJ))
        XCTAssertFalse(ChatWindowController.isModeShortcut(try key(UInt16(kVK_ANSI_F), [.control, .command]), combo: controlOptionJ))
        XCTAssertFalse(ChatWindowController.isModeShortcut(try key(UInt16(kVK_ANSI_J), [.control]), combo: controlOptionJ))
    }

    func testCommandWMatching() throws {
        func key(_ chars: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 13))
        }
        XCTAssertTrue(ChatWindowController.isCloseShortcut(try key("w", .command)))
        XCTAssertTrue(ChatWindowController.isCloseShortcut(try key("w", [.command, .capsLock])))
        XCTAssertFalse(ChatWindowController.isCloseShortcut(try key("w", [.command, .shift])))
        XCTAssertFalse(ChatWindowController.isCloseShortcut(try key("w", [.command, .option])))
        XCTAssertFalse(ChatWindowController.isCloseShortcut(try key("w", [])))
        XCTAssertFalse(ChatWindowController.isCloseShortcut(try key("q", .command)))
    }

    /// 切模式时窗口留在原屏幕（用户报告：⌘K 放大后跳到另一块屏幕，鼠标当时在那块屏幕上）。只有唤醒才跟随鼠标。
    func testVisibleWindowKeepsItsScreenWhenSwitchingMode() {
        func pick(_ modeChanged: Bool, _ visible: Bool, _ current: String?) -> String {
            ChatWindowController.screenForShow(modeChanged: modeChanged, windowVisible: visible, current: current, underMouse: "mouse")
        }
        XCTAssertEqual(pick(true, true, "window"), "window", "切模式留在原屏幕")
        XCTAssertEqual(pick(true, true, nil), "mouse", "窗口不在任何屏幕上时才看鼠标")
        XCTAssertEqual(pick(true, false, "window"), "mouse", "隐藏时切模式等于唤醒")
        XCTAssertEqual(pick(false, false, "window"), "mouse", "唤醒跟随鼠标")
        XCTAssertEqual(pick(false, true, "window"), "mouse", "激活已可见窗口保持原有行为")
    }

    /// “+” 的官方层没有 role，也不在 Radix 包装里（1032 实测）：一层 display:contents，一层 fixed，里面才是标记。
    private func plusLayer(_ items: String = "<button id=\"pi\">Add</button><img id=\"pimg\" alt=\"\">") -> String {
        "<div id=\"portal\" style=\"display:contents\"><div style=\"position:fixed\"><div data-composer-overlay-floating-ui id=\"layer\"><div data-mention-list-scroll-area>\(items)</div></div></div></div>"
    }

    private let plusOpener = """
        document.querySelector('form').insertAdjacentHTML('beforeend', '<button type="button" id="plus" aria-expanded="true" data-state="open">+</button>');
        """

    /// 用户报告：“+” 开着时按 Esc 关掉了整个窗口。网页标记已处理也好、没标记也好，这次 Esc 都归网页。
    func testEscapeWithPlusLayerOpenKeepsWindow() async throws {
        let recorder = Recorder()
        let web = try await page(fixture, recorder: recorder)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        let esc = "document.getElementById('composer').dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true })); true"
        _ = try await js(web, """
            \(plusOpener) document.body.insertAdjacentHTML('beforeend', `\(plusLayer())`);
            const t = document.getElementById('composer'); t.focus();
            t.addEventListener('keydown', e => { if (e.key === 'Escape') e.preventDefault(); });
            \(esc)
            """)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(recorder.types.contains("escape"), "“+” 开着不得隐藏窗口")
        _ = try await js(web, "document.getElementById('portal').remove(); document.getElementById('plus').remove(); \(esc)")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.types.filter { $0 == "escape" }.count, 1, "关闭后仍按设置隐藏")
    }

    /// 官方搜索框（1115 Chrome 实测）：body 下一层 display:contents，里面是遮暗层和 dialog；输入框是 combobox，结果在 listbox。
    private func searchPortal(_ extra: String = "") -> String {
        "<div id=\"portal\" style=\"display:contents\"><div id=\"dim\" aria-hidden=\"true\" style=\"position:fixed;inset:0\"></div><div role=\"dialog\" aria-modal=\"true\" id=\"box\" style=\"position:fixed;top:50px\"><input role=\"combobox\" aria-autocomplete=\"list\" aria-controls=\"r\" id=\"q\"><div role=\"listbox\" id=\"r\"><a href=\"/c/old?src=history_search\" id=\"hit\">Title</a></div>\(extra)</div></div>"
    }

    func testEscapeInQuickSearchClosesItAndKeepsWindow() async throws {
        let recorder = Recorder()
        let web = try await page(fixture, recorder: recorder)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        let closed = try await js(web, """
            document.body.insertAdjacentHTML('beforeend', `\(searchPortal())`);
            const q = document.getElementById('q'); q.focus();
            document.addEventListener('keydown', e => { if (e.key === 'Escape') { e.preventDefault(); document.getElementById('portal')?.remove(); } });
            q.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true }));
            !document.getElementById('portal')
            """) as? Bool
        XCTAssertEqual(closed, true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(recorder.types.contains("escape"), "不得隐藏窗口")
    }

    func testEscapeReinjectionAndDisable() async throws {
        let web = try await page(fixture)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        _ = try await js(web, AdapterScripts.escapeUserScript)
        let installed = try await js(web, "typeof window.__ccRemoveEscape === 'function'") as? Bool
        XCTAssertEqual(installed, true)
        _ = try await js(web, "window.__ccRemoveEscape()")
        let removed = try await js(web, "typeof window.__ccRemoveEscape === 'undefined'") as? Bool
        XCTAssertEqual(removed, true)
    }
}
