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
    /// WKUserScript 不公开它的世界，世界由表决定（applyEnhancementScripts() 按表里的世界注入）。
    func testTheRuntimeInjectsExactlyTheTable() {
        let (on, _) = runtime(enhancements: true)
        let injected = on.webView.configuration.userContentController.userScripts
        XCTAssertEqual(injected.map(\.source), WebRuntime.enhancementScripts.map(\.source))
        XCTAssertEqual(injected.map(\.injectionTime), WebRuntime.enhancementScripts.map(\.injectionTime))
        XCTAssertTrue(injected.allSatisfy(\.isForMainFrameOnly))

        let (off, _) = runtime(enhancements: false)
        XCTAssertTrue(off.webView.configuration.userContentController.userScripts.isEmpty)
    }

    /// 加载完成 3 秒后的渲染自检只为诊断日志：网页增强关着时不跑，开着时照常写“自检”那一行。
    func testTheRenderCheckRunsOnlyWithEnhancementsOn() async throws {
        let (on, onLog) = runtime(enhancements: true)
        let (off, offLog) = runtime(enhancements: false)
        for r in [on, off] {
            r.webView.frame = CGRect(x: 0, y: 0, width: 720, height: 520)
            r.webView.loadHTMLString("<html><body><p>x</p></body></html>", baseURL: URL(string: "https://chatgpt.com/"))
        }
        let render = { (d: Diagnostics) in d.entries.filter { $0.category == "render" } }
        let loaded = { (d: Diagnostics) in d.entries.contains { $0.category == "nav" && $0.message.hasPrefix("加载完成") } }
        let deadline = Date().addingTimeInterval(8)
        while render(onLog).isEmpty || !loaded(offLog), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(loaded(offLog), "关着的那一页没有加载完")
        XCTAssertEqual(render(onLog).count, 1, "开着时写自检那一行")
        // 两页差不多同时加载完：开着的已经写了，关着的再多等一会儿（它的 3 秒也到了）。
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(render(offLog).isEmpty, "关着时不跑自检")
    }
}
