import AppKit
import SwiftUI
import WebKit
import XCTest
import CompanionCore
@testable import ClassicCompanion

/// 备用的新对话页（ChatTabs 的“备用的新对话页”那一段）。标签页按正式运行时的建法建（ChatTab.make，日志带标签），
/// 加载请求只记下来、不发出去；网页的地址换成替身（spareURL），加载完成、提交由测试调运行时的回调。不显示窗口。
/// 核对：什么时候建；放进来之前不在这组里、不写日志、地址和标题不进标签栏；新增标签页用它（不再建、不再加载）、用掉后再备一个；
/// 太旧、不在新对话页、网页内容进程终止时丢弃；没有备用页时照原来；⌘N 新对话也用它；改设置时它也改。
@MainActor
final class NewTabSpareTabTests: XCTestCase {
    private func make(capacity: Int = TabList.testCapacity) -> SpareRig {
        let name = "NewTabSpareTabTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let rig = SpareRig(defaults: UserDefaults(suiteName: name)!, capacity: capacity)
        addTeardownBlock { [controller = rig.controller] in controller.window?.orderOut(nil) }
        return rig
    }

    private func waitUntil(_ timeout: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// 启动的那一页加载完成后过一会儿才建；建好以后：在加载新对话页、在窗口的容器里在下面渲染，不在这组里、不算上限、
    /// 不在标签栏上，它的日志不写。
    func testTheSpareIsBuiltAfterTheFirstLoadAndStaysOutOfTheGroup() async throws {
        let rig = make(capacity: 2)
        XCTAssertNil(rig.tabs.spare)
        rig.first.runtime.onMainFrameLoaded?()
        XCTAssertNil(rig.tabs.spare, "不马上建")
        try await waitUntil { rig.tabs.spare != nil }
        let spare = try XCTUnwrap(rig.tabs.spare)
        XCTAssertEqual(spare.id.rawValue, 2)
        XCTAssertEqual(rig.loads["2"], [WebRuntime.homeURL])
        XCTAssertEqual(rig.tabs.tabs.count, 1)
        XCTAssertEqual(rig.tabs.list.tabs.map(\.rawValue), [1])
        XCTAssertFalse(rig.tabs.list.isFull, "不算上限")
        XCTAssertEqual(rig.tabs.tabBar.items.map(\.id.rawValue), [1])
        XCTAssertTrue(rig.controller.isRenderingBehind(spare.runtime.webView))
        XCTAssertTrue(rig.controller.webView === rig.first.runtime.webView, "窗口显示的不变")
        XCTAssertFalse(rig.lines.contains { $0.hasSuffix("【标签2】") }, "备用页的日志不写")
        XCTAssertFalse(spare.runtime.isSelectedTab(), "它不是选中的：对话框排着、弹窗不开")
        // 它的地址、标题不进它自己的状态、不进标签栏。
        spare.runtime.onURLChange?(WebRuntime.homeURL)
        spare.runtime.onTitleChange?("ChatGPT", false)
        XCTAssertNil(spare.url)
        XCTAssertNil(spare.title)
        XCTAssertEqual(rig.tabs.tabBar.items.count, 1)
    }

    // MARK: - 新标签页不动页面的侧栏（用户 11-29）

    /// 新增标签页（用备用页、新建的，加载完成前后）都不碰页面的侧栏：侧栏收着还是展开是所有标签页共用的，
    /// 一个标签页里展开别的也会跟着展开，还拖慢新标签页（用户 11-29 去掉了 11-27 加的自动展开）。
    /// 现在去页面里切换侧栏的只有 ⌘B（onToggleSidebar）：新增标签页不叫它，也不写侧栏的日志。
    func testANewTabLeavesThePageSidebarAlone() async throws {
        let rig = make()
        var toggled = 0
        rig.controller.onToggleSidebar = { toggled += 1; return true }
        let spare = try await rig.buildSpare()
        spare.runtime.onMainFrameLoaded?()
        let fromSpare = try XCTUnwrap(rig.tabs.newTab())
        fromSpare.runtime.onMainFrameLoaded?()
        rig.tabs.keepsSpare = false
        let fresh = try XCTUnwrap(rig.tabs.newTab())
        fresh.runtime.onMainFrameLoaded?()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(toggled, 0)
        XCTAssertFalse(rig.lines.contains { $0.contains("侧栏") }, "\(rig.lines)")
    }

    /// 新增标签页用备用页：不再建、不再加载；它放在最右、选中、窗口显示它；加载完成的不遮挡；地址补上；从这时起写它的日志；
    /// 写一行用了备用页；过一会儿再备一个。
    func testANewTabTakesTheLoadedSpare() async throws {
        let rig = make()
        let spare = try await rig.buildSpare()
        spare.runtime.onMainFrameCommitted?()
        spare.runtime.onMainFrameLoaded?()
        XCTAssertFalse(spare.page.isCovered)
        let made = rig.made
        let b = try XCTUnwrap(rig.tabs.newTab())
        XCTAssertTrue(b === spare)
        XCTAssertEqual(rig.made, made, "不再建")
        XCTAssertEqual(rig.loads["2"], [WebRuntime.homeURL], "不再加载")
        XCTAssertNil(rig.tabs.spare)
        XCTAssertEqual(rig.tabs.list.tabs.map(\.rawValue), [1, 2])
        XCTAssertTrue(rig.tabs.selected === b)
        XCTAssertTrue(rig.controller.webView === b.runtime.webView)
        XCTAssertFalse(b.page.isCovered, "加载完成的不遮挡")
        XCTAssertNil(rig.controller.shownCoverKind)
        XCTAssertEqual(b.url, WebRuntime.homeURL, "地址照网页视图现在的补上")
        XCTAssertNil(b.runtime.onContentProcessTerminated)
        XCTAssertTrue(rig.lines.contains("[tabs] 新增（现在 2 个） 【标签2】"))
        try await waitUntil { rig.lines.contains { $0.hasPrefix("[tabs] 新标签页显示：用了备用页") } }
        XCTAssertTrue(rig.lines.contains { $0.hasPrefix("[tabs] 新标签页显示：用了备用页，从按下到显示 ") && $0.hasSuffix("【标签2】") })
        try await waitUntil { rig.tabs.spare != nil }
        XCTAssertEqual(rig.tabs.spare?.id.rawValue, 3, "用掉后再备一个")
    }

    /// 还没加载完成的备用页也用（比从头加载快），和新建的一样遮挡；加载完成时遮挡照常结束。
    func testASpareStillLoadingIsTakenUnderTheNewTabCover() async throws {
        let rig = make()
        let spare = try await rig.buildSpare()
        let b = try XCTUnwrap(rig.tabs.newTab())
        XCTAssertTrue(b === spare)
        XCTAssertTrue(b.page.isCovered)
        XCTAssertEqual(rig.controller.shownCoverKind, .newTab)
        XCTAssertEqual(rig.loads["2"], [WebRuntime.homeURL], "不再加载")
        b.runtime.onMainFrameCommitted?()
        b.runtime.onMainFrameLoaded?()
        XCTAssertFalse(b.page.isCovered)
    }

    /// 太旧、不在新对话页：丢弃（运行时关闭、网页视图从窗口拿出来、标识作废），照原来新建一个、加载新对话页，写一行说明。
    func testAStaleSpareIsDiscardedAndANewTabLoadsAsBefore() async throws {
        for stale in ["old", "login"] {
            let rig = make()
            let spare = try await rig.buildSpare()
            if stale == "old" {
                let later = Date().addingTimeInterval(rig.tabs.spareMaxAge + 1)
                rig.tabs.clock = { later }
            } else {
                rig.url = URL(string: "https://auth.openai.com/log-in")!
            }
            let b = try XCTUnwrap(rig.tabs.newTab())
            XCTAssertFalse(b === spare, stale)
            XCTAssertEqual(b.id.rawValue, 3, stale)
            XCTAssertEqual(rig.loads["3"], [WebRuntime.homeURL], stale)
            XCTAssertTrue(spare.runtime.isClosed, stale)
            XCTAssertTrue(spare.page.isClosed, stale)
            XCTAssertNil(spare.runtime.webView.superview, stale)
            XCTAssertFalse(rig.tabs.list.isReserved(spare.id), stale)
            XCTAssertFalse(rig.lines.contains { $0.hasSuffix("【标签2】") }, "丢弃的也不写：\(stale)")
            b.runtime.onMainFrameCommitted?()
            b.runtime.onMainFrameLoaded?()
            try await waitUntil { rig.lines.contains { $0.contains("新标签页显示：备用页") } }
            XCTAssertTrue(rig.lines.contains { $0.hasPrefix(stale == "old" ? "[tabs] 新标签页显示：备用页太旧，丢弃"
                                                                             : "[tabs] 新标签页显示：备用页不在新对话页，丢弃") }, stale)
        }
    }

    /// 网页内容进程终止：马上丢弃，不重新加载；新增标签页照原来。
    func testTheSpareIsDroppedWhenItsContentProcessTerminates() async throws {
        let rig = make()
        let spare = try await rig.buildSpare()
        spare.runtime.webViewWebContentProcessDidTerminate(spare.runtime.webView)
        XCTAssertNil(rig.tabs.spare)
        XCTAssertTrue(spare.runtime.isClosed)
        XCTAssertEqual(rig.loads["2"], [WebRuntime.homeURL], "不重新加载")
        let b = try XCTUnwrap(rig.tabs.newTab())
        XCTAssertEqual(b.id.rawValue, 3)
        XCTAssertEqual(rig.loads["3"], [WebRuntime.homeURL])
    }

    /// 没有备用页（还没建好）：和原来一样新建、加载；写一行“没有备用页”。
    func testWithoutASpareANewTabLoadsAsBefore() async throws {
        let rig = make()
        let b = try XCTUnwrap(rig.tabs.newTab())
        XCTAssertEqual(b.id.rawValue, 2)
        XCTAssertEqual(rig.loads["2"], [WebRuntime.homeURL])
        XCTAssertTrue(b.page.isCovered)
    }

    /// keepsSpare 关着（别的测试的默认）：不建，加载完成也不排。
    func testNoSpareWhenTurnedOff() async throws {
        let rig = make()
        rig.tabs.keepsSpare = false
        rig.first.runtime.onMainFrameLoaded?()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(rig.tabs.spare)
        XCTAssertEqual(rig.made, [])
    }

    /// ⌘N（新对话开在新标签页）也用备用页；到上限时不碰它。
    func testNewChatTakesTheSpareAndAtCapacityItIsKept() async throws {
        let rig = make(capacity: 2)
        let spare = try await rig.buildSpare()
        rig.tabs.newChat()
        XCTAssertTrue(rig.tabs.selected === spare)
        try await waitUntil { rig.tabs.spare != nil }
        let next = try XCTUnwrap(rig.tabs.spare)
        XCTAssertTrue(rig.tabs.list.isFull)
        XCTAssertNil(rig.tabs.newTab(), "到上限")
        XCTAssertTrue(rig.tabs.spare === next, "到上限时备用页留着")
        XCTAssertFalse(next.runtime.isClosed)
    }

    /// 改设置（页面缩放）时备用页也改：用上时和别的标签页一样。
    func testSettingsReachTheSpare() async throws {
        let rig = make()
        let spare = try await rig.buildSpare()
        rig.tabs.setPageZoom(1.25)
        XCTAssertEqual(spare.runtime.webView.pageZoom, 1.25)
    }

    /// 没用到 spareMaxAge：丢弃、另建一个。
    func testAnUnusedSpareIsReplacedWhenItGetsOld() async throws {
        let rig = make()
        rig.tabs.spareMaxAge = 0.1
        let spare = try await rig.buildSpare()
        try await waitUntil { spare.runtime.isClosed && rig.tabs.spare != nil }
        XCTAssertTrue(spare.runtime.isClosed)
        XCTAssertEqual(rig.tabs.spare?.id.rawValue, 3)
    }
}

@MainActor
private final class SpareRig {
    let settings: AppSettings
    let diagnostics = Diagnostics()
    let appearance: PageAppearance
    let first: ChatTab
    let controller: ChatWindowController
    let network = NetworkStatus(startsMonitor: false)
    private(set) var tabs: ChatTabs!
    private(set) var made: [Int] = []
    private(set) var loads: [String: [URL]] = [:]
    /// 备用页的网页地址（替身）。
    var url: URL? = WebRuntime.homeURL

    init(defaults: UserDefaults, capacity: Int) {
        settings = AppSettings(defaults: defaults)
        appearance = PageAppearance(defaults: defaults)
        let list = TabList(capacity: capacity)
        first = ChatTab.make(id: list.selected, diagnostics: diagnostics, settings: settings)
        first.runtime.webView.underPageBackgroundColor = .white
        controller = ChatWindowController(webView: first.runtime.webView,
                                          toolbar: Color.clear.frame(height: WebBar.height).frame(maxWidth: .infinity),
                                          diagnostics: diagnostics, appearance: appearance, page: first.page)
        controller.pageColorSettleLimit = 60
        controller.layoutWaitLimit = 60
        tabs = ChatTabs(list: list, tab: first, windowController: controller, diagnostics: diagnostics, network: network,
                        hideWindow: { _ in }, focusInput: { _ in "SpareRig" }, saveLastConversation: { _ in },
                        mediaState: { _ in "none" }, openNewChat: { _ in false },
                        makeTab: { [weak self] id in self!.build(id) }, revealWindow: {})
        tabs.wire(first)
        first.runtime.loadRequest = { [weak self] request in self?.loads["1", default: []].append(request.url!) }
        tabs.windowIsVisible = { true }
        tabs.showHint = { _, _ in }
        tabs.tipRecord = MemoryTabTipRecord(shown: true)
        tabs.keepsSpare = true
        tabs.spareDelayAfterLaunch = 0.05
        tabs.spareDelayAfterUse = 0.05
        tabs.spareURL = { [weak self] _ in self?.url }
        controller.window!.contentView!.layoutSubtreeIfNeeded()
    }

    var lines: [String] {
        diagnostics.entries.map { "[\($0.category)] \($0.message)" }
    }

    /// 启动的那一页加载完成，等备用页建好。
    func buildSpare() async throws -> ChatTab {
        first.runtime.onMainFrameLoaded?()
        let deadline = Date().addingTimeInterval(3)
        while tabs.spare == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return try XCTUnwrap(tabs.spare)
    }

    private func build(_ id: TabID) -> ChatTab {
        let name = "\(id.rawValue)"
        made.append(id.rawValue)
        let tab = ChatTab.make(id: id, diagnostics: diagnostics, settings: settings)
        tab.runtime.webView.underPageBackgroundColor = .white
        tab.runtime.loadRequest = { [weak self] request in self?.loads[name, default: []].append(request.url!) }
        return tab
    }
}
