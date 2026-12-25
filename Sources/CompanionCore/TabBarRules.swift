import Foundation

/// 标签栏（阶段 4）的纯规则：标签上显示什么标题、要不要显示标签栏、每个标签多宽、末尾的 ＋ 看起来什么样。
/// 只做决定，不碰 AppKit / SwiftUI，不写日志。
/// ＋ 能不能点、要不要写上上限的说明和菜单项一起在 TabMenuRules（.tabBarNewTab）；这里只把它换成按钮的样子（newTabButton(in:)）。
///
/// 标题是对话内容：这里只决定显示什么。调用方只把结果交给标签栏，不写日志、不进诊断报告、不当窗口标题。
public enum TabBarRules {
    // MARK: - 标题

    /// 网站自己的通用标题。新对话页、还没起名的对话报的是不是它，M1 时核对（只比较是否等于它，不记标题内容）。
    public static let genericSiteTitle = "ChatGPT"

    /// 标签上显示的标题；nil 是显示本地化的“新聊天”。
    /// - 网页还在加载（isLoading）：nil。加载中报的标题可能是空的或上一页的（Q5：要不要改成保留上一个标题，上屏看过再定）。
    /// - 没有标题、空的、只有空白：nil。
    /// - 去掉首尾空白以后正好是 “ChatGPT”：nil。只比相等：“ChatGPT - x” 是真标题，照样显示。
    /// - 别的：去掉首尾空白以后的标题。
    /// - 在新对话页（onNewChatPage，主站首页）：nil。用户 11-25 报告：标签页里开了新对话，标签还是之前那段对话的名字——
    ///   ChatGPT 换到新对话页时不改网页标题。
    /// - staleTitle 不是 nil 并且网页标题还等于它：nil。它是进新对话页那一刻的标题；新对话发出第一条以后地址变成新的对话，
    ///   ChatGPT 起好名字之前网页标题还是之前那段对话的。网页报了别的标题以后调用方清掉它。
    public static func displayTitle(pageTitle: String?, isLoading: Bool, onNewChatPage: Bool = false,
                                    staleTitle: String? = nil) -> String? {
        guard !onNewChatPage, staleTitle == nil || pageTitle != staleTitle else { return nil }
        guard !isLoading, let title = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title != genericSiteTitle else { return nil }
        return title
    }

    // MARK: - 显示和宽度

    /// 多于一个标签页才显示标签栏（计划：只有一个标签页时不显示）。
    public static func showsBar(tabCount: Int) -> Bool {
        tabCount > 1
    }

    /// 标签栏左右两边各留的边距（点）。
    public static let sideMargin: Double = 12
    /// 相邻两个标签之间、最后一个标签和 ＋ 之间的间距（点）。
    public static let gap: Double = 4
    /// 末尾 ＋ 按钮的宽度（点）。
    public static let newTabButtonWidth: Double = 26

    /// 标签最窄多少（点）。再多的标签不继续变窄，标签栏横向滚动（用户 2026-12-15：小窗里标签多了一个字都看不到）。
    /// 标题占 120 − 10 − 26 = 84 点，12 点的字大约 7 个汉字。
    public static let minTabWidth: Double = 120

    /// 每个标签的宽度（标签一样宽，平分可用的宽度，不窄于 minTabWidth）。availableWidth 是标签栏的整个宽度（含两边边距）。
    /// 宽度 = (availableWidth − 2 × sideMargin − (tabCount − 1) × gap − gap − newTabButtonWidth) ÷ tabCount。
    /// 640 宽、4 个标签：(640 − 24 − 12 − 4 − 26) ÷ 4 = 143.5；5 个平分只有 114，用 120，放不下的滚动。
    /// tabCount 小于 1 时是 0。
    public static func tabWidth(availableWidth: Double, tabCount: Int) -> Double {
        guard tabCount >= 1 else { return 0 }
        let count = Double(tabCount)
        let fixed = 2 * sideMargin + (count - 1) * gap + gap + newTabButtonWidth
        return max(minTabWidth, (availableWidth - fixed) / count)
    }

    /// 标签能露出来的那一段的宽度：从标签栏左边到 ＋ 前面的间距。＋ 一直在右边，不跟着滚。
    public static func tabsViewport(availableWidth: Double) -> Double {
        max(0, availableWidth - sideMargin - newTabButtonWidth - gap)
    }

    /// 最多能滚多远（点）；标签都放得下时是 0。
    public static func maxScroll(availableWidth: Double, tabCount: Int) -> Double {
        guard tabCount >= 1 else { return 0 }
        let count = Double(tabCount)
        let content = sideMargin + count * tabWidth(availableWidth: availableWidth, tabCount: tabCount) + (count - 1) * gap
        let extra = content - tabsViewport(availableWidth: availableWidth)
        return extra > 0.01 ? extra : 0
    }

    /// 滚动量收进 0…maxScroll（关了标签、窗口变宽以后原来的可能太大）。
    public static func clampedScroll(_ scroll: Double, availableWidth: Double, tabCount: Int) -> Double {
        min(max(0, scroll), maxScroll(availableWidth: availableWidth, tabCount: tabCount))
    }

    /// 让第 index 个标签整个露出来要滚到哪里：已经整个露着时不动，否则滚最少的一段（左边留出 sideMargin）。
    public static func scroll(revealing index: Int, from scroll: Double, availableWidth: Double, tabCount: Int) -> Double {
        let width = tabWidth(availableWidth: availableWidth, tabCount: tabCount)
        let left = sideMargin + Double(index) * (width + gap)
        let lowest = left + width - tabsViewport(availableWidth: availableWidth)
        let wanted = min(max(clampedScroll(scroll, availableWidth: availableWidth, tabCount: tabCount), lowest), left - sideMargin)
        return clampedScroll(wanted, availableWidth: availableWidth, tabCount: tabCount)
    }

    /// 滚了 scroll 时第 index 个标签是不是整个露着。
    public static func isFullyVisible(_ index: Int, scroll: Double, availableWidth: Double, tabCount: Int) -> Bool {
        let width = tabWidth(availableWidth: availableWidth, tabCount: tabCount)
        let left = sideMargin + Double(index) * (width + gap)
            - clampedScroll(scroll, availableWidth: availableWidth, tabCount: tabCount)
        return left >= -0.01 && left + width <= tabsViewport(availableWidth: availableWidth) + 0.01
    }

    /// 横向位置 x（从标签栏左边量）落在第几个标签上（从 0 数）：第 i 个占 [sideMargin + i × (宽度 + gap), 再加一个宽度)，
    /// 宽度是 tabWidth(availableWidth:tabCount:)；滚动了 scroll 时都往左移这么多。落在边距、标签之间的间距、＋ 上或更右边时是 nil。
    /// 中键关标签页、悬停提示用（TabBarHost）。
    public static func tabIndex(atX x: Double, availableWidth: Double, tabCount: Int, scroll: Double = 0) -> Int? {
        let width = tabWidth(availableWidth: availableWidth, tabCount: tabCount)
        let offset = x + scroll - sideMargin
        guard width > 0, x >= 0, x < tabsViewport(availableWidth: availableWidth), offset >= 0 else { return nil }
        let index = Int((offset / (width + gap)).rounded(.down))
        guard index < tabCount, offset - Double(index) * (width + gap) < width else { return nil }
        return index
    }

    // MARK: - ＋

    /// 标签栏末尾的 ＋ 这一刻的样子。
    public struct NewTabButton: Hashable, Sendable {
        /// 看起来不可用（置灰）：点不了，或者已到上限（还能点，点了显示到上限的提示）。
        public var dimmed: Bool
        /// 能点。
        public var clickable: Bool
        /// 带上“最多打开 N 个标签页”的说明（悬停提示、读屏）。
        public var explainsLimit: Bool

        public init(dimmed: Bool, clickable: Bool, explainsLimit: Bool) {
            self.dimmed = dimmed
            self.clickable = clickable
            self.explainsLimit = explainsLimit
        }
    }

    /// ＋ 在 state 下的样子：能不能点、写不写上限的说明照 TabMenuRules.look(.tabBarNewTab, in:)；
    /// 点不了或者写着上限的说明时置灰。
    public static func newTabButton(in state: TabMenuRules.State) -> NewTabButton {
        let look = TabMenuRules.look(.tabBarNewTab, in: state)
        return NewTabButton(dimmed: !look.enabled || look.explainsLimit, clickable: look.enabled,
                            explainsLimit: look.explainsLimit)
    }
}
