import AppKit
import WebKit
import XCTest
import CompanionCore
@testable import ClassicCompanion

/// 切换走时还在播放声音的标签页留在下面渲染（ChatTabs.keepPlayingBehind(_:)，已知问题 15、公开 issue #11：藏起的页面
/// WebKit 挂起媒体，朗读停下、报错）：网页视图不藏起，放在显示着的下面；每秒读它的媒体状态，不再播放时藏起；最多一个。
/// 媒体状态用正式的适配器读，WebKit 换成替身（sendMediaRequest），马上按 states 里这一页现在的状态回答。
/// TabCloseRig 的窗口从不显示。真的声音放没放完这里听不到。
@MainActor
final class TabAudioBehindTests: XCTestCase {
    private var states: [ObjectIdentifier: WKMediaPlaybackState] = [:]

    private func make() -> TabCloseRig {
        let name = "TabAudioBehindTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let rig = TabCloseRig(defaults: UserDefaults(suiteName: name)!)
        addTeardownBlock { [controller = rig.controller] in controller.window?.orderOut(nil) }
        rig.realAdapter = true
        answer(for: rig.first)
        return rig
    }

    /// tab 的 WebKit 媒体请求马上按 states 回答（没设是 none）。
    private func answer(for tab: ChatTab) {
        let id = ObjectIdentifier(tab)
        tab.adapter.sendMediaRequest = { [weak self] _, request, done in
            done(request == .state ? (self?.states[id] ?? WKMediaPlaybackState.none) : nil)
        }
    }

    private func add(_ rig: TabCloseRig) -> ChatTab {
        let tab = rig.add()
        answer(for: tab)
        return tab
    }

    private func set(_ tab: ChatTab, _ state: WKMediaPlaybackState) {
        states[ObjectIdentifier(tab)] = state
    }

    /// 每秒读一次，等读完。
    private func tick(_ rig: TabCloseRig) async throws {
        rig.tabs.mediaTick()
        let deadline = Date().addingTimeInterval(2)
        while rig.tabs.tabs.contains(where: { $0.mediaReadInFlight }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func shownBelow(_ rig: TabCloseRig, _ tab: ChatTab) -> Bool {
        let web = tab.runtime.webView
        return !web.isHidden && rig.controller.isRenderingBehind(web) && web.superview?.subviews.last !== web
    }

    /// 1 在播放时切换到 2：1 留在下面渲染（不藏起、在 2 下面），写一行；每秒也读 1；1 暂停后藏起，写一行，之后不再读 1。
    func testAPlayingTabKeepsRenderingBehindUntilItStops() async throws {
        let rig = make()
        let b = add(rig)
        set(rig.first, .playing)
        try await tick(rig)
        XCTAssertEqual(rig.first.mediaState, "playing")

        let mark = rig.mark()
        rig.tabs.select(b)
        XCTAssertTrue(rig.tabs.playingBehind === rig.first)
        XCTAssertTrue(shownBelow(rig, rig.first))
        XCTAssertTrue(rig.controller.webView === b.runtime.webView)
        XCTAssertTrue(rig.lines(since: mark).contains("[media] 切换走时在播放声音：留在下面渲染，停了再藏起 【标签1】"))

        let reads = rig.mediaRead.count
        try await tick(rig)
        XCTAssertEqual(Array(rig.mediaRead.dropFirst(reads)), ["2", "1"], "选中的和留在下面的都读")
        XCTAssertTrue(shownBelow(rig, rig.first), "还在播放")
        XCTAssertEqual(rig.diagnostics.webMediaStateTab, b.id, "诊断显示的是选中的那一页")

        set(rig.first, .paused)
        try await tick(rig)
        XCTAssertNil(rig.tabs.playingBehind)
        XCTAssertTrue(rig.first.runtime.webView.isHidden)
        XCTAssertFalse(rig.controller.isRenderingBehind(rig.first.runtime.webView))
        XCTAssertTrue(rig.lines(since: mark).contains("[media] 切换走时在播放的页面藏起：不再播放（paused） 【标签1】"))

        let after = rig.mediaRead.count
        try await tick(rig)
        XCTAssertEqual(Array(rig.mediaRead.dropFirst(after)), ["2"], "不再读 1")
    }

    /// 不在播放时切换走：照原来藏起，不写那一行。
    func testANonPlayingTabIsHiddenAsBefore() async throws {
        let rig = make()
        let b = add(rig)
        set(rig.first, .paused)
        try await tick(rig)
        let mark = rig.mark()
        rig.tabs.select(b)
        XCTAssertNil(rig.tabs.playingBehind)
        XCTAssertTrue(rig.first.runtime.webView.isHidden)
        XCTAssertFalse(rig.lines(since: mark).contains { $0.contains("切换走时在播放") })
    }

    /// 最多一个：1 在播放时到 2，2 也在播放时到 3：1 藏起（写一行），2 留在下面。切回 2：2 显示，不再算留在下面。
    func testOnlyOnePlayingTabStaysBehind() async throws {
        let rig = make()
        let b = add(rig), c = add(rig)
        set(rig.first, .playing)
        set(b, .playing)
        try await tick(rig)
        rig.tabs.select(b)
        try await tick(rig)
        XCTAssertEqual(b.mediaState, "playing")

        let mark = rig.mark()
        rig.tabs.select(c)
        XCTAssertTrue(rig.tabs.playingBehind === b)
        XCTAssertTrue(shownBelow(rig, b))
        XCTAssertTrue(rig.first.runtime.webView.isHidden)
        XCTAssertTrue(rig.lines(since: mark).contains("[media] 切换走时在播放的页面藏起：又有一页切换走时在播放 【标签1】"))

        rig.tabs.select(b)
        XCTAssertNil(rig.tabs.playingBehind)
        XCTAssertTrue(rig.controller.webView === b.runtime.webView)
        XCTAssertFalse(b.runtime.webView.isHidden)
        XCTAssertFalse(rig.controller.isRenderingBehind(b.runtime.webView))
    }

    /// 关闭显示着、在播放的标签页：不留在下面（它要关了），邻居照常换上。
    /// 关闭留在下面的那一页（标签栏上的 ×）：拿出来，不再读它。
    func testClosingDoesNotKeepOrLeaveAPlayingTabBehind() async throws {
        let rig = make()
        let b = add(rig), c = add(rig)
        set(rig.first, .playing)
        try await tick(rig)
        rig.tabs.select(b)
        XCTAssertTrue(rig.tabs.playingBehind === rig.first)
        rig.tabs.closeTab(rig.first)
        XCTAssertNil(rig.tabs.playingBehind)
        XCTAssertNil(rig.first.runtime.webView.superview)

        set(b, .playing)
        try await tick(rig)
        let mark = rig.mark()
        rig.tabs.closeTab(b)
        XCTAssertTrue(rig.controller.webView === c.runtime.webView)
        XCTAssertNil(rig.tabs.playingBehind)
        XCTAssertFalse(rig.lines(since: mark).contains { $0.contains("切换走时在播放") })
    }

    // MARK: - 看真的声音输出（ChatTabs.checkSoundBehind(_:)）
    // WebKit 一直报 "playing"（11-26 实测放完也不变），留在下面的那一页什么时候藏起看媒体进程有没有声音输出。
    // 时间（clock）和声音输出（soundOutput）换成这里的 now、sound，不碰 CoreAudio。

    private var now = Date(timeIntervalSinceReferenceDate: 0)
    private var sound: Bool?

    /// 1 在播放（WebKit 一直报 playing）时在第 0 秒切换到 2：1 留在下面。
    private func keepFirstBehind() async throws -> (TabCloseRig, ChatTab) {
        let rig = make()
        rig.tabs.clock = { [unowned self] in self.now }
        rig.tabs.soundOutput = { [unowned self] _ in self.sound }
        rig.tabs.behindSilenceLimit = 15  // 下面的数按 15 秒写；默认 60 秒见 testDefaultSilenceLimitIsSixtySeconds
        let b = add(rig)
        set(rig.first, .playing)
        try await tick(rig)
        rig.tabs.select(b)
        XCTAssertTrue(rig.tabs.playingBehind === rig.first)
        return (rig, b)
    }

    /// 到第 seconds 秒、声音输出读到 reading 时读一次。
    private func tick(_ rig: TabCloseRig, at seconds: TimeInterval, _ reading: Bool?) async throws {
        now = Date(timeIntervalSinceReferenceDate: seconds)
        sound = reading
        try await tick(rig)
    }

    private func kept(_ rig: TabCloseRig) -> Bool {
        rig.tabs.playingBehind === rig.first && shownBelow(rig, rig.first)
    }

    private func hidden(_ rig: TabCloseRig) -> Bool {
        rig.tabs.playingBehind == nil && rig.first.runtime.webView.isHidden
            && !rig.controller.isRenderingBehind(rig.first.runtime.webView)
    }

    /// 一直没有声音：14 秒还留着，15 秒藏起，写一行；每秒的读不写日志。
    func testFifteenSecondsOfSilenceHidesTheTab() async throws {
        let (rig, _) = try await keepFirstBehind()
        let mark = rig.mark()
        try await tick(rig, at: 0, false)
        try await tick(rig, at: 7, false)
        try await tick(rig, at: 14, false)
        XCTAssertTrue(kept(rig), "没有声音 14 秒")
        XCTAssertFalse(rig.lines(since: mark).contains { $0.contains("[media]") }, "每秒的读不写日志")
        try await tick(rig, at: 15, false)
        XCTAssertTrue(hidden(rig))
        XCTAssertTrue(rig.lines(since: mark).contains("[media] 切换走时在播放的页面藏起：15 秒没有声音输出 【标签1】"))
    }

    /// 默认：没有声音 59 秒还留着（网络卡一阵、换输出设备），60 秒藏起。
    func testDefaultSilenceLimitIsSixtySeconds() async throws {
        XCTAssertEqual(make().tabs.behindSilenceLimit, 60)
        let (rig, _) = try await keepFirstBehind()
        rig.tabs.behindSilenceLimit = 60
        try await tick(rig, at: 0, false)
        try await tick(rig, at: 59, false)
        XCTAssertTrue(kept(rig), "没有声音 59 秒")
        try await tick(rig, at: 60, false)
        XCTAssertTrue(hidden(rig))
    }

    /// 中间读到一次有声音：“没有声音”从头算。
    func testSoundInTheMiddleRestartsTheSilence() async throws {
        let (rig, _) = try await keepFirstBehind()
        try await tick(rig, at: 0, false)
        try await tick(rig, at: 10, true)
        try await tick(rig, at: 11, false)
        try await tick(rig, at: 25, false)
        XCTAssertTrue(kept(rig), "第 10 秒有声音，之后没有声音才 14 秒")
        try await tick(rig, at: 26, false)
        XCTAssertTrue(hidden(rig))
    }

    /// 一直有声音：20 分钟也不藏起（兜底的 15 分钟不管有声音的时候）。
    func testSoundForTwentyMinutesNeverHides() async throws {
        let (rig, _) = try await keepFirstBehind()
        for second in stride(from: 0.0, through: 20 * 60, by: 30) {
            try await tick(rig, at: second, true)
        }
        XCTAssertTrue(kept(rig))
    }

    /// 读不出来：留了 15 分钟才藏起，写兜底的那一行。
    func testUnknownOutputHidesAfterFifteenMinutes() async throws {
        let (rig, _) = try await keepFirstBehind()
        let mark = rig.mark()
        try await tick(rig, at: 0, nil)
        try await tick(rig, at: 899, nil)
        XCTAssertTrue(kept(rig))
        try await tick(rig, at: 900, nil)
        XCTAssertTrue(hidden(rig))
        XCTAssertTrue(rig.lines(since: mark).contains(
            "[media] 切换走时在播放的页面藏起：读不出有没有声音输出，已经留了 15 分钟 【标签1】"))
    }

    /// 读不出来、但最近 15 秒里读到过有声音：过了 15 分钟也不藏起，等那次有声音过去 15 秒。
    func testUnknownOutputWithRecentSoundStaysKept() async throws {
        let (rig, _) = try await keepFirstBehind()
        try await tick(rig, at: 0, nil)
        try await tick(rig, at: 895, true)
        try await tick(rig, at: 900, nil)
        try await tick(rig, at: 909, nil)
        XCTAssertTrue(kept(rig), "第 895 秒有声音，才过 14 秒")
        try await tick(rig, at: 910, nil)
        XCTAssertTrue(hidden(rig))
    }

    /// 读不出来不接着算“没有声音”：没有声音、读不出来、又没有声音，从后一次没有声音重新算。
    func testUnknownOutputBreaksTheSilence() async throws {
        let (rig, _) = try await keepFirstBehind()
        try await tick(rig, at: 0, false)
        try await tick(rig, at: 10, nil)
        try await tick(rig, at: 11, false)
        try await tick(rig, at: 25, false)
        XCTAssertTrue(kept(rig))
        try await tick(rig, at: 26, false)
        XCTAssertTrue(hidden(rig))
    }

    /// WebKit 报不再播放（paused）：有声音也马上藏起（原来的规则）。
    func testPausedStillHidesAtOnce() async throws {
        let (rig, _) = try await keepFirstBehind()
        try await tick(rig, at: 0, true)
        set(rig.first, .paused)
        try await tick(rig, at: 1, true)
        XCTAssertTrue(hidden(rig))
    }

    /// 再选中它：计时作废。之后再切换走，没有声音、兜底的时限都从那时重新算。
    func testSelectingTheTabAgainResetsTheTimers() async throws {
        let (rig, b) = try await keepFirstBehind()
        try await tick(rig, at: 0, false)
        try await tick(rig, at: 10, false)
        rig.tabs.select(rig.first)
        XCTAssertNil(rig.tabs.playingBehind)
        now = Date(timeIntervalSinceReferenceDate: 12)
        rig.tabs.select(b)
        XCTAssertTrue(rig.tabs.playingBehind === rig.first)
        try await tick(rig, at: 15, false)
        try await tick(rig, at: 29, false)
        XCTAssertTrue(kept(rig), "从第 15 秒才开始没有声音")
        try await tick(rig, at: 30, false)
        XCTAssertTrue(hidden(rig))

        // 兜底的 15 分钟也从再次切换走时算。
        try await tick(rig, at: 100, nil)
        rig.tabs.select(rig.first)
        try await tick(rig, at: 800, nil)
        rig.tabs.select(b)
        XCTAssertTrue(rig.tabs.playingBehind === rig.first)
        try await tick(rig, at: 1650, nil)
        XCTAssertTrue(kept(rig), "第 800 秒开始留，才 850 秒")
        try await tick(rig, at: 1700, nil)
        XCTAssertTrue(hidden(rig))
    }
}
