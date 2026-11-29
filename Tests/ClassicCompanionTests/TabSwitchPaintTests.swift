import AppKit
import CompanionCore
import SwiftUI
import WebKit
import XCTest
@testable import ClassicCompanion

/// 切换标签页时先在下面画好再换上来（ChatWindowController.onAwaitPaint，用户 11-25 报告切到一阵子没看的标签页时白一下）：
/// 换上来的网页视图先放在屏幕上还露着的那个的紧下面、不藏起，画好（替身回调）或到时限再放到最上面、藏起盖着的。
/// 三个网页视图 w0、w1、w2，开始时显示 w0；先各显示一次（不接等待，马上换），之后它们都藏在容器里。
/// 画好由测试决定（paints 里的回调）：xctest 里网页视图不画（requestAnimationFrame 不走），真的等待在这里看不到。
/// 核对：顺序和藏没藏（任何时候露着的不超过两个，等完只剩显示着的那一个）、又切换时不叠两层、迟到的画好和时限不起作用。
/// 这些测试不显示窗口。在屏幕上才看得出来的（还白不白一下）这里看不到。
@MainActor
final class TabSwitchPaintTests: XCTestCase {
    private var views: [WKWebView] = []
    private var pages: [PageLoadState] = []
    private var controller: ChatWindowController!
    private let diagnostics = Diagnostics()
    /// 窗口请求等画好的网页视图和回调，按先后。
    private var paints: [(WKWebView, @MainActor () -> Void)] = []

    override func setUp() async throws {
        let name = "TabSwitchPaintTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        var list = TabList(capacity: TabList.testCapacity)
        var ids = [list.selected]
        for _ in 0..<2 {
            guard case .added(let id) = list.append(select: false) else { preconditionFailure("加得进") }
            ids.append(id)
        }
        pages = ids.map { PageLoadState(logTag: $0) }
        views = ids.map { _ in WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)) }
        controller = ChatWindowController(webView: views[0], toolbar: EmptyView(), diagnostics: diagnostics,
                                          appearance: PageAppearance(defaults: UserDefaults(suiteName: name)!),
                                          page: pages[0])
        addTeardownBlock { [controller] in controller?.window?.orderOut(nil) }
        container = views[0].superview
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        // 先各显示一次（没接等待：马上换），之后三个都在容器里。
        display(1)
        display(2)
        display(0)
        controller.onAwaitPaint = { [weak self] view, done in self?.paints.append((view, done)) }
        controller.paintWaitLimit = 60
    }

    private func display(_ i: Int) {
        controller.display(pages[i], webView: views[i])
    }

    /// 网页所在的容器（拿出来以后的网页视图不在里面，先记下）。
    private var container: NSView!

    /// 容器里露着（没藏起）的网页视图的序号，从下往上。
    private var showing: [Int] {
        container.subviews.filter { !$0.isHidden }.compactMap { view in views.firstIndex { $0 === view } }
    }

    private var lines: [String] {
        diagnostics.entries.filter { !LiveInputLogLines.excludes($0) }.map { "[\($0.category)] \($0.message)" }
    }

    /// 换上 w1：显示的已经是 w1（键盘焦点也是），w1 在 w0 的紧下面，w0 还露着盖着它；请求等 w1 画好。
    /// 画好：w1 到最上面，w0 藏起，只剩 w1 露着。不写日志。
    func testTheIncomingViewWaitsUnderTheOutgoingOneUntilItHasPainted() throws {
        display(1)
        XCTAssertTrue(controller.webView === views[1])
        XCTAssertTrue(controller.window?.firstResponder === views[1])
        XCTAssertEqual(showing, [1, 0], "w1 在下面画，w0 还盖着")
        XCTAssertTrue(container.subviews.last === views[0])
        XCTAssertTrue(controller.swapCoverView === views[0])
        XCTAssertEqual(paints.count, 1)
        XCTAssertTrue(paints[0].0 === views[1])

        paints[0].1()
        XCTAssertEqual(showing, [1])
        XCTAssertTrue(container.subviews.last === views[1])
        XCTAssertNil(controller.swapCoverView)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(views[1].frame, container.bounds, "铺满容器")
        XCTAssertEqual(lines.filter { $0.hasPrefix("[window] 切换") }.map { $0.replacingOccurrences(of: #"\d+ms"#, with: "…ms", options: .regularExpression) },
                       ["[window] 切换：先在下面画好再换上，藏了 0s", "[window] 切换：换上来的网页画好 …ms"], "诊断：走哪条路、画好用了多久")
    }

    /// 一直没画好：到时限照样换上，写一行。之后迟到的画好什么都不做。
    func testItSwapsAnywayWhenThePaintDoesNotComeInTime() async throws {
        controller.paintWaitLimit = 0.05
        display(1)
        XCTAssertEqual(showing, [1, 0])
        let deadline = Date().addingTimeInterval(2)
        while controller.swapCoverView != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(showing, [1])
        XCTAssertTrue(container.subviews.last === views[1])
        XCTAssertEqual(lines.filter { $0.hasPrefix("[window] 切换") },
                       ["[window] 切换：先在下面画好再换上，藏了 0s", "[window] 切换：换上来的网页 50ms 内没画好，照样换上"])

        display(2)
        paints[0].1()
        XCTAssertEqual(showing, [2, 1], "迟到的画好不动之后的那一次")
    }

    /// 等着的时候又切换（w0 → w1 还没画好就到 w2）：露着盖着的还是 w0，w1 藏起，w2 在 w0 紧下面；
    /// w1 迟到的画好不起作用；w2 画好时只剩 w2。任何时候露着的不超过两个。
    func testASecondSwitchDuringTheWaitKeepsOneCover() throws {
        display(1)
        display(2)
        XCTAssertEqual(showing, [2, 0])
        XCTAssertTrue(controller.swapCoverView === views[0])
        XCTAssertTrue(controller.webView === views[2])
        paints[0].1()
        XCTAssertEqual(showing, [2, 0], "w1 的画好迟到了")
        paints[1].1()
        XCTAssertEqual(showing, [2])
        XCTAssertTrue(container.subviews.last === views[2])
    }

    /// 等着的时候切回盖着的那一页（w0 → w1 → w0）：直接换上 w0，不再等；w1 藏起。
    func testSwitchingBackToTheCoverShowsItAtOnce() throws {
        display(1)
        display(0)
        XCTAssertEqual(paints.count, 1, "不再等")
        XCTAssertNil(controller.swapCoverView)
        XCTAssertEqual(showing, [0])
        XCTAssertTrue(container.subviews.last === views[0])
        paints[0].1()
        XCTAssertEqual(showing, [0])
    }

    /// 盖着的那个要从窗口里拿出来（关闭显示着的标签页：先换上邻居，马上收尾）：先结束等待，换上来的到最上面。
    func testRemovingTheCoverEndsTheWait() throws {
        display(1)
        controller.removeHiddenWebView(views[0])
        XCTAssertNil(views[0].superview)
        XCTAssertNil(controller.swapCoverView)
        XCTAssertEqual(showing, [1])
        paints[0].1()
        XCTAssertEqual(showing, [1])
    }

    /// 盖着的那一页在播放声音、留在下面渲染（keepRenderingBehind，ChatTabs 在 display 之后调用）：画好时换上来的到最上面，
    /// 它不藏起、在下面。不再留在下面（stopRenderingBehind）时藏起。等着的时候就不再留：照样盖到画好，再藏起。
    func testACoverKeptForAudioStaysBelowAfterTheSwap() throws {
        display(1)
        XCTAssertTrue(controller.keepRenderingBehind(views[0]))
        paints[0].1()
        XCTAssertEqual(showing, [0, 1])
        XCTAssertTrue(container.subviews.last === views[1])
        XCTAssertTrue(controller.stopRenderingBehind(views[0]))
        XCTAssertEqual(showing, [1])

        display(2)
        XCTAssertTrue(controller.keepRenderingBehind(views[1]))
        XCTAssertTrue(controller.stopRenderingBehind(views[1]))
        XCTAssertEqual(showing, [2, 1], "还盖着，等画好")
        paints[1].1()
        XCTAssertEqual(showing, [2])
        XCTAssertFalse(controller.keepRenderingBehind(views[2]), "显示着的不算")
    }

    /// 没接等待（只建窗口的测试、原来的做法）：马上换。
    func testWithoutThePaintHookTheSwapIsImmediate() throws {
        controller.onAwaitPaint = nil
        display(1)
        XCTAssertEqual(showing, [1])
        XCTAssertNil(controller.swapCoverView)
    }

    // MARK: - 要补排版的也在下面排（用户 11-28：切到藏着时切过模式的标签页，盖页面底色像“整块空白”）

    /// 排版的替身：记下每次交给的完成回调。
    private var prepares: [() -> Void] = []

    /// 藏着时窗口变大：切过去时不盖页面底色，换上来的在露着的下面排版（不藏），排好再放到最上面、藏起盖着的；说排好一次。
    private func growWhileHidden() {
        controller.onPrepareLayout = { [weak self] _, done in self?.prepares.append(done) }
        controller.layoutWaitLimit = 60
        var frame = controller.window!.frame
        frame.size.width += 100
        frame.size.height += 60
        controller.window!.setFrame(frame, display: false)
        controller.window!.contentView!.layoutSubtreeIfNeeded()
    }

    func testACatchUpLaysOutUnderTheOutgoingPageInsteadOfAColourCover() throws {
        growWhileHidden()
        var laidOut = 0
        controller.display(pages[1], webView: views[1], laidOut: { laidOut += 1 })
        XCTAssertTrue(controller.isCatchingUp)
        XCTAssertNil(controller.catchUpCoverView, "不盖页面底色")
        XCTAssertEqual(showing, [1, 0], "换上来的在露着的下面")
        XCTAssertTrue(controller.webView === views[1])
        XCTAssertEqual(prepares.count, 1)
        XCTAssertTrue(paints.isEmpty, "排版本身等画好，不另外等")
        XCTAssertEqual(laidOut, 0)
        prepares[0]()
        XCTAssertFalse(controller.isCatchingUp)
        XCTAssertEqual(showing, [1])
        XCTAssertTrue(container.subviews.last === views[1])
        XCTAssertEqual(laidOut, 1)
    }

    /// 排版到时限：照样换上来。
    func testACatchUpUnderThePageSwapsAtTheLimit() async throws {
        growWhileHidden()
        controller.layoutWaitLimit = 0.05
        display(1)
        XCTAssertEqual(showing, [1, 0])
        let deadline = Date().addingTimeInterval(2)
        while controller.isCatchingUp, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(showing, [1])
    }

    /// 排版时又切走：露着的还是原来那个，不叠两层；迟到的排好不起作用。
    func testSwitchingAgainDuringACatchUpKeepsOneCover() throws {
        growWhileHidden()
        display(1)
        display(2)
        XCTAssertTrue(controller.swapCoverView === views[0])
        XCTAssertTrue(showing.count <= 2 && showing.contains(0), "露着的还是 w0")
        prepares.first?()
        XCTAssertTrue(controller.webView === views[2])
    }
}
