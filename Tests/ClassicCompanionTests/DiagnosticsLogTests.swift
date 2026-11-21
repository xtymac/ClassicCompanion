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
