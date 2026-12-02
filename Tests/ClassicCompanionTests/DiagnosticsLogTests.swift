import XCTest
@testable import ClassicCompanion

/// 诊断窗口的日志：连续重复的行合并计数，复制日志和报告里的写法。不碰剪贴板、不开窗口。
@MainActor
final class DiagnosticsLogTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func appended(_ lines: [(String, String)], step: TimeInterval = 0.1) -> [Diagnostics.Entry] {
        var entries: [Diagnostics.Entry] = []
        for (i, (category, message)) in lines.enumerated() {
            Diagnostics.append(category, message, at: t0.addingTimeInterval(Double(i) * step), to: &entries)
        }
        return entries
    }

    /// 和报告同一种写法（本机时区 HH:mm:ss）。
    private func reportTime(_ date: Date) -> String {
        let tf = DateFormatter(); tf.dateFormat = "HH:mm:ss"
        return tf.string(from: date)
    }

    func testConsecutiveIdenticalLinesMergeWithCountAndLatestTime() {
        var entries: [Diagnostics.Entry] = []
        Diagnostics.append("screen", "屏幕变化 +1s", at: t0, to: &entries)
        let id = entries[0].id
        for i in 1..<12 {
            Diagnostics.append("screen", "屏幕变化 +1s", at: t0.addingTimeInterval(Double(i) * 0.08), to: &entries)
        }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].count, 12)
        XCTAssertEqual(entries[0].date, t0.addingTimeInterval(11 * 0.08), "时间是最近一次")
        XCTAssertEqual(entries[0].id, id, "列表靠 id 认出同一行，合并时不能变")
    }

    func testDifferentCategoryOrMessageDoesNotMerge() {
        let entries = appended([("screen", "a"), ("window", "a"), ("window", "b"), ("window", "b ")])
        XCTAssertEqual(entries.map(\.category), ["screen", "window", "window", "window"])
        XCTAssertEqual(entries.map(\.message), ["a", "a", "b", "b "])
        XCTAssertEqual(entries.map(\.count), [1, 1, 1, 1])
    }

    func testOnlyConsecutiveLinesMerge() {
        XCTAssertEqual(appended([("x", "A"), ("x", "B"), ("x", "A")]).map(\.count), [1, 1, 1])
        let entries = appended([("x", "A"), ("x", "A"), ("x", "B"), ("x", "A"), ("x", "A"), ("x", "A")])
        XCTAssertEqual(entries.map(\.message), ["A", "B", "A"])
        XCTAssertEqual(entries.map(\.count), [2, 1, 3])
    }

    func testBufferStillHoldsAtMost300() {
        var entries: [Diagnostics.Entry] = []
        for i in 0..<350 { Diagnostics.append("x", "#\(i)", at: t0, to: &entries) }
        XCTAssertEqual(entries.count, 300)
        XCTAssertEqual(entries.first?.message, "#50")
        XCTAssertEqual(entries.last?.message, "#349")
        for _ in 0..<20 { Diagnostics.append("x", "#349", at: t0, to: &entries) }
        XCTAssertEqual(entries.count, 300, "重复的行不再挤掉旧行")
        XCTAssertEqual(entries.first?.message, "#50")
        XCTAssertEqual(entries.last?.count, 21)
    }

    /// log() 走合并规则；窗口外的统一日志不在这里看。
    func testLogMergesRepeatedLines() {
        let d = Diagnostics()
        d.log("screen", "屏幕变化 屏幕数=1")
        d.log("screen", "屏幕变化 屏幕数=1")
        d.log("screen", "屏幕变化 屏幕数=1")
        d.log("cycle", "隐藏 #1")
        XCTAssertEqual(d.entries.map(\.message), ["屏幕变化 屏幕数=1", "隐藏 #1"])
        XCTAssertEqual(d.entries.map(\.count), [3, 1])
    }

    func testCopiedLogTextHasOneLinePerEntryWithCount() {
        let entries = appended([("cycle", "唤醒 #1")] + Array(repeating: ("screen", "屏幕变化 +1s 屏幕数=2 完全可见=true"), count: 12)
                               + [("cycle", "隐藏 #1")], step: 1)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let text = Diagnostics.logText(entries) { date in
            let c = utc.dateComponents([.hour, .minute, .second], from: date)
            return String(format: "%02d:%02d:%02d", c.hour!, c.minute!, c.second!)
        }
        XCTAssertEqual(text, """
            06:13:20 [cycle] 唤醒 #1
            06:13:32 [screen] 屏幕变化 +1s 屏幕数=2 完全可见=true ×12
            06:13:33 [cycle] 隐藏 #1
            """)
        XCTAssertEqual(Diagnostics.logText([]) { _ in "-" }, "")
    }

    func testCopiedLogKeepsEveryEntryTheBufferHolds() {
        var entries: [Diagnostics.Entry] = []
        for i in 0..<320 { Diagnostics.append("x", "#\(i)", at: t0, to: &entries) }
        let lines = Diagnostics.logText(entries) { _ in "t" }.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 300)
        XCTAssertEqual(lines.first, "t [x] #20")
        XCTAssertEqual(lines.last, "t [x] #319")
    }

    func testReportTailShowsTheCount() throws {
        let d = Diagnostics()
        d.log("cycle", "唤醒 #7")
        for _ in 0..<12 { d.log("screen", "屏幕变化 +1s 屏幕数=1") }
        let report = d.report(build: "test")
        let tail = try XCTUnwrap(report.components(separatedBy: "[最近日志]\n").last).components(separatedBy: "\n")
        let repeated = d.entries[1]
        XCTAssertEqual(tail, [
            "  \(reportTime(d.entries[0].date)) [cycle] 唤醒 #7",
            "  \(reportTime(repeated.date)) [screen] 屏幕变化 +1s 屏幕数=1 ×12",
        ])
    }

    /// 只出现一次的行和合并之前一字不差（报告的说明里写了脚本会读）。
    func testUnrepeatedLineIsUnchanged() {
        let e = Diagnostics.Entry(date: t0, category: "cycle", message: "唤醒 #1 前台=×2")
        XCTAssertEqual(e.line(time: "12:34:56"), "12:34:56 [cycle] 唤醒 #1 前台=×2")
        let d = Diagnostics()
        d.log("diag", "报告已写入")
        let entry = d.entries[0]
        let before = "  \(reportTime(entry.date)) [\(entry.category)] \(entry.message)"
        XCTAssertTrue(d.report(build: "test").hasSuffix("[最近日志]\n" + before))
    }
}

/// 日志列表跟不跟到底（LogFollow）。数字按 300 行的列表：内容 7220 点高、可见 300 点，末端是 6920
/// （滚到末端时列表底下约 10 点的留白也露出来）。
final class LogFollowTests: XCTestCase {
    private typealias P = LogFollow.Position

    private func p(_ offset: CGFloat, content: CGFloat = 7220, container: CGFloat = 300) -> P {
        P(offset: offset, contentHeight: content, containerHeight: container)
    }

    /// 已经跟到底的状态：第一次排好停在顶上，然后滚到末端。
    private func atBottom() -> LogFollow {
        let f = LogFollow()
        _ = f.moved(to: p(0))
        _ = f.moved(to: p(6920))
        return f
    }

    func testFirstAppearanceStartsAtTheBottom() {
        let f = LogFollow()
        XCTAssertTrue(f.following)
        XCTAssertFalse(f.moved(to: p(0, content: 0, container: 0)), "还没排版")
        XCTAssertFalse(f.moved(to: p(0, container: 0)), "还没排版")
        XCTAssertTrue(f.moved(to: p(0)), "第一次排好、停在顶上：滚到底")
        XCTAssertFalse(f.moved(to: p(6920)), "滚到了末端")
        XCTAssertTrue(f.following)
    }

    func testShortListIsAlreadyAtTheBottom() {
        let f = LogFollow()
        XCTAssertFalse(f.moved(to: p(0, content: 120)))
        XCTAssertTrue(f.following)
        XCTAssertTrue(f.moved(to: p(0, content: 360)), "新行把列表撑得比可见区域高：滚到底")
    }

    /// 在底部时新行（或合并后最后一行折成两行）把列表撑长，滚动落地前看上去不在底部，仍算跟随。
    func testNewLinesAtTheBottomKeepFollowing() {
        let f = atBottom()
        XCTAssertTrue(f.following)
        XCTAssertTrue(f.moved(to: p(6920, content: 7244)), "内容变长、位置没动：滚回底部")
        XCTAssertTrue(f.following)
        XCTAssertFalse(f.moved(to: p(6944, content: 7244)), "滚动落地")
        XCTAssertTrue(f.following)
    }

    /// 往上翻看旧行：不再跟随，新行不拉回去；翻回底部接着跟。
    func testScrollingUpStopsFollowingAndScrollingBackResumes() {
        let f = atBottom()
        XCTAssertFalse(f.moved(to: p(2000)))
        XCTAssertFalse(f.following)
        XCTAssertFalse(f.moved(to: p(2000, content: 7244)), "内容变长也不动")
        XCTAssertFalse(f.moved(to: p(5000, content: 7244)), "往下翻了但没到底")
        XCTAssertFalse(f.following)
        XCTAssertFalse(f.moved(to: p(6930, content: 7244)), "翻到离末端一行以内")
        XCTAssertTrue(f.following)
        XCTAssertTrue(f.moved(to: p(6930, content: 7300)), "又在跟随：新行滚到底")
    }

    /// 用户滚动时离末端一行（24 点）以内算在底部；只有可见区域移动时不要求再滚，不跟用户抢。
    func testWithinOneRowOfTheBottomCountsAsTheBottom() {
        XCTAssertTrue(LogFollow.isAtBottom(p(6920)))
        XCTAssertTrue(LogFollow.isAtBottom(p(6896)))
        XCTAssertFalse(LogFollow.isAtBottom(p(6895)))
        XCTAssertTrue(LogFollow.isAtBottom(p(6950)), "弹性滚过了头")
        XCTAssertFalse(LogFollow.isAtBottom(P(offset: 6896, contentHeight: 7220, containerHeight: 300, bottomInset: 20)),
                       "底部留白算在内容里")
        let f = atBottom()
        XCTAssertFalse(f.moved(to: p(6910)), "往上动了一点，不拉回去")
        XCTAssertFalse(f.moved(to: p(6900)))
        XCTAssertTrue(f.following, "还在一行以内")
        XCTAssertFalse(f.moved(to: p(6890)))
        XCTAssertFalse(f.following)
    }

    /// 末端只差不到 1 点（像素取整）算贴到了；底部留白算在内容里。
    func testEndOfTheContent() {
        XCTAssertTrue(LogFollow.isAtEnd(p(6920)))
        XCTAssertTrue(LogFollow.isAtEnd(p(6919)))
        XCTAssertFalse(LogFollow.isAtEnd(p(6918)))
        XCTAssertTrue(LogFollow.isAtEnd(p(6950)), "弹性滚过了头")
        XCTAssertTrue(LogFollow.isAtEnd(p(0, content: 120)), "列表比可见区域短")
        XCTAssertFalse(LogFollow.isAtEnd(P(offset: 6920, contentHeight: 7220, containerHeight: 300, bottomInset: 20)))
    }

    /// 程序滚到最后一行但底下差得比一行多（例如最后一行很高）：是往下移的，不算离开；尺寸再变就再滚。
    func testScrollThatLandsShortOfTheBottomKeepsFollowing() {
        let f = atBottom()
        XCTAssertTrue(f.moved(to: p(6920, content: 7300)))
        XCTAssertFalse(f.moved(to: p(6950, content: 7300)))
        XCTAssertTrue(f.following)
        XCTAssertTrue(f.moved(to: p(6950, content: 7324)))
    }

    /// 跟随时窗口变矮就滚回底部，变高时位置被夹到底仍在底部；翻上去以后改窗口大小不拉回去。
    func testWindowResize() {
        let f = atBottom()
        XCTAssertTrue(f.moved(to: p(6920, container: 200)), "变矮")
        XCTAssertFalse(f.moved(to: p(7020, container: 200)))
        XCTAssertTrue(f.following)
        XCTAssertFalse(f.moved(to: p(6720, container: 500)), "变高，位置被夹到底")
        XCTAssertTrue(f.following)
        XCTAssertFalse(f.moved(to: p(3000, container: 500)))
        XCTAssertFalse(f.moved(to: p(3000, container: 200)))
        XCTAssertFalse(f.following)
    }

    /// 拖动窗口下边时一次只收几点，每一步都在一行以内：跟随时每一步都要滚回末端，
    /// 否则松手时最后一行会被遮住大半（实机上看到的问题）。
    func testWindowShrinkingAFewPointsAtATimeStaysAtTheEnd() {
        let f = atBottom()
        var offset: CGFloat = 6920
        for container in stride(from: CGFloat(298), through: 240, by: -2) {
            XCTAssertTrue(f.moved(to: p(offset, container: container)), "变矮到 \(container)")
            offset = 7220 - container
            XCTAssertFalse(f.moved(to: p(offset, container: container)), "滚动落地")
            XCTAssertTrue(f.following)
        }
    }

    /// 滚动落地的同一步里窗口又变矮了：可见区域是往下移的，但还没到末端，要再滚一次。
    func testScrollLandingWhileTheWindowKeepsShrinking() {
        let f = atBottom()
        XCTAssertTrue(f.moved(to: p(6920, container: 260)))
        XCTAssertTrue(f.moved(to: p(6960, container: 220)), "落地时又矮了 40 点，离末端超过一行")
        XCTAssertTrue(f.following)
        XCTAssertTrue(f.moved(to: p(7000, container: 210)), "落地时又矮了 10 点，在一行以内")
        XCTAssertFalse(f.moved(to: p(7010, container: 210)), "到了末端")
        XCTAssertTrue(f.following)
    }

    /// 缓冲满 300 行以后条数不变，合并重复只改最后一行的次数：两种都要让 Tail 变。
    func testTailChangesForEveryNewOrMergedLine() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var entries: [Diagnostics.Entry] = []
        XCTAssertEqual(LogFollow.Tail(entries), LogFollow.Tail([]))
        for i in 0..<300 { Diagnostics.append("x", "#\(i)", at: t0, to: &entries) }
        var tail = LogFollow.Tail(entries)
        Diagnostics.append("x", "#300", at: t0, to: &entries)
        XCTAssertEqual(entries.count, 300)
        XCTAssertNotEqual(LogFollow.Tail(entries), tail, "缓冲满了以后的新行")
        tail = LogFollow.Tail(entries)
        Diagnostics.append("x", "#300", at: t0, to: &entries)
        XCTAssertEqual(entries.count, 300)
        XCTAssertNotEqual(LogFollow.Tail(entries), tail, "合并的重复")
        XCTAssertEqual(LogFollow.Tail(entries), LogFollow.Tail(entries))
    }
}
