import Foundation
import CompanionCore

/// 一个聊天标签页自己的东西：网页运行时、适配器、页面加载状态，以及原来放在 AppDelegate 上、只属于这一页的两样：
/// 上次的页面路径（lastPath）和排着的聚焦输入框任务（focusTask）。
/// 这里只放东西，不做事：正式运行时用 make(id:diagnostics:settings:) 建（启动时的那个在 AppDelegate 里），
/// 测试也可以把建好的运行时和适配器交给 init；lastPath 和 focusTask 由 ChatTabs 的 urlChanged、focusInputSoon 改，
/// 和它们原来在 AppDelegate 里时一样。阅读位置要用的几样（url、mainFrameCommits、pendingReadingRestore）也由 ChatTabs 改。
/// 应用里启动时建一个，之后由 ChatTabs 新增、重新打开、⌘ 点击链接时加（都经 ChatTabs.adopt(_:_:)）。
/// 标题（title、isLoading）由 ChatTabs 的 titleChanged 改。排好版的大小不在这里：它跟着藏起的网页视图记在窗口里
/// （ChatWindowController.hideInContainer，和把它固定在离开时大小的约束在一起），再显示时窗口拿它决定要不要补排版。
@MainActor
final class ChatTab {
    /// 由 TabList 发放（TabID 只能从那里来）。
    let id: TabID
    let runtime: WebRuntime
    let adapter: ChatGPTAdapter
    /// 这一页加载到哪一步了。窗口显示这一页时，ChatWindowController.page 就是它。
    /// 建标签页时建，带这个标签页的日志标签（和运行时、适配器的一样，见 init）。
    let page: PageLoadState
    /// 上次的页面路径（主机加路径，不含 query）。只有路径变了才算换了页面。
    var lastPath: String?
    /// 排着的聚焦输入框任务。再次请求聚焦时先取消它；关闭标签页时也取消（ChatTabs.close(_:)）。
    var focusTask: Task<Void, Never>?
    /// 正在看网页里排没排出对话内容（ChatTabs.watchConversation(_:)，带对话地址打开、遮挡等对话内容时）。看完自己清掉。
    var conversationWatch: Task<Void, Never>?
    /// 这一页现在的地址：运行时最近一次报的（含 query），ChatTabs.urlChanged 记。阅读位置的连续性规则拿它和记下时的比；
    /// 关闭时记入最近关闭的也是它（ChatTabs.close(_:)，是普通对话地址才记；它是 nil 时用 openedURL）。
    var url: URL?
    /// 打开这个标签页时要它加载的地址（重新打开、⌘ 点击链接；新增的、启动时的那个没有）。只在 url 是 nil 时用：
    /// 关闭时记入最近关闭的地址是 url ?? openedURL（ChatTabs.close(_:)）。网页还没报地址，或者第一次加载没提交就失败
    /// （WebKit 在 load 时马上报要加载的地址，失败后退回 nil）时关掉，记的就是它，不丢。网页报了别的地址时按报的。
    /// 不改 url 的意思：阅读位置的连续性规则只看网页报的。
    var openedURL: URL?
    /// 这一页的主框架提交过几次（每次提交，网页里就换了一份文档），ChatTabs 在运行时报提交时加一。
    /// 阅读位置的连续性规则用它看记下以后有没有提交过。
    var mainFrameCommits = 0
    /// 排版变化前记下的阅读位置，到该放回时这一页不是选中的：留在这里，等它再显示并按当前大小排好版
    /// （ChatTabs.tabShownAndLaidOut(_:)）再放回。一页最多一个（新的顶掉旧的，旧的丢弃）。
    /// 连续性规则说丢弃时（这一页在后台换了页面、提交过）当场丢弃并清掉网页里的；关闭标签页时丢掉（不碰网页）。
    var pendingReadingRestore: ReadingHold?
    /// 在后台打开、第一次加载时在显示着的页面下面渲染，等着到点藏起（ChatTabs.stopRenderingBehind(_:after:_:)）。
    /// 藏起一次或显示过以后不再等：之后的到点不动它。
    var awaitsBackgroundHide = false
    /// 这一页（这次加载以来）在后台排过版的宽度（点，取整）：现在的和先排过一遍的另一种模式的（ChatTabs.warmHiddenTabs）。
    /// 重新加载完成时清空。
    var warmedWidths: Set<Int> = []
    /// 第几次加载完成的页面（每次主文档加载完成加一）：先排一遍的结果只在还是同一个页面时记下。
    var loadedPages = 0
    /// 上一次读到的这一页的网页媒体状态（每秒读选中的那一页，ChatTabs.mediaTick()；只用来写“变了”的日志）。
    /// 每页一份：切换标签页后第一次读到的和换上来的这一页自己上次的比，不和换走的那一页的比。
    var mediaState = "none"
    /// 每秒读媒体状态的那一次还没结束（ChatTabs.mediaTick()）：这时到点的不再读，不叠着读。
    var mediaReadInFlight = false
    /// 网页标题（WKWebView.title，原样）和网页在不在加载（isLoading）：运行时最近一次报的（ChatTabs.titleChanged 记）。
    /// 标签栏照 TabBarRules.displayTitle 显示它（ChatTabs.tabBar）。标题是对话内容：只给标签栏，不写日志、不进诊断报告、
    /// 不当窗口标题；日志里的标签页只用序号（【标签N】）。关闭以后不再改。
    var title: String?
    var isLoading = false
    /// 进新对话页那一刻的网页标题（ChatTabs.urlChanged 记，见 TabBarRules.displayTitle 的 staleTitle）：网页标题还等于它时
    /// 标签显示“新聊天”。网页报了别的标题、或者去了既不是新对话页也不是对话的页面时清掉。
    var titleOnNewChat: String?
    /// 重启后放回、还没加载的标签页要加载的对话地址（ChatTabs.restore(_:)）：轮到它在后台加载（ChatTabs.preloadNext()）、
    /// 或在那之前第一次选中它时加载（ChatTabs.select(_:)），之后清掉。
    var deferredURL: URL?
    /// 放回的标签页上次退出时的标题（ChatTabs.restore(_:)）：网页还没给出自己的标题时（加载中、只有“ChatGPT”）标签上显示它
    /// （用户 11-29：点进去先变成“新聊天”再加载）。网页给出标题、或去了别的对话和新对话页以后清掉。
    var restoredTitle: String?

    /// 这个标签页的日志带的标签：就是它的运行时的（正式运行时是 id；测试里单独建的运行时不带，是 nil）。
    /// ChatTabs 为这个标签页写日志时用它（见 TabLog）。
    var logTag: TabID? { runtime.log.tab }

    /// 正式运行时建一个标签页：先建网页运行时（不自己看网络：网络状态由 ChatTabs 登记到全应用共用的那个上），
    /// 再建适配器，两者写的日志都带上标识 id 的标签。启动时的那个由 AppDelegate 这样建；之后加的（ChatTabs.newTab()、
    /// reopenClosedTab()、openLink(_:from:_:)）也这样建：AppDelegate 把同一个建法交给 ChatTabs（makeTab），
    /// 标识由 ChatTabs 从列表里发（list.append、reopen、insert(rightOf:)，再经 adopt(_:_:) 建）。
    static func make(id: TabID, diagnostics: Diagnostics, settings: AppSettings) -> ChatTab {
        let runtime = WebRuntime(diagnostics: diagnostics, settings: settings, watchesNetwork: false, tab: id)
        let adapter = ChatGPTAdapter(webView: runtime.webView, diagnostics: diagnostics, settings: settings, tab: id)
        return ChatTab(id: id, runtime: runtime, adapter: adapter)
    }

    /// 运行时和适配器由调用方建好再交进来：建立顺序（运行时 → 适配器）留在调用方（正式运行是 make）。
    /// 运行时登记到网络状态由 ChatTabs 做（启动时的那个在 ChatTabs.init，之后加的在 adopt(_:_:)）。
    /// 两者的日志要么都带这个标签页的标签，要么都不带（测试里单独建的），不能带别的标签页的。
    /// 页面状态在这里建，带同一个标签（PageLoadState.logTag）：窗口给不显示的页面写的行也带这个标签页的标签。
    init(id: TabID, runtime: WebRuntime, adapter: ChatGPTAdapter) {
        precondition(runtime.log.tab == adapter.log.tab && (runtime.log.tab == nil || runtime.log.tab == id),
                     "运行时和适配器的日志标签要是这个标签页的（或者都不带）")
        self.id = id
        self.runtime = runtime
        self.adapter = adapter
        page = PageLoadState(logTag: runtime.log.tab)
    }
}
