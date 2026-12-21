import XCTest
import WebKit
@testable import ClassicCompanion

/// 网页增强注入的脚本只在 origin 是 https://chatgpt.com 的页面上做事（WebRuntime.EnhancementScript.onlyOnChatGPT）。
/// 三条路都核对：登记的用户脚本（标签页和共用登记的弹窗）、applyEnhancementScripts() 对已打开页面的马上执行、
/// 加载完成后 ensureEscapeScript() 的再注入。别的 origin 上：没有还原函数和全局对象、没有样式和朗读按钮、页面世界的 play()/pause()
/// 和 URL.createObjectURL 还是原来的，按 Esc 也不往应用发消息。
/// 真实的 WebKit，但网页视图不放进窗口（不开窗口、不上屏）；本地 html，不联网。
@MainActor
final class EnhancementScriptOriginTests: XCTestCase {
    private let chat = URL(string: "https://chatgpt.com/")!
    private let google = URL(string: "https://accounts.google.com/")!

    private func runtime(enhancements: Bool) -> (WebRuntime, Diagnostics, AppSettings) {
        let name = "EnhancementScriptOriginTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        settings.webEnhancements = enhancements
        let diagnostics = Diagnostics()
        let runtime = WebRuntime(diagnostics: diagnostics, settings: settings, watchesNetwork: false)
        addTeardownBlock { runtime.close() }
        return (runtime, diagnostics, settings)
    }

    private func load(_ web: WKWebView, at url: URL) async throws {
        web.loadHTMLString("<html><body><p>x</p></body></html>", baseURL: url)
        let deadline = Date().addingTimeInterval(8)
        while web.isLoading || web.url != url, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(web.isLoading, "页面没有加载完")
        XCTAssertEqual(web.url, url)
    }

    /// 隔离世界里装的东西：四个还原函数、朗读按钮的标记、阅读位置，和三段样式的个数；
    /// 应用自己朗读的脚本（speakBlockUserScript）的还原函数、“从这里朗读”的入口，和它加的三个元素（朗读按钮、回答的朗读按钮、控制条）的个数；
    /// 折叠回答（collapseAnswerUserScript）的还原函数和它的按钮的个数。
    private static let isolatedMarkers = """
    [typeof window.__ccRemoveEscape, typeof window.__ccRemoveQuickHide, typeof window.__ccRemoveCodeFont,
     typeof window.__ccRemoveAutoHide, typeof window.__ccReadAloudStart, typeof window.__ccReadingHold,
     document.querySelectorAll('#cc-quick-hide, #cc-code-font, #cc-auto-hide').length,
     typeof window.__ccRemoveSpeakBlock, typeof window.__ccReadFrom,
     document.querySelectorAll('#cc-speak-block, #cc-read-answer, #cc-reader-bar').length,
     typeof window.__ccRemoveCollapse, document.querySelectorAll('#cc-collapse-answer').length].join()
    """
    /// 页面世界里装的东西：两个还原函数，play()、pause()、URL.createObjectURL 是不是原来的（原生函数），
    /// 应用用来调朗读速度和让路的两个函数，和给控制条看的 html 属性。
    private static let pageMarkers = """
    [typeof window[Symbol.for('cc.readAloudReleaseMediaKey')], typeof window[Symbol.for('cc.readAloudCleanStart')],
     /\\[native code\\]/.test(HTMLMediaElement.prototype.play), /\\[native code\\]/.test(HTMLMediaElement.prototype.pause),
     /\\[native code\\]/.test(URL.createObjectURL),
     typeof window[Symbol.for('cc.readAloudRate')], typeof window[Symbol.for('cc.readAloudHold')],
     document.documentElement.hasAttribute('data-cc-read-aloud')].join()
    """
    private static let installed = ["function,function,function,function,boolean,object,3,function,function,3,function,1",
                                    "function,function,false,false,false,function,function,false"]
    private static let absent = ["undefined,undefined,undefined,undefined,undefined,undefined,0,undefined,undefined,0,undefined,0",
                                 "undefined,undefined,true,true,true,undefined,undefined,false"]

    private func markers(_ web: WKWebView) async throws -> [String] {
        [try await web.evaluateJavaScript(Self.isolatedMarkers, contentWorld: .defaultClient) as? String ?? "?",
         try await web.evaluateJavaScript(Self.pageMarkers, contentWorld: .page) as? String ?? "?"]
    }

    /// 加载完成后 ensureEscapeScript() 写的“Esc 脚本就位=…”那一行（等它回来）。
    private func escReadyLine(_ d: Diagnostics) async throws -> String? {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let line = d.entries.first(where: { $0.category == "esc" && $0.message.hasPrefix("Esc 脚本就位=") }) {
                return line.message
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// 标签页：登记的用户脚本加上加载完成后的再注入。chatgpt.com 上都装上，Google 登录页上一样都没有、就位检查是 false。
    func testATabInstallsTheScriptsOnChatGPTOnly() async throws {
        let (onChat, chatLog, _) = runtime(enhancements: true)
        try await load(onChat.webView, at: chat)
        let chatReady = try await escReadyLine(chatLog)
        XCTAssertEqual(chatReady, "Esc 脚本就位=true")
        let chatState = try await markers(onChat.webView)
        XCTAssertEqual(chatState, Self.installed, "chatgpt.com 上装上了")

        let (onGoogle, googleLog, _) = runtime(enhancements: true)
        try await load(onGoogle.webView, at: google)
        let googleReady = try await escReadyLine(googleLog)
        XCTAssertEqual(googleReady, "Esc 脚本就位=false", "加载完成后的再注入也不装")
        let googleState = try await markers(onGoogle.webView)
        XCTAssertEqual(googleState, Self.absent, "别的 origin 上一样都没有")
    }

    /// 已经打开的页面上打开网页增强：applyEnhancementScripts() 马上执行的那一遍，也只在 chatgpt.com 上装。
    func testTurningEnhancementsOnInstallsOnAnOpenChatGPTPageOnly() async throws {
        for (url, expected) in [(chat, Self.installed), (google, Self.absent)] {
            let (runtime, _, settings) = runtime(enhancements: false)
            try await load(runtime.webView, at: url)
            let before = try await markers(runtime.webView)
            XCTAssertEqual(before, Self.absent, "关着时加载的页面上什么都没有")
            settings.webEnhancements = true
            runtime.applyEnhancementScripts()
            let after = try await markers(runtime.webView)
            XCTAssertEqual(after, expected, "\(url)")
        }
    }

    /// 登录弹窗和标签页共用脚本登记：弹窗打开 Google 登录页时一样都不装，打开 chatgpt.com 时照装。弹窗的窗口从不显示。
    func testAPopupOnAnotherOriginGetsNothing() async throws {
        let (runtime, _, _) = runtime(enhancements: true)
        func popup() -> WKWebView {
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: runtime.webView.configuration)
            let window = NSWindow(contentRect: web.frame, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = web
            runtime.adoptPopupForTesting(window)
            return web
        }
        let signIn = popup(), chatPopup = popup()
        try await load(runtime.webView, at: chat)
        try await load(signIn, at: google)
        try await load(chatPopup, at: chat)
        let signInState = try await markers(signIn)
        XCTAssertEqual(signInState, Self.absent, "Google 登录页的弹窗里一样都没有")
        let chatPopupState = try await markers(chatPopup)
        XCTAssertEqual(chatPopupState, Self.installed, "chatgpt.com 的弹窗里照装")
        let tabState = try await markers(runtime.webView)
        XCTAssertEqual(tabState, Self.installed)
    }

    /// 别的 origin 上按 Esc：不往应用发消息（消息桥连拒绝的那一行都没有）。chatgpt.com 上照常请求隐藏窗口。
    func testEscOnAnotherOriginSendsNothingToTheApp() async throws {
        let press = "document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', bubbles: true })); 0"
        for (url, expected) in [(chat, 1), (google, 0)] {
            let (runtime, diagnostics, _) = runtime(enhancements: true)
            var requests = 0
            runtime.onEscapeRequest = { requests += 1 }
            try await load(runtime.webView, at: url)
            _ = try await escReadyLine(diagnostics)
            _ = try await runtime.webView.evaluateJavaScript(press, contentWorld: .page)
            // 消息是异步送来的：多等两次来回。
            for _ in 0..<2 { _ = try await runtime.webView.evaluateJavaScript("0") }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(requests, expected, "\(url)")
            XCTAssertFalse(diagnostics.entries.contains { $0.category == "bridge" }, "\(url) 没有发来消息")
        }
    }

    /// 加载后的渲染自检也只在 https://chatgpt.com 的页面上做：别的网站上不发脚本、不写“自检”那一行。
    func testTheRenderCheckRunsOnlyOnChatGPTPages() async throws {
        for (url, expected) in [(chat, 1), (google, 0)] {
            let (runtime, diagnostics, _) = runtime(enhancements: true)
            try await load(runtime.webView, at: url)
            runtime.runRenderCheck()
            _ = try await runtime.webView.evaluateJavaScript("0")   // 排在自检后面：它回来时自检的结果已经回来
            XCTAssertEqual(diagnostics.entries.filter { $0.category == "render" }.count, expected, "\(url)")
        }
    }

    /// 朗读速度只告诉 https://chatgpt.com 的页面。两个世界里各放一个记数字的函数（页面世界那个名字网站自己可以占）：
    /// chatgpt.com 上都收到速度，别的网站上都收不到。
    func testTheReadAloudSpeedGoesOnlyToChatGPTPages() async throws {
        let rate = WebRuntime.readAloudRate
        for (url, expected) in [(chat, [rate, rate]), (google, [-1, -1])] {
            let (runtime, _, _) = runtime(enhancements: true)
            let web = runtime.webView
            try await load(web, at: url)
            _ = try await web.evaluateJavaScript("window.__ccReadAloudSpeed = (title, r) => { window.__ccGot = r }; 0", contentWorld: .defaultClient)
            _ = try await web.evaluateJavaScript("window[Symbol.for('cc.readAloudRate')] = r => { window.__ccGot = r }; 0", contentWorld: .page)
            runtime.applyReadAloudRate()
            // 排在那两次调用后面：回来时它们已经执行过。
            let isolated = try await web.evaluateJavaScript("window.__ccGot ?? -1", contentWorld: .defaultClient) as? Double
            let page = try await web.evaluateJavaScript("window.__ccGot ?? -1", contentWorld: .page) as? Double
            XCTAssertEqual([isolated ?? -2, page ?? -2], expected, "\(url)")
        }
    }

    /// 右键菜单的“从这里朗读”：只在 https://chatgpt.com 的页面上、网页增强开着时加。关掉开关后（不用重新加载）就不再加。
    func testReadFromHereIsInTheMenuOnlyOnChatGPTWithEnhancementsOn() async throws {
        let title = L10n.string("menu.readFromHere")
        func offered(_ web: CompanionWebView) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let menu = NSMenu()
            web.willOpenMenu(menu, with: event)
            let inMenu = menu.items.contains { $0.title == title }
            XCTAssertEqual(inMenu, web.offersReadFromHere)
            return inMenu
        }
        for (url, enhancements, expected) in [(chat, true, true), (chat, false, false), (google, true, false)] {
            let (runtime, _, settings) = runtime(enhancements: enhancements)
            let web = try XCTUnwrap(runtime.webView as? CompanionWebView)
            try await load(web, at: url)
            XCTAssertEqual(try offered(web), expected, "\(url) 网页增强=\(enhancements)")
            settings.webEnhancements = false
            XCTAssertFalse(try offered(web), "\(url) 关掉以后")
        }
    }
}
