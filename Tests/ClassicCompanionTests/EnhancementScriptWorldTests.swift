import XCTest
import WebKit
@testable import ClassicCompanion

/// 网页增强注入的脚本在哪个世界（WebRuntime.enhancementScripts），以及“网页增强”关着时自动在网页里跑的东西。
/// 页面世界的脚本网页自己看得见、改得了：这里把它们固定成朗读播放器那两段。以后要加页面世界的脚本，这个测试会失败，
/// 提醒同步 AdapterScripts.swift 文件头、WebRuntime.enhancementScripts 的说明和 docs/review.md 第 2 条。
/// 真实的 WebKit，但网页视图不放进窗口（不开窗口、不上屏）。
@MainActor
final class EnhancementScriptWorldTests: XCTestCase {
    private func runtime(enhancements: Bool) -> (WebRuntime, Diagnostics) {
        let name = "EnhancementScriptWorldTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        settings.webEnhancements = enhancements
        let diagnostics = Diagnostics()
        let runtime = WebRuntime(diagnostics: diagnostics, settings: settings, watchesNetwork: false)
        addTeardownBlock { runtime.close() }
        return (runtime, diagnostics)
    }

    /// 页面世界里正是朗读播放器那两段，都在文档开始时注入；别的都在隔离世界。
    func testOnlyTheTwoReadAloudPlayerScriptsRunInThePageWorld() {
        let page = WebRuntime.enhancementScripts.filter { $0.world == .page }
        XCTAssertEqual(page.map(\.source), [AdapterScripts.readAloudCleanStartUserScript,
                                            AdapterScripts.readAloudReleaseMediaKeyUserScript])
        XCTAssertTrue(page.allSatisfy { $0.injectionTime == .atDocumentStart })
        XCTAssertTrue(page.allSatisfy { $0.contentWorld == .page })
        let isolated = WebRuntime.enhancementScripts.filter { $0.world == .isolated }
        XCTAssertEqual(isolated.count, WebRuntime.enhancementScripts.count - 2)
        XCTAssertTrue(isolated.allSatisfy { $0.contentWorld == .defaultClient })
    }

    /// 文档里说页面世界那两段不发请求、不碰存储、不往原生发消息：源码里没有这些调用。
    func testThePageWorldScriptsMakeNoRequestsAndSendNothingToTheApp() {
        let banned = ["messageHandlers", "fetch(", "XMLHttpRequest", "sendBeacon", "WebSocket",
                      "localStorage", "sessionStorage", "indexedDB", "document.cookie"]
        for script in WebRuntime.enhancementScripts where script.world == .page {
            for word in banned {
                XCTAssertFalse(script.source.contains(word), "页面世界的脚本里有 \(word)")
            }
        }
    }

    /// 运行时注入的正是这张表（同样的顺序、同样的注入时机），没有表外的脚本；网页增强关着时一段都不注入。
    /// 注入的是包上 origin 判断的那一份（injectedSource，见 EnhancementScriptOriginTests）。
    /// WKUserScript 不公开它的世界，世界由表决定（applyEnhancementScripts() 按表里的世界注入）。
    func testTheRuntimeInjectsExactlyTheTable() {
        let (on, _) = runtime(enhancements: true)
        let injected = on.webView.configuration.userContentController.userScripts
        XCTAssertEqual(injected.map(\.source), WebRuntime.enhancementScripts.map(\.injectedSource))
        XCTAssertTrue(injected.allSatisfy { $0.source.hasPrefix("if (location.origin === 'https://chatgpt.com') {\n") })
        XCTAssertEqual(injected.map(\.injectionTime), WebRuntime.enhancementScripts.map(\.injectionTime))
        XCTAssertTrue(injected.allSatisfy(\.isForMainFrameOnly))

        let (off, _) = runtime(enhancements: false)
        XCTAssertTrue(off.webView.configuration.userContentController.userScripts.isEmpty)
    }

    private func load(_ web: WKWebView) async throws {
        web.loadHTMLString("<html><body><p>x</p></body></html>", baseURL: URL(string: "https://chatgpt.com/"))
        let deadline = Date().addingTimeInterval(8)
        while web.isLoading || web.url == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(web.isLoading, "页面没有加载完")
    }

    private func renderLines(_ d: Diagnostics) -> Int { d.entries.filter { $0.category == "render" }.count }

    /// 渲染自检只为诊断日志：网页增强开着时写“自检”那一行，关着时不发脚本、不写。
    /// 直接调用到点时跑的那个函数（runRenderCheck），不等 3 秒的定时器。
    func testTheRenderCheckRunsOnlyWithEnhancementsOn() async throws {
        let (on, onLog) = runtime(enhancements: true)
        try await load(on.webView)
        on.runRenderCheck()
        _ = try await on.webView.evaluateJavaScript("0")   // 排在自检后面：它回来时自检的结果已经回来
        XCTAssertEqual(renderLines(onLog), 1, "开着时写自检那一行")

        let (off, offLog) = runtime(enhancements: false)
        try await load(off.webView)
        off.runRenderCheck()
        _ = try await off.webView.evaluateJavaScript("0")
        XCTAssertEqual(renderLines(offLog), 0, "关着时不跑自检")
    }

    /// 自检已经发出、结果还没回来时关掉网页增强：结果回来也不写。
    func testARenderCheckAlreadySentIsNotLoggedAfterTheSwitchGoesOff() async throws {
        let name = "EnhancementScriptWorldTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        settings.webEnhancements = true
        let diagnostics = Diagnostics()
        let runtime = WebRuntime(diagnostics: diagnostics, settings: settings, watchesNetwork: false)
        addTeardownBlock { runtime.close() }
        try await load(runtime.webView)
        runtime.runRenderCheck()
        settings.webEnhancements = false                         // 结果是异步回来的：这时还没回来
        _ = try await runtime.webView.evaluateJavaScript("0")
        XCTAssertEqual(renderLines(diagnostics), 0, "发出以后关掉的，不写")
    }

    /// 开着的弹窗和这一页共用脚本登记，加载时也装了这些脚本：关掉网页增强时，弹窗里装上的一并还原。
    /// 弹窗的窗口从不显示。
    func testTurningEnhancementsOffAlsoRestoresOpenPopups() async throws {
        let name = "EnhancementScriptWorldTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: name)!)
        settings.webEnhancements = true
        let runtime = WebRuntime(diagnostics: Diagnostics(), settings: settings, watchesNetwork: false)
        addTeardownBlock { runtime.close() }
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: runtime.webView.configuration)
        let window = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = popup
        runtime.adoptPopupForTesting(window)
        try await load(runtime.webView)
        try await load(popup)

        let pageWorld = "[typeof window[Symbol.for('cc.readAloudReleaseMediaKey')], typeof window[Symbol.for('cc.readAloudCleanStart')]].join()"
        let isolated = "[typeof window.__ccRemoveEscape, typeof window.__ccRemoveSpeakBlock, typeof window.__ccRemoveCollapse].join()"
        func installed(_ web: WKWebView) async throws -> [String] {
            [try await web.evaluateJavaScript(pageWorld, contentWorld: .page) as? String ?? "?",
             try await web.evaluateJavaScript(isolated, contentWorld: .defaultClient) as? String ?? "?"]
        }
        for web in [runtime.webView, popup] {
            let state = try await installed(web)
            XCTAssertEqual(state, ["function,function", "function,function,function"], "开着时装上了")
        }
        settings.webEnhancements = false
        runtime.applyEnhancementScripts()
        for web in [runtime.webView, popup] {
            let state = try await installed(web)
            XCTAssertEqual(state, ["undefined,undefined", "undefined,undefined,undefined"], "关掉后还原了")
        }
    }

    /// 开着时再套用一次（比如换了“Esc 隐藏窗口”）：朗读的三段不重装（它们记着正在读什么、正在播哪个），别的照常重装。
    /// 在装好的函数上做个记号，再套用一次后看记号还在不在。
    func testReapplyingWithEnhancementsOnKeepsTheReadAloudScripts() async throws {
        let (runtime, _) = runtime(enhancements: true)
        try await load(runtime.webView)
        let web = runtime.webView
        let pageMark = "[Symbol.for('cc.readAloudReleaseMediaKey'), Symbol.for('cc.readAloudCleanStart')].map(k => window[k] && window[k].ccMark).join()"
        let isolatedMark = "[window.__ccRemoveSpeakBlock, window.__ccRemoveCollapse, window.__ccRemoveEscape].map(f => f && f.ccMark).join()"
        _ = try await web.evaluateJavaScript("[Symbol.for('cc.readAloudReleaseMediaKey'), Symbol.for('cc.readAloudCleanStart')].forEach(k => { window[k].ccMark = 1; }); 0", contentWorld: .page)
        _ = try await web.evaluateJavaScript("window.__ccRemoveSpeakBlock.ccMark = 1; window.__ccRemoveCollapse.ccMark = 1; window.__ccRemoveEscape.ccMark = 1; 0", contentWorld: .defaultClient)
        runtime.applyEnhancementScripts()
        let page = try await web.evaluateJavaScript(pageMark, contentWorld: .page) as? String
        let isolated = try await web.evaluateJavaScript(isolatedMark, contentWorld: .defaultClient) as? String
        XCTAssertEqual(page, "1,1", "页面世界的朗读播放器两段没有重装")
        XCTAssertEqual(isolated, "1,1,", "speakBlockUserScript 和 collapseAnswerUserScript 没有重装，escapeUserScript 重装了")
    }
}
