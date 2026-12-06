import XCTest
import CompanionCore
@testable import ClassicCompanion

/// 重启后恢复标签页（用户 11-28：重装、更新、⌘Q 以后之前打开的标签页都不见了）。
/// 退出时记下每个标签页的对话地址和标题、选中的是哪一个；下次启动按原来的顺序放回，选中的那一个马上加载，
/// 其余的先不加载，启动的那一页加载好以后在后台一个一个加载（用户 11-29），轮到之前切过去的切过去时加载。
/// 新对话页、临时聊天没有可恢复的地址，不记。
@MainActor
final class TabRestoreTests: XCTestCase {
    private func make(capacity: Int = TabList.testCapacity) throws -> TabCloseRig {
        let name = "TabRestoreTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let rig = TabCloseRig(defaults: try XCTUnwrap(UserDefaults(suiteName: name)), tabBar: true,
                              capacity: capacity)
        addTeardownBlock { [controller = rig.controller] in controller.window?.orderOut(nil) }
        return rig
    }

    private func url(_ id: String) -> URL { URL(string: "https://chatgpt.com/c/\(id)")! }

    func testSavedTabsComeBackInOrderAndOnlyTheSelectedOneLoads() throws {
        let rig = try make()
        let saved = SavedTabs(tabs: [SavedTab(url: url("a"), title: "A"), SavedTab(url: url("b"), title: "B"),
                                     SavedTab(url: url("c"), title: nil)], selected: 1)
        let start = rig.tabs.restore(saved)
        XCTAssertEqual(start, url("b"), "启动的那一页加载选中的那一个")
        XCTAssertEqual(rig.tabs.tabs.count, 3)
        XCTAssertTrue(rig.tabs.tabs[1] === rig.first)
        XCTAssertTrue(rig.tabs.selected === rig.first)
        XCTAssertEqual(rig.tabs.tabBar.items.map(\.title), ["A", "B", nil])
        let a = rig.tabs.tabs[0], c = rig.tabs.tabs[2]
        XCTAssertEqual(a.deferredURL, url("a"), "没选中的先不加载")
        XCTAssertEqual(c.deferredURL, url("c"))
        XCTAssertNil(rig.first.deferredURL)
        XCTAssertTrue(rig.controller.isTabBarVisible)

        let mark = rig.mark()
        rig.tabs.select(c)
        XCTAssertNil(c.deferredURL, "第一次切过去才加载")
        XCTAssertTrue(rig.lines(since: mark).contains { $0.contains("放回的标签页第一次显示：开始加载") })
        XCTAssertEqual(a.deferredURL, url("a"))
    }

    /// 放回的标签页加载时（用户 11-29：点进去先变成“新聊天”再加载）：网页还没给出自己的标题之前一直显示记下的标题；
    /// 网页给了就用网页的；加载中去了别的对话或新对话页，记下的标题不再算数。
    func testARestoredTabKeepsItsTitleWhileItLoads() throws {
        let rig = try make()
        let saved = SavedTabs(tabs: [SavedTab(url: url("a"), title: "A"), SavedTab(url: url("b"), title: "B"),
                                     SavedTab(url: url("c"), title: "C")], selected: 1)
        _ = rig.tabs.restore(saved)
        let a = rig.tabs.tabs[0], c = rig.tabs.tabs[2]
        func titles() -> [String?] { rig.tabs.tabBar.items.map(\.title) }

        rig.first.runtime.onTitleChange?(nil, true)
        rig.first.runtime.onURLChange?(url("b"))
        rig.first.runtime.onTitleChange?("ChatGPT", false)
        XCTAssertEqual(titles(), ["A", "B", "C"], "启动的那一页加载时")
        rig.first.runtime.onTitleChange?("B real", false)
        XCTAssertEqual(titles(), ["A", "B real", "C"])

        rig.tabs.select(a)
        a.runtime.onTitleChange?("", true)
        a.runtime.onURLChange?(url("a"))
        XCTAssertEqual(titles(), ["A", "B real", "C"], "点进去以后加载时")

        rig.tabs.select(c)
        c.runtime.onTitleChange?(nil, true)
        c.runtime.onURLChange?(URL(string: "https://chatgpt.com/")!)
        XCTAssertEqual(titles(), ["A", "B real", nil], "去了新对话页")
    }

    // MARK: - 放回的标签页在后台加载（用户 11-29：点进去还要等加载）

    /// 放回五个（测试的上限是 4，这里用 8）、选中第 4 个（d）的一组；后台加载的几个时限改短（正式运行 10、3、20 秒）。
    private func restoreFive(_ rig: TabCloseRig, launchLimit: TimeInterval = 30, tabLimit: TimeInterval = 30) -> [ChatTab] {
        rig.tabs.restorePreloadLaunchLimit = launchLimit
        rig.tabs.restorePreloadDelay = 0.03
        rig.tabs.restorePreloadTabLimit = tabLimit
        let saved = SavedTabs(tabs: ["a", "b", "c", "d", "e"].map { SavedTab(url: url($0), title: $0.uppercased()) }, selected: 3)
        _ = rig.tabs.restore(saved)
        return rig.tabs.tabs
    }

    private func loads(_ rig: TabCloseRig, _ tab: ChatTab) -> [URL] { rig.loads[rig.name(tab.runtime)] ?? [] }

    private func pause(_ seconds: Double = 0.12) async throws { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }

    /// 启动的那一页第一次加载完成后过一会儿，从离选中的最近的开始（一样近的按标签页的顺序）一个一个在后台加载：
    /// 前一个第一次加载完成（或到时限）才开始下一个。放在显示着的网页视图下面渲染（和 ⌘ 点击在后台打开的一样）。每个写一行，最后写一行。
    func testRestoredTabsLoadInTheBackgroundOneAtATimeNearestFirst() async throws {
        let rig = try make(capacity: 8)
        let mark = rig.mark()
        let t = restoreFive(rig, tabLimit: 0.08)
        let (a, b, c, e) = (t[0], t[1], t[2], t[4])
        try await pause()
        XCTAssertEqual(loads(rig, c), [], "启动的那一页还没加载完成")
        rig.first.runtime.onMainFrameLoaded?()
        XCTAssertEqual(loads(rig, c), [], "加载完成后再等一会儿")
        try await pause(0.06)
        XCTAssertEqual(loads(rig, c), [url("c")])
        XCTAssertNil(c.deferredURL)
        XCTAssertTrue(rig.controller.isRenderingBehind(c.runtime.webView))
        XCTAssertEqual(loads(rig, e), [], "一次一个")
        c.runtime.onMainFrameLoaded?()
        XCTAssertEqual(loads(rig, e), [url("e")])
        XCTAssertEqual(loads(rig, b), [])
        e.runtime.onMainFrameLoaded?()
        XCTAssertEqual(loads(rig, b), [url("b")])
        XCTAssertEqual(loads(rig, a), [], "b 还没加载完成")
        try await pause()
        XCTAssertEqual(loads(rig, a), [url("a")], "b 到时限，开始下一个")
        a.runtime.onMainFrameLoaded?()
        let preloadLines = rig.lines(since: mark).filter { $0.contains("放回的标签页") && !$0.contains("放回上次") }
        XCTAssertEqual(preloadLines, [c, e, b, a].map { "[tabs] 放回的标签页在后台加载 " + TabLog.tag($0.id) }
                       + ["[tabs] 放回的标签页都加载好了"])
        XCTAssertEqual(loads(rig, rig.first), [], "启动的那一页不归这里加载")
    }

    /// 轮到之前就被选中的：照原来在选中时加载，轮到时跳过，不再加载。
    func testATabSelectedBeforeItsTurnLoadsOnSelectAndIsSkipped() async throws {
        let rig = try make(capacity: 8)
        let t = restoreFive(rig)
        let (c, e) = (t[2], t[4])
        let mark = rig.mark()
        rig.tabs.select(c)
        XCTAssertTrue(rig.lines(since: mark).contains { $0.contains("放回的标签页第一次显示：开始加载") })
        XCTAssertEqual(loads(rig, c), [url("c")])
        rig.first.runtime.onMainFrameLoaded?()
        try await pause()
        XCTAssertEqual(loads(rig, c), [url("c")], "跳过，不再加载")
        XCTAssertEqual(loads(rig, e), [url("e")])
    }

    /// 在后台加载过的：第一次选中时和别的加载好的后台标签页一样，直接显示，不盖着重新加载。
    func testAPreloadedTabDoesNotLoadAgainWhenFirstSelected() async throws {
        let rig = try make(capacity: 8)
        let t = restoreFive(rig)
        let c = t[2]
        rig.first.runtime.onMainFrameLoaded?()
        try await pause()
        XCTAssertEqual(loads(rig, c), [url("c")])
        c.runtime.onMainFrameLoaded?()
        let mark = rig.mark()
        rig.tabs.select(c)
        XCTAssertTrue(rig.tabs.selected === c)
        XCTAssertNil(c.deferredURL)
        XCTAssertFalse(rig.lines(since: mark).contains { $0.contains("开始加载") })
        XCTAssertEqual(loads(rig, c), [url("c")], "不再加载")
    }

    /// 关闭了的跳过。启动的那一页一直没加载完成：到时限也开始。
    func testClosedRestoredTabsAreSkipped() async throws {
        let rig = try make(capacity: 8)
        let t = restoreFive(rig, launchLimit: 0.05)
        let (b, c, e) = (t[1], t[2], t[4])
        rig.tabs.closeTab(c)
        try await pause(0.2)
        XCTAssertEqual(loads(rig, c), [])
        XCTAssertEqual(loads(rig, e), [url("e")], "启动的那一页到时限，跳过关了的 c")
        e.runtime.onMainFrameLoaded?()
        XCTAssertEqual(loads(rig, b), [url("b")])
    }

    /// 记下的：有对话地址的标签页，按顺序，带标题；选中的位置按记下的这些算。新对话页不记。
    func testSavingKeepsConversationTabsInOrderAndSkipsTheNewChatPage() throws {
        let rig = try make()
        let saved = SavedTabs(tabs: [SavedTab(url: url("a"), title: "A"), SavedTab(url: url("b"), title: "B"),
                                     SavedTab(url: url("c"), title: "C")], selected: 2)
        _ = rig.tabs.restore(saved)
        XCTAssertEqual(rig.tabs.savedTabs(), saved, "还没加载的也照记下的记")
        _ = try XCTUnwrap(rig.tabs.newTab())   // 新对话页：没有可恢复的地址
        XCTAssertEqual(rig.tabs.savedTabs(), SavedTabs(tabs: saved.tabs, selected: nil))
    }

    /// 只有一个、选中的位置不对、已经有好几个标签页：不放回，照原来只恢复一个对话。
    func testNothingIsRestoredFromASingleOrBrokenRecord() throws {
        let rig = try make()
        XCTAssertNil(rig.tabs.restore(SavedTabs(tabs: [SavedTab(url: url("a"), title: "A")], selected: 0)))
        XCTAssertNil(rig.tabs.restore(SavedTabs(tabs: [SavedTab(url: url("a"), title: nil),
                                                     SavedTab(url: url("b"), title: nil)], selected: 5)))
        XCTAssertNil(rig.tabs.restore(SavedTabs(tabs: [SavedTab(url: url("a"), title: nil),
                                                     SavedTab(url: url("b"), title: nil)], selected: nil)))
        XCTAssertEqual(rig.tabs.tabs.count, 1)
    }

    /// 设置里存取：存进去的原样读回来；没存过是空的。
    func testTheRecordRoundTripsThroughSettings() throws {
        let name = "TabRestoreTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertEqual(settings.openTabs, SavedTabs(tabs: [], selected: nil))
        let saved = SavedTabs(tabs: [SavedTab(url: url("a"), title: "A"), SavedTab(url: url("b"), title: nil)], selected: 1)
        settings.openTabs = saved
        XCTAssertEqual(settings.openTabs, saved)
    }

    /// “恢复上次对话”关着：对话地址和标签页（含标题）不存；关掉的那一刻把存着的删掉；再打开以后照常存。
    func testNothingIsStoredWhileRestoreIsOff() throws {
        let name = "TabRestoreTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let settings = AppSettings(defaults: defaults)
        let saved = SavedTabs(tabs: [SavedTab(url: url("a"), title: "A"), SavedTab(url: url("b"), title: nil)], selected: 1)
        func stored() -> [String] { AppSettings.conversationKeys.filter { defaults.object(forKey: $0) != nil } }

        settings.openTabs = saved
        settings.lastConversationURL = url("a")
        XCTAssertEqual(stored(), AppSettings.conversationKeys, "开着时三个键都有")

        settings.restoreLastConversation = false
        XCTAssertEqual(stored(), [], "关掉的那一刻删掉")
        settings.openTabs = saved
        settings.lastConversationURL = url("a")
        XCTAssertEqual(stored(), [], "关着时不存")
        XCTAssertEqual(settings.openTabs, SavedTabs(tabs: [], selected: nil))
        XCTAssertNil(settings.lastConversationURL)

        settings.restoreLastConversation = true
        settings.openTabs = saved
        settings.lastConversationURL = url("a")
        XCTAssertEqual(settings.openTabs, saved)
        XCTAssertEqual(settings.lastConversationURL, url("a"))
    }

    /// 以前的版本在关着时照样记：新版本启动时（设置关着）把留下的删掉；设置开着的不动。
    func testLeftoversFromEarlierVersionsAreRemovedAtLaunchWhenRestoreIsOff() throws {
        for restore in [false, true] {
            let name = "TabRestoreTests-\(UUID().uuidString)"
            addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defaults.set(restore, forKey: "restoreLastConversation")
            defaults.set("https://chatgpt.com/c/old", forKey: "lastConversationURL")
            defaults.set([["url": "https://chatgpt.com/c/old", "title": "Old title"]], forKey: "tabs.open")
            defaults.set(0, forKey: "tabs.openSelected")
            _ = AppSettings(defaults: defaults)
            let left = AppSettings.conversationKeys.filter { defaults.object(forKey: $0) != nil }
            XCTAssertEqual(left, restore ? AppSettings.conversationKeys : [], "恢复=\(restore)")
        }
    }

    /// 唤醒前在前台的应用只记在内存里：偏好设置里没有，以前的版本留下的在启动时删掉。
    func testFrontAppsAreNotWrittenToPreferences() {
        UserDefaults.standard.set(["com.example.old": 3], forKey: "diag.apps")
        let diagnostics = Diagnostics()
        XCTAssertNil(UserDefaults.standard.object(forKey: "diag.apps"), "留下的删掉")
        XCTAssertEqual(diagnostics.appDistribution, [:], "不读回来")
        diagnostics.recordShow(.wake, previousApp: "com.example.front")
        XCTAssertEqual(diagnostics.appDistribution, ["com.example.front": 1])
        XCTAssertNil(UserDefaults.standard.object(forKey: "diag.apps"), "不存盘")
    }
}
