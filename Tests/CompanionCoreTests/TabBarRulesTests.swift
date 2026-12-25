import Foundation
import Testing
@testable import CompanionCore

/// 标签栏的纯规则（4.1）：标题怎么显示、每个标签多宽、＋ 的样子。
@Suite struct TabBarRulesTests {
    /// 空的、只有空白、加载中、正好是 “ChatGPT”：nil（显示“新聊天”）；别的去掉首尾空白照样显示。
    @Test func displayTitle() {
        for untitled in [nil, "", "   ", "\n\t ", "ChatGPT", "  ChatGPT \n"] as [String?] {
            #expect(TabBarRules.displayTitle(pageTitle: untitled, isLoading: false) == nil, "\(String(describing: untitled))")
        }
        #expect(TabBarRules.displayTitle(pageTitle: "Trip plan", isLoading: true) == nil, "加载中")
        #expect(TabBarRules.displayTitle(pageTitle: "Trip plan", isLoading: false) == "Trip plan")
        #expect(TabBarRules.displayTitle(pageTitle: "  Trip plan \n", isLoading: false) == "Trip plan")
        #expect(TabBarRules.displayTitle(pageTitle: "ChatGPT - x", isLoading: false) == "ChatGPT - x", "只比相等")
        #expect(TabBarRules.displayTitle(pageTitle: "chatgpt", isLoading: false) == "chatgpt")
    }

    /// 用户 11-25 报告：标签页里开了新对话，标签还是之前的名字。新对话页、标题还是进新对话页时那个：nil。
    @Test func displayTitleOnNewChat() {
        #expect(TabBarRules.displayTitle(pageTitle: "Trip plan", isLoading: false, onNewChatPage: true) == nil)
        #expect(TabBarRules.displayTitle(pageTitle: "Trip plan", isLoading: false, staleTitle: "Trip plan") == nil)
        #expect(TabBarRules.displayTitle(pageTitle: "Budget", isLoading: false, staleTitle: "Trip plan") == "Budget")
        #expect(TabBarRules.displayTitle(pageTitle: "Trip plan", isLoading: false, staleTitle: nil) == "Trip plan")
    }

    @Test func newChatPage() {
        #expect(NavigationPolicy.isNewChatPage(URL(string: "https://chatgpt.com/")))
        #expect(NavigationPolicy.isNewChatPage(URL(string: "https://chatgpt.com")))
        #expect(NavigationPolicy.isNewChatPage(URL(string: "https://chatgpt.com/?model=x")))
        #expect(!NavigationPolicy.isNewChatPage(URL(string: "https://chatgpt.com/c/abc")))
        #expect(!NavigationPolicy.isNewChatPage(URL(string: "https://example.com/")))
        #expect(!NavigationPolicy.isNewChatPage(nil))
    }

    @Test func showsBarFromTwoTabs() {
        #expect(!TabBarRules.showsBar(tabCount: 1))
        #expect(TabBarRules.showsBar(tabCount: 2))
        #expect(TabBarRules.showsBar(tabCount: 4))
    }

    /// 640 宽、4 个标签：(640 − 2×12 − 3×4 − 4 − 26) ÷ 4 = 143.5。放得下时标签、间距、边距、＋ 加起来正好是整个宽度；
    /// 平分不到 120 时就是 120。
    @Test func equalTabWidths() {
        #expect(TabBarRules.tabWidth(availableWidth: 640, tabCount: 4) == 143.5)
        #expect(TabBarRules.tabWidth(availableWidth: 480, tabCount: 4) == 120)
        #expect(TabBarRules.tabWidth(availableWidth: 640, tabCount: 12) == 120)
        #expect(TabBarRules.tabWidth(availableWidth: 640, tabCount: 2) == (640 - 24 - 4 - 4 - 26) / 2)
        for width in [640.0, 1000] {
            for count in 1...4 {
                #expect(TabBarRules.maxScroll(availableWidth: width, tabCount: count) == 0)
                let tab = TabBarRules.tabWidth(availableWidth: width, tabCount: count)
                let total = 2 * TabBarRules.sideMargin + Double(count) * tab + Double(count) * TabBarRules.gap
                    + TabBarRules.newTabButtonWidth
                #expect(abs(total - width) < 0.001, "\(width) \(count)")
            }
        }
        for width in [0.0, 10, 50, 66, 78] {
            for count in 1...4 { #expect(TabBarRules.tabWidth(availableWidth: width, tabCount: count) >= 0) }
        }
        #expect(TabBarRules.tabWidth(availableWidth: 480, tabCount: 0) == 0)
    }

    /// 放不下时的滚动：640 宽、12 个标签（120 宽）。露出来的一段是 640 − 12 − 26 − 4 = 598，标签一共到 12 + 12×120 + 11×4 = 1496，
    /// 最多滚 898。选中的标签滚最少的一段露出来；点的位置照滚动以后的算，＋ 上、露出来的一段外面不算。
    @Test func scrollingTabs() {
        let width = 640.0, count = 12
        #expect(TabBarRules.maxScroll(availableWidth: width, tabCount: count) == 898)
        #expect(TabBarRules.clampedScroll(-5, availableWidth: width, tabCount: count) == 0)
        #expect(TabBarRules.clampedScroll(5000, availableWidth: width, tabCount: count) == 898)
        #expect(TabBarRules.clampedScroll(300, availableWidth: width, tabCount: 3) == 0, "放得下了")
        func reveal(_ index: Int, from scroll: Double) -> Double {
            TabBarRules.scroll(revealing: index, from: scroll, availableWidth: width, tabCount: count)
        }
        #expect(reveal(0, from: 0) == 0)
        #expect(reveal(3, from: 0) == 0, "本来就露着")
        #expect(reveal(4, from: 0) == 30, "第五个露了一半：滚到它的右边正好露出来")
        #expect(reveal(11, from: 0) == 898)
        #expect(reveal(0, from: 898) == 0)
        for index in 0..<count {
            for start in [0.0, 333, 898] {
                let scroll = reveal(index, from: start)
                let left = 12 + Double(index) * 124 - scroll
                #expect(left >= 12 && left + 120 <= 598, "\(index) \(start)")
                for x in [left, left + 60, left + 119.9] {
                    #expect(TabBarRules.tabIndex(atX: x, availableWidth: width, tabCount: count, scroll: scroll) == index)
                }
            }
        }
        for x in [-1.0, 598, 610, 639] {
            #expect(TabBarRules.tabIndex(atX: x, availableWidth: width, tabCount: count, scroll: 300) == nil, "\(x)")
        }
    }

    /// 中键点到第几个标签：476 宽、3 个标签（138 宽）时第 i 个占 [12 + 142 i, 再加 138)；边距、间距、＋、更右边是 nil。
    /// 各种宽度和个数下每个标签的正中、两头都找得到它自己。没有标签、宽度是 0 时都是 nil。
    @Test func tabIndexAtX() {
        func index(_ x: Double) -> Int? { TabBarRules.tabIndex(atX: x, availableWidth: 476, tabCount: 3) }
        #expect(index(0) == nil)
        #expect(index(11.9) == nil)
        #expect(index(12) == 0)
        #expect(index(149.9) == 0)
        #expect(index(150) == nil, "间距")
        #expect(index(153.9) == nil, "间距")
        #expect(index(154) == 1)
        #expect(index(433.9) == 2)
        #expect(index(434) == nil, "最后一个和 ＋ 之间的间距")
        #expect(index(450) == nil, "＋")
        #expect(index(470) == nil, "右边的边距")
        #expect(index(1000) == nil)
        for width in [640.0, 1000] {
            for count in 1...4 {
                let tab = TabBarRules.tabWidth(availableWidth: width, tabCount: count)
                for i in 0..<count {
                    let left = TabBarRules.sideMargin + Double(i) * (tab + TabBarRules.gap)
                    for x in [left, left + tab / 2, left + tab - 0.01] {
                        #expect(TabBarRules.tabIndex(atX: x, availableWidth: width, tabCount: count) == i, "\(width) \(count) \(x)")
                    }
                }
            }
        }
        #expect(TabBarRules.tabIndex(atX: 50, availableWidth: 480, tabCount: 0) == nil)
        #expect(TabBarRules.tabIndex(atX: 12, availableWidth: 0, tabCount: 4) == nil)
    }

    /// ＋：平常能点、不置灰；到上限置灰但还能点、写上原因；启动画面、模态框时点不了；不看哪个窗口在前面。
    @Test(arguments: TabMenuRules.Scope.allCases) func newTabButton(scope: TabMenuRules.Scope) {
        typealias Button = TabBarRules.NewTabButton
        func button(modal: Bool = false, launch: Bool = false, full: Bool = false) -> Button {
            TabBarRules.newTabButton(in: TabMenuRules.State(scope: scope, appModal: modal, launchScreenUp: launch,
                                                            atLimit: full, tabCount: full ? 4 : 2))
        }
        #expect(button() == Button(dimmed: false, clickable: true, explainsLimit: false))
        #expect(button(full: true) == Button(dimmed: true, clickable: true, explainsLimit: true))
        #expect(button(launch: true) == Button(dimmed: true, clickable: false, explainsLimit: false))
        #expect(button(launch: true, full: true) == Button(dimmed: true, clickable: false, explainsLimit: false))
        #expect(button(modal: true, full: true) == Button(dimmed: true, clickable: false, explainsLimit: false))
    }
}
