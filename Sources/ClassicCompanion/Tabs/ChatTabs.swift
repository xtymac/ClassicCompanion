import AppKit
import CompanionCore

/// 标签页和窗口之间的接线：把每个标签页的网页运行时的回调接到窗口上（wire(_:)），加上换页面（urlChanged）和聚焦输入框
/// （focusInputSoon）。原来都写在 AppDelegate 里，搬过来是为了能在不建 AppDelegate、不开应用的测试里核对这些顺序
/// （LaunchWiringTests、TabEventOwnershipTests）：冷启动看起来对不对就靠它们。
/// 对选中的标签页做的操作（新对话、⌘R、窗口显示后、排版变化前后的阅读位置、每秒的媒体状态、证据采集和媒体实验）
/// 和改设置时每个标签页都要跟着改的几样也在这里，AppDelegate 只调用。
///
/// 这里有一组标签页（tabs，按从左到右）和选中的那个（selected）。顺序、选中项和标识都由 list（TabList）决定。
/// 换选中的只经 select(_:)（切换标签页：先改选中项，再让窗口显示它，再做跟着它的事）。新增标签页只经 newTab()，
/// 关闭标签页只经 closeTab(_:)（closeSelectedTab()），重新打开最近关闭的只经 reopenClosedTab()，
/// ⌘ 点击聊天链接在新标签页打开只经 openLink(_:from:_:)（3.12，网页运行时交来）。
/// 开始时只有启动时的那一个，它就是选中的、窗口显示着的。应用里调用这些入口的是按键（3.10，handleKey(_:_:)：⌘T、⇧⌘T、
/// ⌘W、⇧⌘W、切换的键）、菜单（3.11，TabMenus：同样的入口，不经 handleKey）、⌘ 点击聊天链接（3.12）、标签栏（4.5：
/// select(id:)、closeTab(id:)、newTabFromBar()，经 tabBar 上的回调）和新对话（newChat()：有空位时经 newTab() 开在新标签页）。
/// 不用这些键、菜单项、新对话和 ⌘ 点击时一直只有启动时的那一个，和原来一样。
///
/// 规则：事件属于发出它的标签页，接线时就绑定那个标签页，处理时明确传着它，不在中途拿“现在选中的”来代替。
/// - 标签页自己的状态（页面加载状态、lastPath、适配器的代号、它自己的日志）不管选没选中都照常改。
/// - 窗口和全应用的事（隐藏窗口、聚焦输入框、记下可恢复的对话地址）只在它是选中的标签页时做。
///   页面加载状态的窗口部分由 ChatWindowController 判断（只有显示着的页面动窗口），这里不重复判断。
/// - 排着的任务（80ms 后聚焦、0.8 秒后记媒体状态）带着排下它的标签页（weak），到点时它不再是对的对象就不做。
/// - 网页的对话框（提示框、确认框、文件选择）：选中的标签页的马上显示；别的标签页的排在它自己身上，等它被选中再显示
///   （select(_:)），它关闭时按取消处理（WebRuntime.cancelDialogs()；关显示着的那一页时在切换到邻居之前，见 closeTab(_:)）。
///   别的标签页要开新窗口（登录等弹窗）：不开（用户 11-20 定：切回那一页再点一次）。
///   文件选择不是模态的：开着时切换走，它不收起，结果照样给发出它的那一页（用户 11-20 定）。
///   标签页开着的弹窗（窗口在屏幕上）发出的对话框属于弹窗，马上显示，不跟着标签页排着（规则在 WebRuntime 的 WKUIDelegate 那一段）。
/// - 外部链接：不显示的标签页的不交给浏览器（取消、写一行，WebRuntime.openExternally(_:from:)）。
/// 操作也一样：对选中的标签页做的操作在开始这一刻取选中的那个，之后一直明确传着它，等过之后（await、定时、窗口的下一个回调）
/// 不再回来读“现在选中的”。等完先看它还在不在这组里，不在就不做；会被更新的请求取代的（聚焦）还看代号。
/// 后台的事从不改前台。设置（网页增强、页面缩放、网页无障碍、弹窗标题）每个标签页都改。
/// 每个标签页的运行时在这组里时都登记在共用的网络状态上（NetworkStatus 只通知，重试与否由各页自己的恢复规则决定），
/// 离开这组时去掉（tabLeft(_:)）。关闭标签页的收尾见 close(_:)：先让它的运行时、适配器和页面状态进入关闭态，再拿掉。
/// 这里写的某个标签页的日志（页面变化、媒体状态、实验）带那个标签页的标签（TabLog，见 log(_:_:_:)）；窗口的日志不带
/// （例外：不显示的页面的遮挡结束时窗口写的那一行带那一页的标签，见 ChatWindowController.endLaunchScreen(_:for:)）。
/// 选中的标签页和窗口显示着的页面要一致：启动时建窗口传的就是启动的那个标签页的 page；之后 select(_:) 两边一起换
/// （测试另有 selectForTesting，只换这两样）。
///
/// 要用到的 AppDelegate 的东西由 AppDelegate 交进来（正式运行时的做法写在各项旁边），测试换成记录。
@MainActor
final class ChatTabs {
    /// 顺序、选中项、上限，和标识的来源（TabID 只能由 TabList 发放）。tabs 和它一一对应、顺序相同。
    private(set) var list: TabList
    /// 从左到右，和 list.tabs 一样的顺序。
    private(set) var tabs: [ChatTab]
    private let windowController: ChatWindowController
    private let diagnostics: Diagnostics
    /// 全应用共用的网络状态。这组里的每个标签页的运行时都登记在上面。
    private let network: NetworkStatus
    /// 隐藏窗口，参数是写进日志的原因。AppDelegate：windowController.hide(reason:)。
    private let hideWindow: @MainActor (String) -> Void
    /// 聚焦官方输入框，返回结果代码。AppDelegate：适配器的 focusInput()。
    private let focusInput: @MainActor (ChatGPTAdapter) async -> String
    /// 记下可以恢复的对话地址。AppDelegate：settings.lastConversationURL。
    private let saveLastConversation: @MainActor (URL) -> Void
    /// 网页媒体状态，只写日志。AppDelegate：适配器的 webMediaState()。
    private let mediaState: @MainActor (ChatGPTAdapter) async -> String
    /// 在页面里点官方的“新对话”入口，确定没点到时返回 false（调用方再整页加载）。AppDelegate：适配器的 openNewChatInPage()。
    /// 它要在真实页面里跑脚本，所以交进来：测试换成记录，并且能在它等着的时候换选中的标签页。
    private let openNewChat: @MainActor (ChatGPTAdapter) async -> Bool
    /// 新增标签页（newTab()）时用标识建一个标签页。AppDelegate：建启动时的那个标签页用的同一个建法（ChatTab.make，
    /// 同一份诊断和设置），所以新的那一页建的时候就照现在的设置（页面缩放、网页增强、网页无障碍）。
    /// 测试换成同样的建法再让加载请求不发出去。不新增标签页的测试可以不交（nil）；没交就调用 newTab() 是用错了（断言）。
    private let makeTab: (@MainActor (TabID) -> ChatTab)?
    /// 找回窗口（D9：窗口没显示时新增标签页，先找回窗口再新增；到上限时先找回窗口再显示到上限的提示）。AppDelegate：windowController.reveal()
    /// （点 Dock、⌘Tab 找回窗口的同一个入口，保持现在的模式）。测试换成记录：测试不显示窗口。
    /// 和 makeTab 一样，不新增标签页的测试可以不交；没交就调用 newTab() 是用错了（断言）。
    private let revealWindow: (@MainActor () -> Void)?
    /// 窗口是不是 key 窗口（加载完成时据此决定要不要聚焦）。就是 windowController.isKey；
    /// 只有测试换它：测试不显示窗口，窗口不会成为 key 窗口。
    var windowIsKey: @MainActor () -> Bool
    /// 窗口显示着：可见，并且没有最小化到 Dock（新增标签页时据此决定要不要先找回窗口）。就是窗口的 isVisible、isMiniaturized；
    /// 只有测试换它：测试不显示窗口，窗口总是不可见。
    var windowIsVisible: @MainActor () -> Bool
    /// 窗口里的提示（3.11，见 TabHint）：到上限、第一次有多个标签页。就是窗口的提示（ChatWindowController.hints 的
    /// show(_:onDisplayed:)）；第二个参数在提示真正显示过时调用（只有第一次有多个标签页的提示交，用来记下）。
    /// 只有测试换它。不出声（D8 的提示音占位已经去掉，用户 11-20 定）。
    var showHint: @MainActor (TabHint, (@MainActor () -> Void)?) -> Void
    /// “第一次有多个标签页”的提示显示过没有（每次安装一次）。AppDelegate：settings（存在 UserDefaults）；
    /// 没交进来时只记在内存里（测试不写 UserDefaults）。
    var tipRecord: any TabTipRecord = MemoryTabTipRecord()
    /// 标签页的个数变了（加进来、关掉）。AppDelegate：TabMenus.refresh()（菜单项和左上角 × 的提示跟着改）。
    /// 调用时标签栏模型（tabBar）已经是新的（refreshTabBar() 在它之前）。
    var onTabsChanged: (@MainActor () -> Void)?
    /// 顶部返回箭头要跟着改（参数：要不要显示、选中的那一页）：选中的标签页的地址、能否后退前进变了（wire(_:)），
    /// 或者换了选中的标签页（select(_:)：切换、关掉显示着的那一页、新增、重新打开都经它）。不显示的标签页的历史变了不调用。
    /// AppDelegate：变了才改 toolbarState.showsBack，写一行。
    var onBackButtonChange: (@MainActor (Bool, WebRuntime) -> Void)?
    /// 标签栏要显示的东西（4.2）：从左到右的标签页、各自显示的标题、选中的、要不要显示、＋ 的样子。
    /// 这组每次改 list（加进来、切换、关掉）和某一页的标题、加载中变了时重算（refreshTabBar()）。
    /// 由建这组的一方交进来（AppDelegate 先建它，窗口的标签栏视图 TabBarView 和这里用同一个）；它上面的点按在 init 里接到
    /// select(id:)、closeTab(id:)、newTabFromBar()。
    let tabBar: TabBarModel
    /// 记下、放回、丢弃阅读位置：就是运行时的 holdReadingPosition()（返回这一次的编号）、
    /// restoreReadingPosition(_:confirmingContinuation:)（编号、要不要网页确认）、discardReadingPosition(_:)（编号）。
    /// 只有测试换它们：网页里没有页面，看不到效果，换成记录才看得出给了哪个标签页、哪一次。
    var holdReadingPosition: @MainActor (WebRuntime) -> Int = { $0.holdReadingPosition() }
    var restoreReadingPosition: @MainActor (WebRuntime, Int, Bool) -> Void = {
        $0.restoreReadingPosition($1, confirmingContinuation: $2)
    }
    var discardReadingPosition: @MainActor (WebRuntime, Int) -> Void = { $0.discardReadingPosition($1) }
    /// 证据采集和媒体实验对一个标签页做的事交给谁。就是 TabEvidenceTarget(tab:)（它的适配器和网页视图）；
    /// 只有测试换它：真的步骤要真实页面，换成记录才能在步骤之间换选中的标签页、看每一步对哪个标签页做。
    var evidenceTarget: @MainActor (ChatTab) -> any EvidenceTarget = { TabEvidenceTarget(tab: $0) }
    /// 在后台打开的标签页（⌘ 点击链接）的网页视图在显示着的网页视图下面渲染多久（见 openLink(_:from:_:) 第 2 步）：
    /// 第一次主框架加载完成后再等 backgroundRenderSettle 秒（ChatGPT 加载完主框架以后才去取、排对话的内容），
    /// 从打开起最多 backgroundRenderLimit 秒（一直没加载完成：断网、重试中）。只有测试改它们。
    var backgroundRenderSettle: TimeInterval = 5
    var backgroundRenderLimit: TimeInterval = 30
    /// 带对话地址打开的标签页等对话内容时（见 watchConversation(_:)）：网页里有没有排出对话内容。就是它的适配器
    /// conversationContentShown()；只有测试换它：网页里没有真的页面。
    var conversationShown: @MainActor (ChatTab) async -> Bool = { await $0.adapter.conversationContentShown() }
    /// 等对话内容时隔多久看一次。只有测试改它。
    var conversationCheckInterval: TimeInterval = 0.25
    /// 聚焦请求的代号，每次 focusInputSoon(for:) 请求聚焦、每次切换标签页（select(_:)）都加一（不管是哪个标签页的）。
    /// 窗口里只有一个键盘焦点，最新的请求说了算：排着的聚焦到点时代号变了就不做，哪怕它的标签页又被选中了（选中 A → B → A）。
    private var focusGeneration = 0
    /// 留着的标签页：关闭了、还没释放的那一个（最多一个，和 list.kept 一一对应），见 park(_:)。不在 tabs 里、不算上限、
    /// 不在标签栏上。closedTabKeepTime 秒后、又关闭一个标签页时、退出时释放（releaseParkedTab(_:)）；之前 ⇧⌘T 原样放回。
    private(set) var parked: ChatTab?
    /// 到时间释放留着的那一个的任务（scheduleParkExpiry(_:)）。放回、释放时取消。
    private var parkExpiry: Task<Void, Never>?
    /// 关闭的标签页留多久（秒）：正式运行是 TabList.closedTabKeepSeconds（60）。0：不留，关闭时马上释放（原来的做法）。
    /// 只有测试改它（测试不等 60 秒；只测释放这一步的测试设成 0）。
    var closedTabKeepTime: TimeInterval = TabList.closedTabKeepSeconds
    /// 排版变化前记下阅读位置、窗口还没说排版结束的，按记下的先后（和窗口的前后两个回调一一配对）。
    /// 其中已经丢弃的（isSettled）留在原位、到时什么都不做。见 holdReadingPositionForLayout()。
    private var readingHolds: [ReadingHold] = []
    /// 切换走时还在播放声音、留在显示着的网页视图下面渲染的那一个（最多一个），见 keepPlayingBehind(_:)。
    /// 每秒读媒体状态时也读它（mediaTick()），不再播放时藏起；再选中、关闭、留着、拿掉时不再算。
    /// 换了（开始留一页、不再留）时声音的计时从头算（resetSoundBehind()）。
    private(set) weak var playingBehind: ChatTab? {
        didSet { if playingBehind !== oldValue { resetSoundBehind() } }
    }
    /// 留在下面的那一页什么时候算放完要看真的声音输出，见 checkSoundBehind(_:)。下面三个时刻都用 clock()。
    /// 开始留它的时刻。
    private var behindSince: Date?
    /// 媒体进程从这一刻起一直读到“没有声音输出”（中间读到有声音、读不出来都清掉）。
    private var behindSilentSince: Date?
    /// 上一次读到媒体进程有声音输出的时刻。
    private var behindLastSound: Date?
    /// 这个应用的 WebKit 媒体进程这一刻有没有在输出声音（nil：读不出来）。AppDelegate：运行时的
    /// mediaProcessOutputsAudio()（CoreAudio，见 MediaProcessAudio）。默认 nil：测试不碰 CoreAudio，没接上时只按兜底的时限藏起。
    var soundOutput: @MainActor (ChatTab) -> Bool? = { _ in nil }
    /// 一直没有声音输出多久（秒）藏起留在下面的那一页；读不出来时“最近有声音”也按这个时长算。只有测试改它。
    var behindSilenceLimit: TimeInterval = 60
    /// 读不出有没有声音输出时，留在下面多久（秒）藏起。只有测试改它。
    var behindUnknownLimit: TimeInterval = 15 * 60

    /// list：启动时的列表，只有 tab 一个、并且选中它（tab 的标识就是从它来的）。
    /// 窗口在这之前已经用 tab 的网页视图和 page 建好：所以选中的标签页和窗口显示着的页面一开始就一致。
    /// 提示里的“重新加载”、窗口显示后、排版变化前后、切模式时的快照和排版是窗口的，在这里接一次（各自对选中的标签页做，
    /// 见 reloadSelectedTab()、windowDidShow(_:)、holdReadingPositionForLayout()、restoreReadingPositionAfterLayout()），
    /// wire(_:) 不再改它们。
    /// tab 的运行时在这里登记到 network。原来 AppDelegate 在建好运行时之后马上登记；那时和这里之间都在同一轮里同步执行，
    /// 网络状态的第一次报告要等回到主队列才到，登记时还不知道状态，什么都不补发，所以挪到这里看不出差别。
    /// makeTab、revealWindow 只有新增标签页（newTab()）用，见各自的说明。
    init(list: TabList, tab: ChatTab, windowController: ChatWindowController, diagnostics: Diagnostics,
         network: NetworkStatus,
         hideWindow: @escaping @MainActor (String) -> Void,
         focusInput: @escaping @MainActor (ChatGPTAdapter) async -> String,
         saveLastConversation: @escaping @MainActor (URL) -> Void,
         mediaState: @escaping @MainActor (ChatGPTAdapter) async -> String,
         openNewChat: @escaping @MainActor (ChatGPTAdapter) async -> Bool,
         makeTab: (@MainActor (TabID) -> ChatTab)? = nil,
         revealWindow: (@MainActor () -> Void)? = nil,
         tabBar: TabBarModel = TabBarModel()) {
        precondition(list.tabs == [tab.id] && list.selected == tab.id, "启动时只有这一个标签页，并且选中它")
        self.list = list
        tabs = [tab]
        self.tabBar = tabBar
        self.windowController = windowController
        self.diagnostics = diagnostics
        self.network = network
        self.hideWindow = hideWindow
        self.focusInput = focusInput
        self.saveLastConversation = saveLastConversation
        self.mediaState = mediaState
        self.openNewChat = openNewChat
        self.makeTab = makeTab
        self.revealWindow = revealWindow
        windowIsKey = { windowController.isKey }
        showHint = { [weak windowController] hint, displayed in windowController?.hints.show(hint, onDisplayed: displayed) }
        windowIsVisible = { windowController.window.map { $0.isVisible && !$0.isMiniaturized } ?? false }
        windowController.onReloadRequest = { [weak self] in self?.reloadSelectedTab() }
        windowController.onDidShow = { [weak self] kind in self?.windowDidShow(kind) }
        windowController.onWillChangeLayout = { [weak self] in self?.holdReadingPositionForLayout() }
        windowController.onDidChangeLayout = { [weak self] in
            self?.restoreReadingPositionAfterLayout()
            self?.relayoutHiddenTabsSoon()
        }
        windowController.onHiddenShadeStale = { [weak self] in self?.relayoutHiddenTabsSoon() }
        // 切模式时的快照和按目标大小排版：窗口这一刻显示着的页面，也就是这一刻选中的标签页。
        // 切换标签页后的补排版也用这个排版（窗口在显示换上来的页面以后调用，那时选中的已经是它）。
        windowController.onSnapshotPage = { [weak self] done in
            guard let self else { return done(nil) }
            self.selected.runtime.snapshotPage(done)
        }
        windowController.onPrepareLayout = { [weak self] size, done in
            guard let self else { return done() }
            self.selected.runtime.prepareLayout(size: size, done: done)
        }
        // 标签页的键（含 ⌘W）：窗口的按键监视认出来以后交给这里（handleKey(_:_:)）。
        windowController.onTabKey = { [weak self] key, context in self?.handleKey(key, context) ?? false }
        // 标签栏上的点按（4.5）。
        tabBar.onSelect = { [weak self] id in self?.select(id: id) }
        tabBar.onClose = { [weak self] id in self?.closeTab(id: id) }
        tabBar.onNewTab = { [weak self] in _ = self?.newTabFromBar() }
        network.add(tab.runtime)
        refreshTabBar()
    }

    /// 选中的标签页。
    var selected: ChatTab {
        guard let tab = tabs.first(where: { $0.id == list.selected }) else { preconditionFailure("选中项不在标签页里") }
        return tab
    }

    /// tab 是不是选中的那个（按对象比，不只比标识）。
    func isSelected(_ tab: ChatTab) -> Bool {
        selected === tab
    }

    /// tab 还在这组标签页里。
    func holds(_ tab: ChatTab) -> Bool {
        tabs.contains { $0 === tab }
    }

    /// 后退、前进（⌘[ ⌘]、鼠标侧键、菜单、顶部返回箭头）作用的页面：这次操作的窗口（HistoryNavigation.commandWindow）
    /// 是聊天窗口时，是这一刻选中的标签页的运行时；登录弹窗等别的窗口在前面时没有目标（HistoryNavigation.target）。
    /// 每次操作开始时调用一次，之后只对返回的这一页操作，途中换了选中的标签页也不改。
    func historyPage(commandWindow: AnyObject?) -> WebRuntime? {
        HistoryNavigation.target(for: commandWindow, chatWindow: windowController.window, page: selected.runtime)
    }

    /// 顶部返回箭头照这一刻选中的标签页报一次（onBackButtonChange）。
    private func backButtonMayHaveChanged() {
        let page = selected.runtime
        onBackButtonChange?(page.showsBackButton, page)
    }

    /// 启动画面还在：这组里有页面的启动画面（启动时的那种遮挡）还盖着，到时限后还在等提交也算
    /// （ChatWindowController.coversWithLaunchScreen(_:)）。只有启动时的那个标签页会有：启动画面只在启动时开始一次
    /// （beginLaunchScreen()）。新标签页的遮挡不算，窗口那层显不显示也不看（看的是页面自己的遮挡状态）。
    /// 计划 4.3“启动画面还在的时候不能新增标签页”：新增、重新打开的入口（open(_:place:line:)）在它为 true 时不加，
    /// ⌘ 点击链接（openLink(_:from:_:)）不打开，菜单项置灰也看它（TabMenus）。
    var isLaunchScreenUp: Bool {
        tabs.contains { windowController.coversWithLaunchScreen($0.page) }
    }

    /// 加一个标签页：放在最右，不选中，接好线，登记到网络状态。标识从 list 来，先发标识再由 make 用它建标签页
    /// （正式运行是 ChatTab.make：运行时和适配器建的时候就知道自己的标识，日志从第一行起带标签）。
    /// 已到上限时返回 nil，什么都不加，也不调用 make。新增标签页的入口 newTab() 经它加（建法是 makeTab）；
    /// 测试也用它加一个从不显示的标签页。
    func add(_ make: (TabID) -> ChatTab) -> ChatTab? {
        guard case .added(let id) = list.append(select: false) else { return nil }
        return adopt(id, make)
    }

    /// list 刚放进去、不选中的标识 id：用 make 建标签页，放进 tabs 里和 list 一样的位置，接好线，登记到网络状态。
    /// 加在最右（add(_:)）、放回原位置（reinsertClosedTab(_:)）和放在来源页右边（openLink(_:from:_:)）都经这里：
    /// 放在哪由 list 定，tabs 照抄 list 的位置，
    /// 两者顺序总是一样。make 运行的那一会儿 list 已经有它、tabs 还没有；这时这里的代码都不运行（make 只建标签页）。
    private func adopt(_ id: TabID, _ make: (TabID) -> ChatTab) -> ChatTab {
        let tab = make(id)
        precondition(tab.id == id, "新标签页要用这次发的标识")
        guard let index = list.tabs.firstIndex(of: id) else { preconditionFailure("list 里刚放进去的标识") }
        tabs.insert(tab, at: index)
        wire(tab)
        // 接好线再登记：已经知道网络状态时马上补发给它（断网时加进来的页面也等得到“网络恢复”），
        // 补发引起的变化照常到它自己的页面状态。
        network.add(tab.runtime)
        refreshTabBar()
        onTabsChanged?()
        return tab
    }

    // MARK: - 重启后恢复标签页

    /// 退出时开着的标签页（用户 11-28：重装、更新、⌘Q 以后之前打开的标签页都不见了）：从左到右每个有对话地址的标签页
    /// （NavigationPolicy.restorableConversationURL，不含 query；新对话页、临时聊天没有，不记）和标签上显示的标题；
    /// selected 是选中的那一页在这些里的位置，选中的那一页没记就是 nil。还没加载的（重启后放回的）照放回时的地址和标题记。
    func savedTabs() -> SavedTabs {
        var saved: [SavedTab] = [], selectedIndex: Int?
        for tab in tabs {
            guard let url = NavigationPolicy.restorableConversationURL(tab.deferredURL ?? tab.url ?? tab.openedURL) else { continue }
            if isSelected(tab) { selectedIndex = saved.count }
            let title = TabBarRules.displayTitle(pageTitle: tab.title, isLoading: false,
                                                 onNewChatPage: false, staleTitle: tab.titleOnNewChat)
            saved.append(SavedTab(url: url, title: title))
        }
        return SavedTabs(tabs: saved, selected: selectedIndex)
    }

    /// 启动时放回上次退出时开着的标签页：按原来的顺序，选中的还是那一个，它就是启动时的那一页（返回它要加载的地址）。
    /// 别的标签页只建好、带着标题，先不加载：启动的那一页加载好以后在后台一个一个加载（见“放回的标签页在后台加载”）；
    /// 轮到之前就切过去的，切过去时加载（select(_:)）。到上限放不下的不放。
    /// 不放回、返回 nil（照原来只恢复一个对话）：记下的少于两个、选中的不在里面、这组已经不止一个标签页。
    func restore(_ saved: SavedTabs) -> URL? {
        guard saved.tabs.count > 1, let selectedIndex = saved.selected, saved.tabs.indices.contains(selectedIndex),
              tabs.count == 1, let makeTab else { return nil }
        let launch = tabs[0]
        launch.title = saved.tabs[selectedIndex].title
        launch.restoredTitle = saved.tabs[selectedIndex].title
        launch.openedURL = saved.tabs[selectedIndex].url
        var restored: [ChatTab] = []
        for (index, entry) in saved.tabs.enumerated() where index != selectedIndex {
            let result = index < selectedIndex ? list.insert(leftOf: launch.id) : list.append(select: false)
            guard case .added(let id) = result else { break }
            let tab = adopt(id, makeTab)
            tab.deferredURL = entry.url
            tab.openedURL = entry.url
            tab.title = entry.title
            tab.restoredTitle = entry.title
            restored.append(tab)
        }
        refreshTabBar()
        logGroup("tabs", "放回上次的 \(tabs.count) 个标签页（选中第 \(tabs.firstIndex { $0 === launch }.map { $0 + 1 } ?? 0) 个）")
        preloadRestored(restored, launch: launch)
        return saved.tabs[selectedIndex].url
    }

    // MARK: - 放回的标签页在后台加载
    //
    // 用户 11-29：放回的标签页点进去还要等加载。所以启动后在后台一个一个加载它们：
    // - 什么时候开始：启动的那一页第一次加载完成（或放回后 restorePreloadLaunchLimit 秒，先到的那个），再等 restorePreloadDelay 秒
    //   （不和启动的那一页抢）。
    // - 顺序：离选中的那一个最近的先（一样近的按标签页的顺序，左边的先），一次一个：前一个第一次加载完成、或开始后
    //   restorePreloadTabLimit 秒，才开始下一个。轮到时已经关了、已经加载了（用户先切过去，select(_:) 加载了）的跳过。
    // - 怎么加载：和 ⌘ 点击链接在后台打开的一样（openLink(_:from:_:) 第 2–4 步）——网页视图放进窗口的容器、在显示着的
    //   网页视图下面渲染（addBackgroundWebView(_:)，固定在容器现在的大小），盖上新标签页的遮挡（等对话内容），加载，
    //   加载完成后 backgroundRenderSettle 秒或 backgroundRenderLimit 秒藏起。第一次选中时和别的藏着的一样换上来
    //   （大小、缩放变了就补排版），不再盖着加载。
    // - 每开始一个写一行（带它的标签），都轮完写一行。不另看设置：放回本身已经看了“恢复上次的对话”。

    /// 启动的那一页最多等多久、它好了以后再等多久、每一个最多等多久（秒）。只有测试改它们。
    var restorePreloadLaunchLimit: TimeInterval = 10
    var restorePreloadDelay: TimeInterval = 3
    var restorePreloadTabLimit: TimeInterval = 20
    /// 还没轮到的，按轮到的先后。
    private var preloadQueue: [TabID] = []
    /// 在等它第一次加载完成的那一个（启动的那一页，或者正在后台加载的那一个）。
    private weak var preloadAwaited: ChatTab?
    /// 排着的下一步（等时限、等 restorePreloadDelay）。
    private var preloadStep: Task<Void, Never>?
    /// 等的那一个到了以后做什么。
    private var preloadNextStep: (@MainActor () -> Void)?

    /// 放回以后（restore(_:)）：排好先后，等启动的那一页第一次加载完成。order 是放回的标签页（不含启动的那一页）。
    private func preloadRestored(_ order: [ChatTab], launch: ChatTab) {
        let center = tabs.firstIndex { $0 === launch } ?? 0
        let indexed = order.compactMap { tab in tabs.firstIndex { $0 === tab }.map { (tab, $0) } }
        preloadQueue = indexed.sorted { (abs($0.1 - center), $0.1) < (abs($1.1 - center), $1.1) }.map(\.0.id)
        if launch.page.hasFinishedFirstLoad { return preloadAfterDelay() }
        awaitFirstLoad(of: launch, limit: restorePreloadLaunchLimit) { [weak self] in self?.preloadAfterDelay() }
    }

    /// 等 tab 第一次加载完成（preloadTabLoaded(_:)）或 limit 秒，先到的那个，然后 next。
    private func awaitFirstLoad(of tab: ChatTab, limit: TimeInterval, then next: @escaping @MainActor () -> Void) {
        preloadAwaited = tab
        preloadNextStep = next
        preloadStep?.cancel()
        preloadStep = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(limit * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.preloadStep = nil
            self.preloadAdvance()
        }
    }

    /// 等的那一个到了（加载完成或到时限）：不再等它，做下一步。
    private func preloadAdvance() {
        preloadStep?.cancel()
        preloadStep = nil
        preloadAwaited = nil
        let next = preloadNextStep
        preloadNextStep = nil
        next?()
    }

    /// 这组里的页面第一次加载完成（wire(_:) 的加载完成）：是在等的那一个就做下一步。
    private func preloadTabLoaded(_ tab: ChatTab) {
        guard preloadAwaited === tab, preloadNextStep != nil else { return }
        preloadAdvance()
    }

    /// 启动的那一页好了：等 restorePreloadDelay 秒再开始第一个。
    private func preloadAfterDelay() {
        let delay = restorePreloadDelay
        preloadStep?.cancel()
        preloadStep = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.preloadStep = nil
            self.preloadNext()
        }
    }

    /// 开始下一个还在这组里、还没加载的；没有了就写一行，结束。
    private func preloadNext() {
        while !preloadQueue.isEmpty {
            let id = preloadQueue.removeFirst()
            guard let tab = tabs.first(where: { $0.id == id }), let url = tab.deferredURL else { continue }
            tab.deferredURL = nil
            log(tab, "tabs", "放回的标签页在后台加载")
            // 和 ⌘ 点击链接在后台打开的一样（openLink(_:from:_:) 第 2–4 步）。
            windowController.addBackgroundWebView(tab.runtime.webView)
            windowController.beginNewTabCover(for: tab.page, awaitingContent: awaitsConversation(tab, url))
            tab.runtime.load(url)
            tab.awaitsBackgroundHide = true
            stopRenderingBehind(tab, after: backgroundRenderLimit, "到时限（\(String(format: "%g", backgroundRenderLimit)) 秒）")
            watchConversation(tab)
            awaitFirstLoad(of: tab, limit: restorePreloadTabLimit) { [weak self] in self?.preloadNext() }
            return
        }
        logGroup("tabs", "放回的标签页都加载好了")
    }

    /// 测试用：运行时和适配器已经建好（日志不带标签），加成一个标签页。别的和 add(_:) 一样。
    func add(runtime: WebRuntime, adapter: ChatGPTAdapter) -> ChatTab? {
        add { ChatTab(id: $0, runtime: runtime, adapter: adapter) }
    }

    /// 写标签页 tab 的事：写进这组的诊断（和原来一样），行末带 tab 的标签（它的运行时带标签时，见 ChatTab.logTag）。
    private func log(_ tab: ChatTab, _ category: String, _ message: String) {
        TabLog(diagnostics: diagnostics, tab: tab.logTag)(category, message)
    }

    /// 写这组的事，不属于哪一个标签页（不新增标签页、先找回窗口）：不带标签。
    private func logGroup(_ category: String, _ message: String) {
        TabLog(diagnostics: diagnostics, tab: nil)(category, message)
    }

    /// 标签页离开这组时：从共用的网络状态上去掉，之后的网络变化不再送给它。close(_:) 和测试的 removeForTesting(_:) 调用。
    private func tabLeft(_ tab: ChatTab) {
        network.remove(tab.runtime)
    }

    // MARK: - 关闭标签页

    /// 关闭标签页 tab（3.7）。应用里经 closeSelectedTab() 由 ⌘W（3.10）和菜单里的“关闭标签页”（3.11）调用；
    /// 标签栏上的 × 经 closeTab(id:) 调用（4.5，可以是不显示的标签页）。
    ///
    /// - tab 不在这组里（关过了、不是这组的）：什么都不做（不隐藏窗口、不写日志），所以关两遍是安全的。
    /// - 只有一个标签页（它就是选中的）：不关、不释放，页面留着；和原来的 ⌘W 一样隐藏窗口（hideWindow("⌘W")，
    ///   窗口写的就是原来 ⌘W 的那一行“隐藏：⌘W”），不写别的日志，也不记入最近关闭（它没关）。
    /// - 多个标签页：先写一行“[tabs] 关闭（剩 N 个）”（带 tab 的标签，N 是关闭以后的个数；没有地址和标题），然后
    ///   - tab 不是选中的：收尾（close(_:)）。选中项、窗口都不变。
    ///   - tab 是选中的（窗口显示着它）：
    ///     1. 下一个选中谁问 TabList（list.selectionAfterClosing(_:)：右边的邻居，没有就左边），这时列表还不改。
    ///     2. 先取消 tab 的网页对话框（WebRuntime.cancelDialogs()，用户 11-20 的裁定：先取消旧页面的对话框请求，再处理邻居）：
    ///        排着的、放出来还没显示的、显示着的都按取消回答（提示框结束、确认框 false、文件选择收起并给 nil），各正好一次；
    ///        之后 tab 再来的对话框也马上按取消回答、不显示。这时 tab 还是选中的、还没关闭：放出来还没显示的那一个醒来时
    ///        tab 已经不是选中的，看到已经按取消处理，按取消回答，不会放回去排着。下一步换上的邻居排着的对话框在这之后才放出来，
    ///        所以 tab 的回答先于邻居的对话框显示（被继续的任务按先后在之后的几轮里跑）。取消的种类和个数仍写在第 5 步关闭那一行。
    ///     3. tab 记下的阅读位置都作废（dropReadingPositions(of:)）：下一步结束进行中的切模式时，它那次不会被留到“再显示”
    ///        （它不会再显示），也不碰它的网页。
    ///     4. 切换到下一个（select(_:)）：选中项先改成还在的那一页；窗口换上那一页，投上那一页自己的遮挡、提示和颜色
    ///        （tab 的启动画面或新标签页的遮挡不会留在窗口上；还在淡出的那层去掉），tab 的补排版作废（不调用它的 laidOut），
    ///        进行中的切模式结束，tab 的网页视图换下去、藏在窗口里。聚焦和记下的对话地址（lastConversationURL）跟着那一页，
    ///        邻居排着的对话框放出来，都由 select 做，这里不另外做。
    ///     5. 收尾（close(_:)）：这时 tab 已经不是选中的，和关不选中的一样，其中把它的网页视图从窗口里拿出来；
    ///        运行时关闭时对话框已经取消过，不再取消，关闭那一行照样写上第 2 步取消的种类和个数。
    ///   tab 不是选中的：对话框由收尾时运行时关闭（WebRuntime.close()）取消，顺序和以前一样（窗口不换，没有邻居要处理）。
    ///   两种都在收尾时记入最近关闭（close(_:) 第 7 步）：地址是 tab 这时的地址，位置是它这时在列表里的位置
    ///   （切换只改选中项，不改位置）。
    ///   为什么先切换再关：list 和 tabs 只在收尾时一起改一次，切换只改选中项，所以任何时候两者一一对应，选中项也总指着
    ///   tabs 里还在的那一页（selected 不会落空）；切换用的就是平常的 select，不另写一份显示别的页面的做法。
    ///   如果先让 TabList 关掉（它在一步里拿掉并改选中项），窗口那时还显示着 tab，select 又因为邻居已经是选中的而什么都不做。
    ///
    /// 留着（用户 11-24 定）：多个标签页时关掉的那一个先不释放，留 closedTabKeepTime 秒（park(_:)），这期间 ⇧⌘T 原样放回它
    /// （reopenClosedTab()）；到时间再收尾（releaseParkedTab(_:) → 和 close(_:) 一样的收尾）。最多留一个：先释放之前留着的那一个
    /// （它的记录留着），再处理这一个。临时聊天（TabList.mayKeep(url:)，按收尾时记录用的同一个地址）和 closedTabKeepTime 为 0 时
    /// 不留，照上面原来的做法马上收尾。留着的这一个：关显示着的时第 2 步换成 WebRuntime.park()（对话框按取消回答、弹窗关掉、
    /// 媒体停掉；放回后对话框又照常），第 5 步换成 park(_:)。
    func closeTab(_ tab: ChatTab) {
        guard holds(tab) else { return }
        guard tabs.count > 1 else {
            hideWindow("⌘W")
            return
        }
        log(tab, "tabs", "关闭（剩 \(tabs.count - 1) 个）")
        let keep = closedTabKeepTime > 0 && TabList.mayKeep(url: tab.url ?? tab.openedURL)
        releaseParkedTab("又关闭了一个标签页")
        if isSelected(tab) {
            guard let nextID = list.selectionAfterClosing(tab.id), let next = tabs.first(where: { $0.id == nextID }) else {
                preconditionFailure("多于一个标签页时关选中的，TabList 给出还在的下一个")
            }
            if keep { tab.runtime.park() } else { tab.runtime.cancelDialogs() }
            dropReadingPositions(of: tab)
            select(next, keepingOutgoingAudio: false)
        }
        if keep { park(tab) } else { close(tab) }
    }

    /// 关闭选中的标签页（⌘W，handleKey(_:_:)；菜单里的“关闭标签页”，TabMenus）：closeTab(_:) 按下这一刻选中的那个。
    func closeSelectedTab() {
        closeTab(selected)
    }

    /// 关闭标签页 tab 的收尾：之后它的任何事件、通知和计时都不再起作用，这组不再持有它（别处也不持有时，它连同运行时、
    /// 适配器、页面状态和网页视图一起释放）。入口是 closeTab(_:)；测试也直接调用。
    ///
    /// 前提：tab 不是选中的（窗口显示的不是它）。关选中的标签页由 closeTab(_:) 先切换到别的标签页，这里不选下一个、
    /// 不换网页视图、不投别的页面的状态。只有一个标签页时它就是选中的，所以也不能关（closeTab：⌘W 隐藏窗口，不释放）。
    /// tab 已经不在这组里（关过了，或者不是这组的）：什么都不做，所以关两遍是安全的。这里不写 [tabs] 那一行（closeTab 写）。
    ///
    /// 顺序：先进入关闭态，再收尾。
    /// 1. 运行时关闭（WebRuntime.close()）：不再自己发起加载、不再排重试，排着的重试取消，停止加载，回调断开，停掉地址、
    ///    页面底色、标题和加载中的观察、消息桥（之后迟到的标题不再改它记下的、不进标签栏），弹窗关掉；排着的网页对话框
    ///    不再显示、显示着的文件选择收起，都按取消回答网页（关显示着的标签页时 closeTab 在切换之前已经取消过，这里不再做）；之后迟到的导航事件、网页脚本的回调都不做事、不写日志。
    /// 2. 适配器关闭（ChatGPTAdapter.close()）：不再在网页里跑脚本、不再读媒体状态，进行中的脚本返回或超时以后不写日志、
    ///    不写诊断。
    /// 3. 页面状态关闭（ChatWindowController.pageClosed(_:)）：带这个页面的入口和它排着的兜底、颜色回调、遮挡的时限和上限
    ///    都不再起作用，也不能再显示。
    /// 4. 它的网页视图显示过、换下去后藏在窗口里的，从窗口里拿出来（ChatWindowController.removeHiddenWebView(_:)）：
    ///    窗口不再持有它。
    /// 5. 排着的聚焦任务取消（到点本来也因为它不是选中的而不做，这里让它马上结束、不再等）。
    /// 6. 它记下的阅读位置都作废（dropReadingPositions(of:)，不碰网页）。
    /// 7. 从列表（list）和 tabs 里一起拿掉，两者始终一一对应。拿掉时列表记入最近关闭（TabList.close(_:url:)）：
    ///    地址是 tab 在收尾开始那一刻的地址（tab.url，运行时最近一次报的；第 1 步停止加载之前取；它是 nil 时用打开它时
    ///    要它加载的 tab.openedURL：重新打开、⌘ 点击链接打开的标签页网页还没地址就关掉，记录也不丢），是普通对话地址
    ///    （NavigationPolicy.restorableConversationURL）才记，去掉查询参数，连同它这时的位置；新对话页、登录页、
    ///    还没有地址（也没有 openedURL）的、查询参数里带临时聊天参数的（不管路径）都不记。只在内存里，最多 10 条，不去重。这里不写地址（只有 closeTab 那一行，没有地址）。
    /// 8. 从共用的网络状态上去掉（tabLeft）。
    /// 9. 告诉诊断它关闭了（Diagnostics.tabClosed(_:)）：它关闭前写进诊断的（页面能力、媒体状态、证据、实验记录）留着，
    ///    报告里那一行写“已关闭的标签N”，诊断窗口里那一样也说已关闭的。
    ///
    /// 不取消的（没有取消的办法）：进行中的新对话、证据采集和媒体实验、每秒的媒体状态、页面变化后的媒体日志、正在等页面结果的聚焦。
    /// 它们正在等的那一步返回后在 holds 检查处停下（不加载、不聚焦、不写诊断和日志；只有证据采集和媒体实验写一行“没有做完”，
    /// 见 PageEvidence）；适配器已经关闭，剩下的步骤也不再碰网页。
    /// 在那一步返回之前它们还拿着这个标签页，所以释放要等那一步返回或超时（正式运行时由适配器的脚本时限兜底）。
    /// 补排版：只有显示着的标签页会补排版，tab 不选中，它显示时开始的那次在切换走时已经作废（窗口不再调用它的 laidOut），
    /// 迟到的排版完成和时限也不再做事（窗口按那一次的身份核对）。
    /// 之前留着的那一个先释放（closeTab(_:) 已经释放过；测试直接调用时也一样：每次关闭都结束之前的留着，TabList.close）。
    func close(_ tab: ChatTab) {
        guard holds(tab) else { return }
        precondition(!isSelected(tab), "关选中的标签页要先切换到别的标签页（closeTab(_:)）")
        releaseParkedTab("又关闭了一个标签页")
        if playingBehind === tab { playingBehind = nil }
        let address = tab.url ?? tab.openedURL
        tab.runtime.close()
        tab.adapter.close()
        windowController.pageClosed(tab.page)
        windowController.removeHiddenWebView(tab.runtime.webView)
        tab.focusTask?.cancel()
        tab.focusTask = nil
        dropReadingPositions(of: tab)
        let result = list.close(tab.id, url: address)
        precondition(result == .closed(selectionChanged: false), "不选中的标签页从列表里拿掉，选中项不变")
        tabs.removeAll { $0 === tab }
        tabLeft(tab)
        diagnostics.tabClosed(tab.logTag)
        refreshTabBar()
        onTabsChanged?()
    }

    // MARK: - 留着关闭的标签页

    /// 关闭的标签页 tab 先留着（closeTab(_:) 调用；前提：tab 在这组里、不是选中的、它能留着，之前留着的已经释放）：
    /// 和 close(_:) 一样先从这组拿掉，但不释放网页。
    /// 1. 运行时留着（WebRuntime.park()：弹窗关掉、对话框按取消回答、媒体停掉；之后新窗口不开、下载取消、对话框按取消回答）。
    ///    关显示着的时 closeTab 在切换之前已经做过，这里不再做。
    /// 2. 还在显示着的网页视图下面渲染的（⌘ 点击在后台打开的）藏起（ChatWindowController.stopRenderingBehind(_:)）。
    ///    网页视图留在窗口的容器里藏着（和切换走的一样，固定在离开时的大小、记着那时排好版的样子）：放回时照常显示，
    ///    窗口大小、缩放变过就补排版；释放时由 removeHiddenWebView(_:) 拿出来。藏着的拿不到点按和键盘焦点。
    /// 3. 排着的聚焦取消，记下的阅读位置作废（和 close(_:) 一样；网页自己的滚动位置不动，放回时还在）。
    /// 4. 从 list 和 tabs 里一起拿掉：列表照常记入最近关闭（同一个地址规则），并记作留着（TabList.close(_:url:keep:)）。
    /// 5. 记作留着（parked），写一行“[tabs] 留着…”（带它的标签，没有地址和标题），排下到时间释放（scheduleParkExpiry(_:)）。
    /// 不做的（释放时才做）：运行时、适配器、页面状态不关闭，不从网络状态上去掉，不告诉诊断它关闭了。
    /// 它的网页事件只改它自己的地址、标题、提交次数（urlChanged、titleChanged、mainFrameCommitted 认它），
    /// 别的（聚焦、Esc、对话地址、在新标签页打开链接）都因为它不在这组里、不是选中的而不做。
    private func park(_ tab: ChatTab) {
        precondition(holds(tab) && !isSelected(tab) && parked == nil, "只留这组里不选中的，并且之前留着的已经释放")
        let address = tab.url ?? tab.openedURL
        if playingBehind === tab { playingBehind = nil }
        tab.runtime.park()
        windowController.stopRenderingBehind(tab.runtime.webView)
        tab.focusTask?.cancel()
        tab.focusTask = nil
        dropReadingPositions(of: tab)
        let result = list.close(tab.id, url: address, keep: true)
        precondition(result == .closed(selectionChanged: false) && list.kept?.id == tab.id, "不选中的标签页拿掉并留着")
        tabs.removeAll { $0 === tab }
        parked = tab
        log(tab, "tabs", "留着（\(String(format: "%g", closedTabKeepTime)) 秒内 ⇧⌘T 原样放回）")
        scheduleParkExpiry(tab)
        refreshTabBar()
        onTabsChanged?()
    }

    /// closedTabKeepTime 秒后释放留着的 tab（releaseParkedTab(_:)）。到点时它已经放回、释放、换成别的留着：什么都不做。
    private func scheduleParkExpiry(_ tab: ChatTab) {
        parkExpiry?.cancel()
        let delay = closedTabKeepTime
        parkExpiry = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self, let tab, self.parked === tab else { return }
            self.releaseParkedTab("到时间（\(String(format: "%g", delay)) 秒）")
        }
    }

    /// 释放留着的那一个（到时间、又关闭了一个标签页、退出应用）：写一行“[tabs] 释放留着的标签页：reason”（带它的标签），
    /// 列表结束留着（TabList.dropKept()：它的记录留着，⇧⌘T 照记录重新加载），然后和 close(_:) 一样收尾（release(_:)），
    /// 最后告诉菜单（onTabsChanged：没有记录时“重新打开”这时变灰）。没有留着的：什么都不做。
    func releaseParkedTab(_ reason: String) {
        guard let tab = parked else { return }
        parked = nil
        parkExpiry?.cancel()
        parkExpiry = nil
        if list.kept?.id == tab.id { list.dropKept() }
        log(tab, "tabs", "释放留着的标签页：\(reason)")
        release(tab)
        onTabsChanged?()
    }

    /// 留着的 tab 的收尾：close(_:) 里释放的那几步，次序一样（拿掉、取消聚焦、阅读位置在留着时已经做过）：
    /// 运行时关闭 → 适配器关闭 → 页面状态关闭 → 网页视图从窗口里拿出来 → 从网络状态上去掉 → 告诉诊断它关闭了。
    private func release(_ tab: ChatTab) {
        tab.runtime.close()
        tab.adapter.close()
        windowController.pageClosed(tab.page)
        windowController.removeHiddenWebView(tab.runtime.webView)
        tabLeft(tab)
        diagnostics.tabClosed(tab.logTag)
    }

    /// tab 的网页事件还改不改它自己的状态（地址、标题、提交次数）：在这组里，或者是留着的那一个（放回时要是现在的）。
    private func tracksPage(of tab: ChatTab) -> Bool {
        holds(tab) || parked === tab
    }

    /// 这组的标签页加上留着的那一个和备用的新对话页：改设置时它们也跟着改，放回、用上时和别的标签页一样。
    private var tabsAndParked: [ChatTab] {
        tabs + [parked, spare].compactMap { $0 }
    }

    /// 关闭 tab 时它记下的阅读位置都作废：留着等再显示的那一次（pendingReadingRestore）拿掉；排版中记下的（readingHolds 里
    /// 它的那几条）标成已结束、留在原位（记下和放回按先后一一配对，不能拿掉一条），到时什么都不做。
    /// 都不碰网页（它要关闭了，网页随标签页一起释放）、不写日志。
    private func dropReadingPositions(of tab: ChatTab) {
        tab.pendingReadingRestore?.isSettled = true
        tab.pendingReadingRestore = nil
        for hold in readingHolds where hold.tab === tab {
            hold.isSettled = true
        }
    }

    /// 把标签页 tab 的网页运行时的回调接到窗口上。启动时 AppDelegate 在原来接这些的地方调用，add(_:) 也调用。
    /// 每个闭包都绑定这个 tab（weak：闭包挂在 tab 的运行时上，强引用会成环），事件按它处理。
    /// page 和 webView 是 tab 的常量（let），接线时取和回调时取是同一个对象；闭包持有它们不成环（它们不持有运行时）。
    func wire(_ tab: ChatTab) {
        let page = tab.page, webView = tab.runtime.webView
        tab.runtime.onURLChange = { [weak self, weak tab] url in
            guard let self, let tab else { return }
            self.urlChanged(url, for: tab)
        }
        // 隐藏窗口是窗口的事：只有选中的标签页的 Esc 才隐藏。
        tab.runtime.onEscapeRequest = { [weak self, weak tab] in
            guard let self, let tab, self.isSelected(tab) else { return }
            self.hideWindow("网页 Esc")
        }
        // 页面加载完成时结束启动画面；若窗口在前台，再尝试聚焦一次（唤醒时页面可能尚未就绪）。
        // 结束启动画面和加载完成都带着这个标签页的页面交给窗口：遮挡（启动画面）是这个页面自己的，不显示时也照常结束；
        // 窗口只在它显示着时动（规则在 ChatWindowController 里）。
        // 聚焦只给选中的标签页。
        tab.runtime.onMainFrameLoaded = { [weak self, weak tab] in
            guard let self else { return }
            // 等对话内容的遮挡这时不撤（外壳出来了，见 ChatWindowController.pageDidLoad(_:)），别的照原来撤。
            self.windowController.pageDidLoad(page)
            // 网页第一次加载完成才恢复跟随页面底色；加载失败、启动画面到时限都不恢复，等之后哪次加载完成。
            // 报的颜色是这个标签页的网页视图此刻报的（不显示的标签页只记在它的页面状态里）。
            self.windowController.pageDidFinishLoading(page, reportedColor: webView.underPageBackgroundColor)
            if let tab, self.isSelected(tab), self.windowIsKey() { self.focusInputSoon(for: tab) }
            // 新加载的页面没按别的宽度排过。
            tab?.warmedWidths = []
            tab?.loadedPages += 1
            // 在后台打开、还在下面渲染的：再渲染一会儿就藏起（见 openLink(_:from:_:) 第 2 步）。
            if let tab, tab.awaitsBackgroundHide, self.windowController.isRenderingBehind(webView) {
                self.stopRenderingBehind(tab, after: self.backgroundRenderSettle, "加载完成后 \(String(format: "%g", self.backgroundRenderSettle)) 秒")
            } else if let tab, self.holds(tab) || self.spare === tab, !self.isSelected(tab) {
                // 已经藏起的（到时限藏起以后才加载完成）：藏起时那一轮后台排版因为它没加载完成跳过了它，这时再来一轮。
                self.relayoutHiddenTabsSoon()
            }
            // 这组里的页面加载完成、还没有备用的新对话页：过一会儿建一个（见“备用的新对话页”）。
            if let tab, self.holds(tab) { self.spareMayBeNeeded() }
            // 放回的标签页在后台加载：等的是这一页就开始下一个。
            if let tab, self.holds(tab) { self.preloadTabLoaded(tab) }
        }
        // 加载失败时结束启动画面。WebKit 不显示错误页：首次加载失败时窗口里没有页面，
        // 由 WebRuntime 自动重试（退避、限次、断网不发请求），窗口盖“无法连接”提示，⌘R 和提示里的按钮显式加载失败的地址
        // （2026-11-11 开机白屏）。
        tab.runtime.onLoadFailed = { [weak self] in self?.windowController.endLaunchScreen("加载失败", for: page) }
        tab.runtime.onLoadProblemChange = { [weak self] status in self?.windowController.showLoadProblem(status, for: page) }
        // 提交时先告诉窗口：到时限后还在的启动画面和留着的提示要等加载完成（或提交后 1 秒）再撤。
        // 再记下这一页提交过：网页里换了一份文档，之前记下的阅读位置都不再属于它（mainFrameCommitted(_:)）。
        tab.runtime.onMainFrameCommitted = { [weak self, weak tab] in
            guard let self else { return }
            self.windowController.pageDidCommit(page)
            if let tab { self.mainFrameCommitted(tab) }
        }
        // 网页视图报的页面底色（显示着、藏着都报）带着这个标签页的页面交给窗口：只用来让它新标签页的遮挡在页面开始显示时
        // 就撤（规则在 ChatWindowController.pageDidReportColor(_:_:)；不显示时也照这条规则结束）。
        // 颜色跟不跟、采用不采用不经这里：仍是窗口自己观察显示着的网页视图。
        tab.runtime.onPageColorChange = { [weak self] color in
            self?.windowController.pageDidReportColor(page, color)
        }
        // 网页标题和加载中（显示着的、藏着的都报）：记在这个标签页上，标签栏模型跟着改（titleChanged）。不写日志。
        tab.runtime.onTitleChange = { [weak self, weak tab] title, isLoading in
            guard let self, let tab else { return }
            self.titleChanged(title, isLoading: isLoading, for: tab)
        }
        // 网页的对话框（提示框、确认框、文件选择）和新窗口按“它是不是选中的标签页”：是就和原来一样马上显示、照常开；
        // 不是就把对话框排在它自己身上，等它被选中再显示（select(_:) 最后放出来），新窗口不开（规则在 WebRuntime 的
        // WKUIDelegate 那一段）。这一组或 tab 已经释放：当作不是选中的（排着，关闭时按取消处理）。
        tab.runtime.isSelectedTab = { [weak self, weak tab] in
            guard let self, let tab else { return false }
            return self.isSelected(tab)
        }
        // ⌘ 点击、⇧⌘ 点击聊天链接（3.12）：来源就是这个标签页，打不打开、放在哪由 openLink(_:from:_:) 定。
        // 这一组或 tab 已经释放：什么都不做（运行时那边导航照样取消）。
        tab.runtime.onOpenLinkInTab = { [weak self, weak tab] url, opening in
            guard let self, let tab else { return }
            self.openLink(url, from: tab, opening)
        }
        // 地址、能否后退前进变了：顶部返回箭头只跟着选中的标签页；不显示的标签页的不动它（换上来时 select(_:) 再报）。
        tab.runtime.onHistoryChange = { [weak self, weak tab] in
            guard let self, let tab, self.isSelected(tab) else { return }
            self.backButtonMayHaveChanged()
        }
    }

    /// ⌘R 和提示里的“重新加载”（窗口的按钮）：按下这一刻选中的标签页重新加载。提示显示的是窗口显示着的页面的状态，
    /// 那就是选中的标签页。
    func reloadSelectedTab() {
        selected.runtime.reload()
    }

    /// 标签页 tab 的地址变了。路径、适配器、“页面变化”日志和 0.8 秒后的媒体日志都是这个标签页的，不管选没选中
    /// （两行日志都带它的标签）；记下可恢复的对话地址跟着选中的标签页，只有它是选中的才记。
    /// tab 已经不在这组里（关闭或拿掉了）就什么都不做：不改它的路径和适配器代号，不写日志。
    /// 关闭时运行时已经断开这个回调（WebRuntime.close()），这里是这组自己的规则，拿掉而没关闭的（removeForTesting）也一样。
    /// 路径变了：这一页还没放回的阅读位置按连续性规则再看一遍（readingPageChanged(_:)，选没选中都一样）。
    private func urlChanged(_ url: URL?, for tab: ChatTab) {
        guard tracksPage(of: tab) else { return }
        let wasNewChat = NavigationPolicy.isNewChatPage(tab.url)
        // 换了对话：收着的输入框放出来（短对话没得滚，否则一直收着）。
        if url != tab.url { tab.adapter.revealBars() }
        tab.url = url
        // 放回的标签页加载中去了新对话页或别的对话：记下的标题不再是这一页的。
        if tab.restoredTitle != nil, NavigationPolicy.isNewChatPage(url)
            || NavigationPolicy.conversationID(url).map({ $0 != NavigationPolicy.conversationID(tab.openedURL) }) == true {
            tab.restoredTitle = nil
        }
        // 标签上的标题（TabBarRules.displayTitle）：进新对话页时记下那时的网页标题（ChatGPT 不改它），之后还等于它就显示“新聊天”。
        if NavigationPolicy.isNewChatPage(url) {
            if !wasNewChat { tab.titleOnNewChat = tab.title }
        } else if NavigationPolicy.conversationID(url) == nil {
            tab.titleOnNewChat = nil
        }
        refreshTabBar()
        // 等对话内容时网页离开了要打开的那段对话（跳到登录页、对话没了回到首页）：遮挡马上撤，不等时限。
        if let url, tab.page.isCovered, tab.page.coverAwaitsContent,
           NavigationPolicy.conversationID(url) != NavigationPolicy.conversationID(tab.openedURL) {
            windowController.pageLeftConversation(tab.page)
        }
        if isSelected(tab), let restorable = NavigationPolicy.restorableConversationURL(url) {
            saveLastConversation(restorable)
        }
        // 仅路径变化视为切换页面（忽略 query 变化）
        let path = url.map { "\($0.host ?? "")\($0.path)" }
        guard path != tab.lastPath else { return }
        let previous = tab.lastPath
        tab.lastPath = path
        tab.adapter.invalidate()
        log(tab, "nav", "页面变化 \(Redactor.describe(url))")
        readingPageChanged(tab)
        // 记录导航时网页媒体状态，用于验证“切换对话后官方朗读是否停止”（不主动干预）。
        // 读的是这个标签页的适配器；到点时它已经释放或不在这组标签页里就不读，读完时它已经不在这组里（读的时候关闭了）就不记。
        if previous != nil {
            Task { [weak self, weak tab] in
                try? await Task.sleep(for: .milliseconds(800))
                guard let self, let tab, self.holds(tab) else { return }
                let state = await self.mediaState(tab.adapter)
                guard self.holds(tab) else { return }
                self.log(tab, "media", "页面变化后 0.8s WebKit 媒体状态=\(state)")
            }
        }
    }

    /// 标签页 tab 的网页标题或加载中变了：记在 tab 上（ChatTab.title、isLoading），标签栏模型跟着改（refreshTabBar()）。
    /// 选没选中都一样。tab 已经不在这组里（关闭、拿掉）：什么都不做（关闭时运行时已经断开这个回调；这是这组自己的规则，
    /// 和 urlChanged 一样）。
    /// 标题是对话内容（计划：只显示在标签栏上）：这里不写日志、不写诊断，也不给窗口当标题（窗口标题一直是 “Classic Companion”）。
    private func titleChanged(_ title: String?, isLoading: Bool, for tab: ChatTab) {
        guard tracksPage(of: tab) else { return }
        if title != tab.titleOnNewChat { tab.titleOnNewChat = nil }
        tab.title = title
        tab.isLoading = isLoading
        if pageTitle(of: tab) != nil { tab.restoredTitle = nil }
        refreshTabBar()
    }

    /// 标签栏模型照这一刻的这组重算（4.2）：从左到右每一页的标识、显示的标题（TabBarRules.displayTitle，nil 是“新聊天”）、
    /// 是不是选中的；要不要显示、＋ 的样子（TabBarRules.newTabButton(in:)，看启动画面、上限）。
    /// 每次改 list 以后马上调用（init、adopt、close、select、removeForTesting），在 onTabsChanged 之前；标题、加载中变了也调用。
    /// ＋ 不看模态框：应用级的模态框开着时窗口本来收不到点按，它开始、结束也不通知这里，算进来会在它结束以后还留着点不了的样子。
    /// 启动画面结束也不通知这里：它只在启动时有、只有一个标签页时有（它还在时不能新增），标签栏那时不显示，
    /// 下一次新增（这里会重算）时已经结束。点 ＋ 的那一刻要按当时的情形再看一次 TabMenuRules（4.5）。
    private func refreshTabBar() {
        let state = TabMenuRules.State(scope: .chatWindow, launchScreenUp: isLaunchScreenUp, atLimit: list.isFull,
                                       tabCount: tabs.count)
        let items = tabs.map { tab in
            TabBarModel.Item(id: tab.id, title: pageTitle(of: tab) ?? tab.restoredTitle, isSelected: tab.id == list.selected)
        }
        tabBar.update(items: items, newTabButton: TabBarRules.newTabButton(in: state))
    }

    /// 网页给出的、标签上能显示的标题（TabBarRules.displayTitle）；nil：还没有（加载中、新对话页、只有网站名）。
    private func pageTitle(of tab: ChatTab) -> String? {
        TabBarRules.displayTitle(pageTitle: tab.title, isLoading: tab.isLoading, onNewChatPage: NavigationPolicy.isNewChatPage(tab.url),
                                 staleTitle: tab.titleOnNewChat)
    }

    /// 聚焦选中的标签页的输入框：窗口级的请求，选中的标签页在调用这一刻读。
    func focusInputSoon() {
        focusInputSoon(for: selected)
    }

    /// 80ms 后聚焦 tab 的输入框。先取消 tab 排着的那次。
    /// 到点时只有 tab 还是选中的、并且这还是最新的一次聚焦请求（代号没变）才聚焦；tab 已经释放也不做。
    /// 请求时 tab 就不是选中的（例如新对话等页面结果时切换了标签页）：不算一次请求，什么都不做——不然它会把代号加一，
    /// 取消切换时给换上来的那一页排下的聚焦，结果哪一页都不聚焦。
    /// 聚焦的结果记进诊断；等页面结果时 tab 关闭了（不在这组里）就不记。
    func focusInputSoon(for tab: ChatTab) {
        guard isSelected(tab) else { return }
        tab.focusTask?.cancel()
        focusGeneration += 1
        let generation = focusGeneration
        tab.focusTask = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, let tab, !Task.isCancelled, self.isSelected(tab), self.focusGeneration == generation else { return }
            let result = await self.focusInput(tab.adapter)
            guard self.holds(tab) else { return }
            self.diagnostics.recordInputFocus(result)
        }
    }

    // MARK: - 切换标签页

    /// 切换到标签页 tab：它成为选中的、窗口显示它。tab 已经是选中的、不在这组里（没加进来、关闭了、拿掉了）：什么都不做。
    /// 新增、重新打开标签页（newTab()、reopenClosedTab()）和 ⇧⌘ 点击在前台打开（openLink(_:from:_:)）经这里换上新的那一页；
    /// 关闭显示着的标签页（closeTab(_:)）先经这里换上邻居；切换的键（⌃Tab ⌃⇧Tab ⇧⌘] ⇧⌘[ ⌘1–⌘9，handleKey(_:_:)）
    /// 和窗口菜单（selectNextTab()、selectPreviousTab()）直接经这里换。
    ///
    /// 顺序：
    /// 1. 先改选中项（list）。窗口在下一步结束进行中的切模式时说“排版结束”，那时选中的已经是 tab：
    ///    换下去的那一页排版前记下的阅读位置留在它自己身上（D2），不放回到正要藏起的那一页。
    /// 2. 写一行“选中”（带 tab 的标签，没有地址和标题）：之后窗口不带标签的行就能对上是哪一页。
    /// 3. 窗口显示 tab 的页面和网页视图，并投上它的状态（ChatWindowController.display(_:webView:beforeCatchUp:laidOut:)：
    ///    遮挡、提示、颜色；换下去的网页视图藏起、固定在离开时的大小；淡出层去掉；键盘焦点交给 tab 的网页视图）。
    ///    tab 的网页视图离开时排好版的大小或缩放和现在不同时，窗口先盖住它补排版：在它变大小之前记下它的阅读位置
    ///    （holdBeforeCatchUp(_:)），补排版结束时再告诉这里（laidOut）。
    ///    tab 按现在的窗口大小排好版时（不用补排版就在窗口显示它的最后一步，要补就在补排版结束时；每次显示正好一次）：
    ///    它留着的阅读位置这时放回或丢弃（tabShownAndLaidOut(_:)）。补排版还没结束就又切换走了：这一次不算，留着的继续留着，
    ///    等它下一次显示并排好版。
    /// 4. 聚焦（D5，和唤醒一样）：之前排着的聚焦都作废（代号加一：A → B → A 时 A 换走前排下的那次也不再聚焦）；
    ///    窗口是 key 窗口才给 tab 排一次（focusInputSoon(for:)，80ms 后）。
    /// 5. 可恢复的对话地址跟着选中的：tab 现在的地址是可以恢复的对话就记下；不是就不改（还留着之前记下的）。
    ///    顶部返回箭头照 tab 报一次（onBackButtonChange）：后退、前进的目标和菜单项从这一刻起就是 tab。
    /// 6. tab 不显示时排着的网页对话框（提示框、确认框、文件选择）放出来（WebRuntime.showHeldDialogs()）：
    ///    在这一轮之后（select 和调用它的 closeTab、newTab 先做完）按到达的先后一次显示一个，每一个显示之前再看 tab 还是不是
    ///    选中的、关没关闭（又切换走了就接着排着，等下一次选中）。
    ///    不等补排版（laidOut），也不等第一次加载的遮挡：排着的提示框、确认框让 tab 的网页停着等回答，补排版要在网页里跑的
    ///    排版脚本、第一次加载都要等回答以后才走得动，等它们只会等到时限（补排版 1.5 秒，遮挡 10／30 秒）；
    ///    选中的标签页自己的对话框在遮挡、补排版时也是马上显示的（原来就这样）。
    /// 不改的：tab 和换下去的那一页自己的状态（页面加载状态、路径、媒体状态、排着的任务）；进行中的、开始时绑定了某一页的操作
    /// （新对话、读媒体状态、证据采集、媒体实验）照样只对它们那一页做；换下去的那一页之后的事件只改它自己的状态。
    /// 换下去的那一页正显示着的对话框（文件选择不是模态的，换的时候可能还开着）不收起，回答照样给它；它之后的对话框排着。
    ///
    /// 换下去的那一页这时还在播放声音（它上次读到的媒体状态是 "playing"，见 mediaTick()）：它的网页视图不藏起，留在下面渲染，
    /// 停了再藏起（keepPlayingBehind(_:)）。keepingOutgoingAudio 为 false（关闭显示着的标签页时 closeTab(_:) 交）时不留。
    func select(_ tab: ChatTab, keepingOutgoingAudio: Bool = true) {
        guard holds(tab), !isSelected(tab) else { return }
        let outgoing = selected
        _ = list.select(tab.id)
        // 显示过了：第一次加载时排着的藏起到点不再动它。
        tab.awaitsBackgroundHide = false
        refreshTabBar()
        log(tab, "tabs", "选中")
        if playingBehind === tab { playingBehind = nil }
        // 换上来的页面滚动收着的输入框放出来。
        tab.adapter.revealBars()
        // 重启后放回、还没加载的：现在加载，和 ⇧⌘ 点击链接打开的一样先盖着等对话内容。
        if let url = tab.deferredURL {
            tab.deferredURL = nil
            windowController.beginNewTabCover(for: tab.page, awaitingContent: awaitsConversation(tab, url))
            tab.runtime.load(url)
            log(tab, "tabs", "放回的标签页第一次显示：开始加载")
        }
        windowController.display(tab.page, webView: tab.runtime.webView,
                                 beforeCatchUp: { holdBeforeCatchUp(tab) },
                                 laidOut: { [weak self, weak tab] in
                                     guard let self, let tab else { return }
                                     self.tabShownAndLaidOut(tab)
                                 })
        if keepingOutgoingAudio, outgoing.mediaState == "playing" { keepPlayingBehind(outgoing) }
        focusGeneration += 1
        if windowIsKey() { focusInputSoon(for: tab) }
        if let restorable = NavigationPolicy.restorableConversationURL(tab.url) { saveLastConversation(restorable) }
        backButtonMayHaveChanged()
        tab.runtime.showHeldDialogs()
        watchConversation(tab)
    }

    // MARK: - 等对话内容

    /// 带对话地址打开（⇧⌘T、⌘ 点击和 ⇧⌘ 点击对话链接）、网页增强开着：它的遮挡等对话内容
    /// （ChatWindowController.beginNewTabCover(for:awaitingContent:)）。网页增强关着时看不了网页，照原来的规则。
    private func awaitsConversation(_ tab: ChatTab, _ url: URL?) -> Bool {
        tab.adapter.isEnabled && NavigationPolicy.conversationID(url) != nil
    }

    /// 看 tab 的网页里排没排出对话内容（conversationShown），排出来了就告诉窗口（ChatWindowController.conversationDidShow(_:)，
    /// 遮挡撤掉）。只在它的遮挡还在等对话内容时看；每 conversationCheckInterval 看一次，提交以后才看（之前网页里还是空的）。
    /// 只在它显示着、或在显示着的网页视图下面渲染（⌘ 点击在后台打开）时看：藏着的网页视图 WebKit 不让 ChatGPT 排内容，
    /// 看也没用；它再显示时 select(_:) 再开始看。已经在看就不再开一个。
    /// 不写日志（结束的那一行由窗口写）；不碰网页内容，只问有没有。
    private func watchConversation(_ tab: ChatTab) {
        guard tab.conversationWatch == nil, tab.page.isCovered, tab.page.coverAwaitsContent else { return }
        let interval = conversationCheckInterval
        tab.conversationWatch = Task { [weak self, weak tab] in
            while true {
                try? await Task.sleep(for: .milliseconds(Int(interval * 1000)))
                guard let self, let tab else { break }
                guard self.holds(tab), tab.page.isCovered, tab.page.coverAwaitsContent,
                      self.isSelected(tab) || self.windowController.isRenderingBehind(tab.runtime.webView) else { break }
                guard tab.page.hasCommittedPage else { continue }
                let shown = await self.conversationShown(tab)
                guard self.holds(tab), tab.page.isCovered, tab.page.coverAwaitsContent else { break }
                if shown {
                    self.windowController.conversationDidShow(tab.page)
                    break
                }
            }
            tab?.conversationWatch = nil
        }
    }

    /// 换上来的 tab 要补排版：窗口在它的网页视图还藏着、还是离开时的大小时调用（排版变化之前）。
    /// tab 没有留着的阅读位置：这时记下一次，留在它上面（pendingReadingRestore），补排版结束、它排好版时和别的留着的一样
    /// 放回（tabShownAndLaidOut(_:)，照连续性规则）；补排版没结束就又切换走了，也和别的留着的一样继续留着。
    /// 已经留着一次（离开前切模式记下、离开时还没放回的；或者上一次补排版没结束就切换走了）：不再记——
    /// 留着的那次是它离开后第一次排版变化之前的位置（计划 4.2），后来的那次只会是已经变过的位置。
    /// 不写日志（平常的记下也不写）；放回时写“又显示并排好版”那一行。
    private func holdBeforeCatchUp(_ tab: ChatTab) {
        guard tab.pendingReadingRestore == nil else { return }
        tab.pendingReadingRestore = ReadingHold(tab: tab, token: holdReadingPosition(tab.runtime))
    }

    // MARK: - 新增标签页

    /// 新增标签页：加一个新对话的标签页，放在最右，切换过去。返回加进来的那一个；不新增时返回 nil。
    /// 应用里由 ⌘T（3.10，handleKey(_:_:)）、菜单（3.11，TabMenus：文件菜单、菜单栏图标的菜单）、标签栏的 ＋（newTabFromBar()）
    /// 和新对话（newChat()：只在启动画面不在、没到上限时调用，所以从那里来的不会走下面“不新增”的两条）调用。
    ///
    /// 不新增（列表、选中项都不变，不建网页；写一行“[tabs] 不新增标签页：…”，不带标签）：
    /// - 启动画面还在（isLaunchScreenUp，计划 4.3）：别的什么都不做（不找回窗口）。新标签页的遮挡不算，还盖着也能再新增。
    /// - 已到上限（list.isFull，上限由 TabList 定）：写那一行；窗口没显示（菜单栏图标的菜单，D9）就再写一行、先找回窗口；
    ///   菜单栏图标的菜单（bringingWindowForward）窗口显示着也再写一行、先把窗口带到前面（好让人看见提示）；
    ///   然后请窗口显示“最多打开 N 个标签页”的提示（showHint(.limit)，N 是 list.capacity；不出声，3 秒后自己收起，
    ///   见 TabHintPresenter）。按键和菜单都经这里，提示一样。
    /// 两样都有时按启动画面算（不提示）。
    ///
    /// bringingWindowForward：菜单栏图标的菜单的“新建标签页”（TabMenus.statusNewTab(_:)）交 true（第 3 阶段之后用户定）：
    /// 点它的时候窗口可能藏在别的窗口、别的应用后面，新的标签页（或到上限的提示）要让人看见。别的入口（⌘T、文件菜单）
    /// 是在窗口里、或者应用在前面时按的，交 false，照原来只在窗口没显示时找回。找回都经 revealWindow
    /// （windowController.reveal()：没显示、最小化的显示出来；显示着、但不在前面或应用不在前面的激活、放到前面；已经在前面的不动）。
    ///
    /// 顺序：
    /// 1. 窗口没显示（隐藏、最小化，windowIsVisible）：写一行，先找回窗口（revealWindow，D9），窗口照常显示这时选中的那一页
    ///    （窗口显示后的聚焦、提前重试也照常给它），再往下做。窗口显示着就不找回；bringingWindowForward 时显示着也写一行、
    ///    先把窗口带到前面（同一个 revealWindow）。
    /// 2. 加一个标签页（add(_:)，建法是 makeTab：和启动时的那个一样，建的时候就照现在的设置；接好线、登记到网络状态），
    ///    放在最右，不选中，窗口不变。写一行“新增”（带它的标签，有现在的个数，没有地址）。
    /// 3. 它的页面开始新标签页的遮挡（ChatWindowController.beginNewTabCover(for:)）。这时它不显示：只改它自己的状态
    ///    （盖着、样子、计时、启动保护），窗口一点不变、不写窗口的行。
    /// 4. 它开始加载新对话页（WebRuntime.newChat()，和“新对话”整页加载的是同一个地址）。在遮挡之后：第一次加载从一开始
    ///    就有遮挡盖着，加载的结果（提交、完成、失败）都能结束它，和启动时先盖启动画面、再加载一样。它不选中也照常加载：
    ///    是它自己的页面。
    /// 5. 切换过去（select(_:)）。遮挡这时已经属于它：窗口在换上它的网页视图的同一步里投上它的遮挡（display 里），
    ///    没有它的空白网页显示着、遮挡还没盖上的时候；也不会像给显示着的页面开始遮挡那样动窗口的启动保护、写窗口的
    ///    “启动保护”那一行。它从没在窗口里显示过，不补排版（第一次加载有自己的遮挡）。
    ///    聚焦（窗口是 key 窗口才聚焦它，之前排着的作废）、记下可恢复的对话地址、阅读位置都由 select 照常做，这里不另外做。
    /// 6. 第一次有多个标签页的提示（offerSeveralTabsTip()）。
    /// 这条路和重新打开（reopenClosedTab()）共用（open(_:place:line:)），只有放在哪、加载什么、日志的说法不同。
    ///
    /// 备用的新对话页（keepsSpare，见“备用的新对话页”那一段）：第 2 步有能用的备用页就把它放进来（adoptSpare(_:)），
    /// 不建新的、不再加载（第 4 步不做）；它还没加载完成时照第 3 步遮挡。之后过 spareDelayAfterUse 秒再备一个，
    /// 并在新的那一页显示出来时写一行用没用上备用页、从按下到显示多久（reportShown(_:since:_:)）。
    @discardableResult
    func newTab(bringingWindowForward: Bool = false) -> ChatTab? {
        let requested = clock()
        var how = ""
        let tab = open("新增", bringingWindowForward: bringingWindowForward, place: { make in
            let (ready, note) = takeSpare()
            how = note
            if let ready { return .spare(adoptSpare(ready)) }
            return add(make).map { .fresh($0, url: nil) }
        }) { _ in "新增（现在 \(tabs.count) 个）" }
        if let tab, keepsSpare {
            reportShown(tab, since: requested, how)
            scheduleSpare(after: spareDelayAfterUse)
        }
        return tab
    }

    /// open(_:place:line:) 放进来的是哪种：新建的（要遮挡、加载 url；nil 是新对话页），还是原样放回的留着的那一个（不遮挡、不加载）。
    private enum Placed {
        case fresh(ChatTab, url: URL?)
        case kept(ChatTab)
        /// 备用的新对话页放进来的：已经在加载或加载好了，不再加载；还没加载完成时照新建的遮挡。
        case spare(ChatTab)
    }

    /// 新增（newTab()）和重新打开（reopenClosedTab()）共用的一条路，规则写在 newTab() 上：
    /// 不打开（启动画面还在 → 写一行；已到上限 → 写一行、窗口没显示就先找回、到上限的提示）→ 窗口没显示就先找回 →
    /// 放进来（place）→ 写一行（line）→
    /// 它的页面开始新标签页的遮挡 → 加载（place 给的地址；nil 是新对话页，WebRuntime.newChat()）→ 切换过去（select(_:)）→
    /// 第一次有多个标签页的提示（offerSeveralTabsTip()）。
    /// 返回放进来的那一个；不打开时返回 nil。
    /// - verb：日志里怎么说这件事（“新增”“重新打开”），不打开和先找回窗口的那几行用它。
    /// - bringingWindowForward：窗口显示着也先把它带到前面（见 newTab(bringingWindowForward:)）。
    /// - place：用 makeTab 建一个标签页放进这组（list 和 tabs 一起改、不选中、接好线、登记到网络状态），返回它和要加载的地址；
    ///   或者把留着的那一个原样放回（.kept：之后不遮挡、不加载，直接切换过去）。
    ///   前面看过没到上限，所以总能放进来；放不进来是用错了（断言）。
    /// - line：放进来以后写的那一行（带它的标签，没有地址）。
    private func open(_ verb: String, bringingWindowForward: Bool = false,
                      place: ((TabID) -> ChatTab) -> Placed?,
                      line: (ChatTab) -> String) -> ChatTab? {
        guard let makeTab, let revealWindow else { preconditionFailure("\(verb)标签页要有建法和找回窗口（AppDelegate 交进来）") }
        guard !isLaunchScreenUp else {
            logGroup("tabs", "不\(verb)标签页：启动画面还在")
            return nil
        }
        guard !list.isFull else {
            logGroup("tabs", "不\(verb)标签页：已到上限（\(list.capacity) 个）")
            if !windowIsVisible() {
                logGroup("tabs", "窗口没有显示，先找回窗口再提示")
                revealWindow()
            } else if bringingWindowForward {
                logGroup("tabs", "先把窗口带到前面再提示")
                revealWindow()
            }
            showHint(.limit(capacity: list.capacity), nil)
            return nil
        }
        if !windowIsVisible() {
            logGroup("tabs", "\(verb)标签页：窗口没有显示，先找回窗口")
            revealWindow()
        } else if bringingWindowForward {
            logGroup("tabs", "\(verb)标签页：先把窗口带到前面")
            revealWindow()
        }
        guard let placed = place(makeTab) else { preconditionFailure("上面看过没到上限，找回窗口不加标签页、不动记录") }
        let tab: ChatTab
        switch placed {
        case .kept(let kept):
            // 原样放回：不遮挡、不加载，直接切换过去。
            tab = kept
            log(tab, "tabs", line(tab))
        case .spare(let ready):
            // 备用页：不再加载。第一次加载还没完成就和新建的一样遮挡（加载的结果照常结束它）；加载完成的不遮挡，
            // 切换时先在下面画好再换上来（它藏在窗口的容器里，ChatWindowController.display 第 4 步）。
            tab = ready
            log(tab, "tabs", line(tab))
            if !tab.page.hasFinishedFirstLoad { windowController.beginNewTabCover(for: tab.page) }
        case .fresh(let fresh, let url):
            tab = fresh
            log(tab, "tabs", line(tab))
            windowController.beginNewTabCover(for: tab.page, awaitingContent: awaitsConversation(tab, url))
            if let url {
                tab.openedURL = url
                tab.runtime.load(url)
            } else {
                tab.runtime.newChat()
            }
        }
        select(tab)
        offerSeveralTabsTip()
        return tab
    }

    /// 第一次有多个标签页时的提示（3.11）：现在多于一个标签页、还没记下显示过（tipRecord），就请窗口显示它（showHint）。
    /// 窗口真正显示过它（TabHintPresenter 的规则：窗口在屏幕上连续 0.5 秒，或用户点了它的关闭按钮）才记下；
    /// 显示不出来（窗口没显示、被挡住、还没显示过就被到上限的提示换掉）不记，下次新增、重新打开、⌘ 点击链接打开时再显示。
    /// 新增、重新打开经 open 调用，⌘ 点击链接打开经 openLink 调用（3.12）；以后别的让标签页多起来的入口（标签栏）也要调用它。
    func offerSeveralTabsTip() {
        guard tabs.count > 1, !tipRecord.severalTabsTipShown else { return }
        showHint(.severalTabs) { [weak self] in self?.tipRecord.severalTabsTipShown = true }
    }

    // MARK: - 备用的新对话页
    //
    // 用户 11-25：新增标签页（⌘T、⌘N 新对话、标签栏的 ＋、菜单）要等 ChatGPT 加载，不是马上出来。所以预先备好一个：
    // - 什么：一个建好、在加载（或加载好）新对话页的标签页（spare），建法和别的标签页一样（makeTab：同一份设置、同一个网站数据，
    //   登录状态一样），加载的是新对话用的同一个地址（WebRuntime.newChat()）。标识预先从列表领（TabList.reserveID()），
    //   日志从第一行起带它的标签，但放进来之前都不写（Diagnostics.quiet）。
    // - 放进来之前它不在这组里：不在 tabs 和 list.tabs 里、不在标签栏上、不算上限、不能留着和重新打开；地址、标题、提交只改它
    //   自己的（urlChanged、titleChanged、mainFrameCommitted 看 tracksPage，它不算），不读媒体状态、不聚焦、不记阅读位置、
    //   不看对话内容、不登记网络状态；它不是选中的，所以网页的对话框排着、弹窗不开、外部链接不交给浏览器。
    //   它照样接好线（wire(_:)）：页面加载状态只改它自己的（窗口只在页面显示着时动），用上时就是对的。改设置时它也改（tabsAndParked）。
    // - 放在哪：和 ⌘ 点击在后台打开的一样放进窗口的容器、在显示着的网页视图下面渲染（ChatWindowController.addBackgroundWebView(_:)），
    //   加载完成后 backgroundRenderSettle 秒、或建好后 backgroundRenderLimit 秒藏起（stopRenderingBehind(_:after:_:)）。
    // - 什么时候建：这组里有页面第一次加载完成、还没有备用页也没排着的，过 spareDelayAfterLaunch 秒（启动时不和第一页抢）；
    //   用掉一个（新增标签页）后过 spareDelayAfterUse 秒。启动画面还在时不建（等它加载完成再说）。只有 keepsSpare 开着才建。
    // - 新增标签页时（newTab()）：takeSpare() 看它能不能用（NewTabSpare.staleness：建了超过 spareMaxAge、地址不是新对话页——
    //   跳到登录页、加载失败），不能用就丢弃、照原来新建；能用就放进来（adoptSpare(_:)），还在加载也用（总比从头加载快）。
    //   网页内容进程终止时马上丢弃（不等用到）；建了 spareMaxAge 秒还没用就丢弃、另建一个。
    // - 没有备用页（keepsSpare 关着、还没建好、刚用掉、刚丢弃）：和原来完全一样。
    // - 只有新增标签页用它；重新打开（⇧⌘T）、⌘ 点击链接照原来。
    // 内存紧张时丢掉它：应用里没有现成的内存压力通知，没做。

    /// 预先备着的新对话页（最多一个），见上面。
    private(set) var spare: ChatTab?
    /// 它建好的时刻（clock()）。
    private var spareCreated: Date?
    /// 排着的建备用页（scheduleSpare(after:)）。
    private var spareTask: Task<Void, Never>?
    /// 备用页到 spareMaxAge 丢弃、另建一个的计时（scheduleSpareExpiry(_:)）。
    private var spareExpiry: Task<Void, Never>?
    /// 备不备用页。正式运行由 AppDelegate 打开；测试默认关着（别的测试看到的和原来一样），测这一段的打开。
    var keepsSpare = false
    /// 第一次加载完成后过多久建、用掉以后过多久再建、最多留多久（秒）。只有测试改它们。
    var spareDelayAfterLaunch: TimeInterval = 5
    var spareDelayAfterUse: TimeInterval = 3
    var spareMaxAge: TimeInterval = NewTabSpare.maxAge
    /// 现在的时刻。只有测试换它（备用页的年龄、新标签页显示用了多久）。
    var clock: @MainActor () -> Date = { Date() }
    /// 备用页的网页现在的地址：就是它的网页视图的 url（能不能用、放进来时记下的地址都看它）。只有测试换它：测试不真的加载。
    var spareURL: @MainActor (ChatTab) -> URL? = { $0.runtime.webView.url }
    /// 等新的那一页显示出来时隔多久看一次（reportShown(_:since:_:)）。只有测试改它。
    var shownCheckInterval: TimeInterval = 0.02

    /// 这组里有页面加载完成了（wire(_:) 的加载完成）：还没有备用页、也没排着，就过 spareDelayAfterLaunch 秒建一个。
    private func spareMayBeNeeded() {
        guard keepsSpare, spare == nil, spareTask == nil else { return }
        scheduleSpare(after: spareDelayAfterLaunch)
    }

    /// delay 秒后建备用页（makeSpare()）。已经有了：什么都不做；已经排着的换成这一次。
    private func scheduleSpare(after delay: TimeInterval) {
        guard keepsSpare, spare == nil else { return }
        spareTask?.cancel()
        spareTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.spareTask = nil
            self.makeSpare()
        }
    }

    /// 建备用页：预先领标识、不写日志，用 makeTab 建，接好线，放进窗口的容器在下面渲染，加载新对话页。
    /// 不建的：keepsSpare 关着、已经有了、没有建法（不新增标签页的测试）、启动画面还在。
    private func makeSpare() {
        guard keepsSpare, spare == nil, let makeTab, !isLaunchScreenUp else { return }
        let id = list.reserveID()
        diagnostics.quiet(id)
        let tab = makeTab(id)
        precondition(tab.id == id, "备用页要用预先领的标识")
        spare = tab
        spareCreated = clock()
        wire(tab)
        tab.runtime.onContentProcessTerminated = { [weak self, weak tab] in
            guard let self, let tab, self.spare === tab else { return }
            self.discardSpare()
        }
        windowController.addBackgroundWebView(tab.runtime.webView)
        tab.runtime.newChat()
        tab.awaitsBackgroundHide = true
        stopRenderingBehind(tab, after: backgroundRenderLimit, "到时限（\(String(format: "%g", backgroundRenderLimit)) 秒）")
        scheduleSpareExpiry(tab)
    }

    /// spareMaxAge 秒后备用页 tab 还没用掉：丢弃，过 spareDelayAfterUse 秒另建一个。
    private func scheduleSpareExpiry(_ tab: ChatTab) {
        spareExpiry?.cancel()
        let age = spareMaxAge
        spareExpiry = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(Int(age * 1000)))
            guard !Task.isCancelled, let self, let tab, self.spare === tab else { return }
            self.discardSpare()
            self.scheduleSpare(after: self.spareDelayAfterUse)
        }
    }

    /// 新增标签页要用备用页：能用就交出来（不再是备用页），不能用就丢弃。第二个是写进“新标签页显示”那一行的说法。
    /// keepsSpare 关着：(nil, "")。
    private func takeSpare() -> (ChatTab?, String) {
        guard keepsSpare else { return (nil, "") }
        guard let tab = spare, let created = spareCreated else { return (nil, "没有备用页") }
        if let stale = NewTabSpare.staleness(age: clock().timeIntervalSince(created), url: spareURL(tab), maxAge: spareMaxAge) {
            discardSpare()
            return (nil, stale == .tooOld ? "备用页太旧，丢弃" : "备用页不在新对话页，丢弃")
        }
        spare = nil
        spareCreated = nil
        spareExpiry?.cancel()
        spareExpiry = nil
        return (tab, "用了备用页")
    }

    /// 把交出来的备用页 tab 放进这组（open(_:place:line:) 的 place 里调用，前面看过没到上限）：列表把它预先领的标识放在最右
    /// （TabList.append(reserved:)），之后和新增的一样（adopt(_:_:)：放进 tabs、接线、登记网络状态、标签栏）。
    /// 从这时起写它的日志；网页内容进程终止照平常重新加载。它放进来之前报的地址、标题没有记下：这时照它的网页视图现在的补上
    /// （先地址后标题，和网页报的先后一样）。
    private func adoptSpare(_ tab: ChatTab) -> ChatTab {
        guard case .added(let id) = list.append(reserved: tab.id) else { preconditionFailure("上面看过没到上限") }
        diagnostics.unquiet(id)
        tab.runtime.onContentProcessTerminated = nil
        let adopted = adopt(id) { _ in tab }
        urlChanged(spareURL(adopted), for: adopted)
        let web = adopted.runtime.webView
        titleChanged(web.title, isLoading: web.isLoading, for: adopted)
        return adopted
    }

    /// 丢弃备用页：和关闭标签页的收尾一样（运行时、适配器、页面状态关闭，网页视图从窗口里拿出来），标识作废。
    /// 它不在这组里：不从列表拿掉、不记最近关闭、不从网络状态上去掉（没登记）、不告诉诊断它关闭了。不写日志（它一直不写）。
    private func discardSpare() {
        guard let tab = spare else { return }
        spare = nil
        spareCreated = nil
        spareExpiry?.cancel()
        spareExpiry = nil
        list.dropReserved(tab.id)
        tab.runtime.close()
        tab.adapter.close()
        windowController.pageClosed(tab.page)
        windowController.removeHiddenWebView(tab.runtime.webView)
    }

    /// 新增的 tab 显示出来时（是选中的、没有遮挡、窗口没在等它画好、没在补排版）写一行“[tabs] 新标签页显示：how，
    /// 从按下到显示 Nms”（带它的标签，没有地址和标题）。没显示出来就换走了、等了 30 秒还没显示：写一行说明。关闭了：不写。
    private func reportShown(_ tab: ChatTab, since requested: Date, _ how: String) {
        let interval = shownCheckInterval
        Task { [weak self, weak tab] in
            while true {
                guard let self, let tab, self.holds(tab) else { return }
                let elapsed = Int(self.clock().timeIntervalSince(requested) * 1000)
                guard self.isSelected(tab) else {
                    return self.log(tab, "tabs", "新标签页没显示出来就换走了：\(how)，\(elapsed)ms")
                }
                if !tab.page.isCovered, self.windowController.swapCoverView == nil, !self.windowController.isCatchingUp {
                    return self.log(tab, "tabs", "新标签页显示：\(how)，从按下到显示 \(elapsed)ms")
                }
                if elapsed > 30_000 {
                    return self.log(tab, "tabs", "新标签页 30 秒还没显示出来：\(how)")
                }
                try? await Task.sleep(for: .milliseconds(Int(interval * 1000)))
            }
        }
    }

    // MARK: - 重新打开最近关闭的标签页

    /// 有可以重新打开的记录（最近关闭的普通对话，见 TabList.recentlyClosed）。菜单项置灰看它（3.11，TabMenuRules）；
    /// 到上限、启动画面还在另外看（list.isFull、isLaunchScreenUp），这里不算进去。
    /// ⇧⌘T 不看它：没有记录时也交给 reopenClosedTab()（写一行“没有记录”），按键照样吃掉（D13、D17）。
    /// 留着的标签页也算（TabList.canReopen）：没有对话地址的（写了草稿的新对话页）留着时也能放回；它到时间释放时
    /// releaseParkedTab(_:) 告诉菜单（onTabsChanged），没有别的记录时菜单项这时变灰。
    var canReopenClosedTab: Bool {
        list.canReopen
    }

    /// 重新打开最近关闭的标签页（⇧⌘T，handleKey(_:_:)）：取最近关闭的那一条，新建一个标签页加载那个地址，放回它关闭时的位置
    /// （那个位置已经没有了就放最右，规则在 TabList.reopen(select:)），切换过去。连着调用按关闭的倒序逐个打开。
    /// 返回打开的那一个；不打开时返回 nil。应用里由 ⇧⌘T（3.10）和文件菜单（3.11）调用。
    /// 没有留着的标签页时（它已经到时间释放，或者是更早关闭的记录）是重新加载这个地址，不是原样找回：新的标识、运行时、
    /// 适配器、页面状态和网页视图，关掉的那个标签页不再用（它已经关闭、释放）；未发送的草稿和关闭前的页面现场都不在。
    /// 有留着的标签页时先原样放回它，见最后一段。
    ///
    /// 不打开（列表、记录、选中项都不变，不建网页；写一行“[tabs] 不重新打开标签页：…”，不带标签）：
    /// - 没有记录（canReopenClosedTab 为 false）：别的什么都不做，不提示。先看这一条：没有记录时也不说启动画面、上限
    ///   （和 TabList.reopen() 没有记录时不算到上限一样）。菜单项置灰、按键不响应；这一行只用来在诊断里看出“按了没反应”的原因。
    /// - 启动画面还在：和 newTab() 一样，别的什么都不做（不找回窗口）；记录留着。
    /// - 已到上限：和 newTab() 一样（窗口没显示就先找回窗口）显示到上限的提示；不打开，记录留着（不消耗，D15）。
    ///   应用里窗口没显示时文件菜单的这一项置灰、按键到不了，所以实际只有按键在窗口显示着时走到这里。
    ///
    /// 打开的顺序和 newTab() 完全相同（同一条路 open(_:place:line:)，同一个建法 makeTab）：
    /// 窗口没显示（隐藏、最小化）就写一行、先找回窗口 → 消耗这条记录，新建的标签页放回原位置，不选中，接好线、登记到网络状态
    /// （reinsertClosedTab(_:)）→ 写一行“重新打开（第 k 个，现在 N 个，还有 M 条记录）”（带它的标签，没有地址）→
    /// 它的页面开始新标签页的遮挡 → 加载记下的地址（WebRuntime.load(_:)，“[nav] 加载”那一行照常经 Redactor，没有对话 id）→
    /// 切换过去（select(_:)）。
    /// 它是新的网页视图，第一次显示：不补排版，没有留着的阅读位置（第一次加载由遮挡盖着）。聚焦（窗口是 key 窗口才聚焦）、
    /// 记下可恢复的对话地址都由 select 照常做：这时它还没有地址（tab.url 是 nil），记下的不改；加载后报出对话地址时
    /// 按平常的规则（urlChanged，它是选中的就记）。
    ///
    /// 有留着的标签页（closeTab(_:) 留着、还没到时间释放的那一个，就是最近关闭的那一个）：先原样放回它，同一条路、同样的不打开
    /// （启动画面、到上限：它接着留着，到时间照常释放）。放回（bringBackParkedTab(_:)）：同一个 ChatTab，网页视图、页面、
    /// 没发出的草稿、滚动位置都是它原来的；放回原位置（同一条规则），它记过的那条记录一起消耗；运行时不再留着
    /// （WebRuntime.unpark()）；写一行“原样放回（第 k 个，现在 N 个，还有 M 条记录）”；不遮挡、不加载，直接切换过去
    /// （select：窗口大小、缩放变过就补排版，聚焦、对话地址、排着的对话框照常）。
    @discardableResult
    func reopenClosedTab() -> ChatTab? {
        guard canReopenClosedTab else {
            logGroup("tabs", "不重新打开标签页：没有记录")
            return nil
        }
        if parked != nil {
            return open("重新打开", place: bringBackParkedTab) { tab in
                let position = (tabs.firstIndex { $0 === tab } ?? 0) + 1
                return "原样放回（第 \(position) 个，现在 \(tabs.count) 个，还有 \(list.recentlyClosed.entries.count) 条记录）"
            }
        }
        return open("重新打开", place: reinsertClosedTab) { tab in
            let position = (tabs.firstIndex { $0 === tab } ?? 0) + 1
            return "重新打开（第 \(position) 个，现在 \(tabs.count) 个，还有 \(list.recentlyClosed.entries.count) 条记录）"
        }
    }

    /// 取最近关闭的那条，用 make 建一个新的标签页放回记下的位置（list.reopen(select: false)：消耗这条记录、放回原位置或最右、
    /// 不选中），tabs 放在同一个位置（adopt(_:_:)）。返回它和要加载的地址。没有记录、已到上限时什么都不放，返回 nil（记录留着）。
    private func reinsertClosedTab(_ make: (TabID) -> ChatTab) -> Placed? {
        guard case .reopened(let id, let url) = list.reopen(select: false) else { return nil }
        return .fresh(adopt(id, make), url: url)
    }

    /// 把留着的那一个原样放回（list.reopen(select: false) 给出 .broughtBack：同一个标识、放回原位置、它的记录一起消耗、不选中），
    /// tabs 放在同一个位置；不再留着（取消到时间的释放，运行时 unpark()）。不建新的（make 不用）、不接线、不登记网络状态
    /// （留着时都没拆）。没有留着的、已到上限：什么都不放，返回 nil。
    private func bringBackParkedTab(_ make: (TabID) -> ChatTab) -> Placed? {
        guard let tab = parked, case .broughtBack(let id) = list.reopen(select: false) else { return nil }
        precondition(id == tab.id, "TabList 放回的就是留着的那一个")
        parked = nil
        parkExpiry?.cancel()
        parkExpiry = nil
        guard let index = list.tabs.firstIndex(of: id) else { preconditionFailure("list 里刚放回的标识") }
        tabs.insert(tab, at: index)
        tab.runtime.unpark()
        refreshTabBar()
        onTabsChanged?()
        return .kept(tab)
    }

    // MARK: - ⌘ 点击链接在新标签页打开（3.12）

    /// ⌘ 点击、⇧⌘ 点击聊天链接：新建一个标签页加载 url，放在 source 的紧右边（D12，TabList.insert(rightOf:)）。
    /// opening 是 .background（⌘）时留在后台、不切换过去；.foreground（⇧⌘）时切换过去（只经 select(_:)）。
    /// 返回打开的那一个；不打开时返回 nil。
    /// 应用里由网页运行时调用（onOpenLinkInTab，wire(_:) 接上，source 就是点击所在的标签页）。什么链接算、修饰键怎么看由运行时问
    /// ChatLinkClick 定；这里只管打不打开、怎么打开。不管打不打开，source 的导航都已经由运行时取消：网页看到的是点了没跳转，
    /// 也不交给浏览器。不找回窗口、不激活应用。
    ///
    /// 不打开（列表、选中项、窗口、焦点、记下的对话地址都不变，不建网页）：
    /// - source 不在这组里（关闭了、拿掉了）：什么都不做，不写日志（关闭的运行时先取消导航，本来到不了这里）。
    /// - ChatLinkClick.refusal(_:) 说不打开：写一行“[tabs] 不打开 ⌘ 点击的链接：原因”（⇧⌘ 写 ⇧⌘；带 source 的标签，没有地址）。
    ///   原因按先后：点击来自不显示的标签页、窗口没有显示、有应用级的模态框、启动画面还在、已到上限（N 个）。
    ///   已到上限时再请窗口显示到上限的提示（showHint(.limit)，和按键、菜单的是同一个，不出声）。
    ///
    /// 打开的顺序：
    /// 1. 放进这组：TabList.insert(rightOf:)（source 的紧右边，不选中）→ adopt（建法是 makeTab，和新增的一样建的时候就照现在的设置；
    ///    接好线——它不是选中的，所以从第一刻起网页的对话框排着、弹窗不开（3.9）；登记到网络状态）。
    ///    写一行（带它的标签：第几个、现在几个，没有地址）。
    /// 2. 只有 ⌘（后台）：它的网页视图放进窗口的容器，放在显示着的网页视图下面、先不藏起，固定在容器现在的大小
    ///    （ChatWindowController.addBackgroundWebView(_:)）。
    ///    在加载之前：它从第一次加载起就按窗口现在的大小排版，第一次显示时和别的藏着的网页视图一样比大小和缩放，变了就补排版
    ///    （3.5 记下的缺口：不这样做，它在窗口外面没有大小，第一次显示时又不补）。窗口显示的页面、网页视图、焦点都不变。
    ///    不藏起：藏起的网页视图 WebKit 当作不可见（requestAnimationFrame 停、定时器放慢），ChatGPT 的对话要到切换过去才加载出来
    ///    （用户 11-24 报告）。放在下面，WebKit 当它可见、照常加载和排版，用户看不见、点不到。
    ///    第一次加载完成后 backgroundRenderSettle 秒、或打开后 backgroundRenderLimit 秒（先到的那个）藏起，写一行
    ///    “[tabs] 后台打开的页面藏起：…”（带它的标签），之后和切换走的藏着的一样（stopRenderingBehind(_:after:_:)）。
    ///    在这之前切换过去、关闭：照常（显示时放到最上面；关闭时拿出来），到点什么都不做。
    ///    ⇧⌘ 在第 5 步马上切换过去，和新增标签页一样不先放进来（第一次显示不补排版）。
    /// 3. 它的页面开始新标签页的遮挡（ChatWindowController.beginNewTabCover(for:)；它不显示，只改它自己的状态）。
    /// 4. 原样加载 url（WebRuntime.load(_:)：“[nav] 加载”那一行经 Redactor，没有对话 id）。查询参数不改：带临时聊天参数的首页
    ///    照原样打开（用户 11-20；它之后关闭时不进最近关闭，见 NavigationPolicy.restorableConversationURL）。在遮挡之后：第一次加载从一开始就有遮挡盖着，
    ///    和新增标签页一样。不选中也照常加载：是它自己的页面；它之后的事件只改它自己的状态（窗口、聚焦、记下的对话地址不跟着它）。
    /// 5. 只有 ⇧⌘：切换过去（select(_:)）。聚焦（窗口是 key 窗口才聚焦）、记下可恢复的对话地址由 select 照常做
    ///    （这时它还没有地址，记下的不改；加载后报出对话地址时按平常的规则记）。
    /// 6. 第一次有多个标签页的提示（offerSeveralTabsTip()）。
    @discardableResult
    func openLink(_ url: URL, from source: ChatTab, _ opening: ChatLinkClick.Opening) -> ChatTab? {
        guard holds(source) else { return nil }
        let click = opening == .foreground ? "⇧⌘" : "⌘"
        let situation = ChatLinkClick.Situation(sourceSelected: isSelected(source), windowShown: windowIsVisible(),
                                                appModal: windowController.isAppModal(), launchScreenUp: isLaunchScreenUp,
                                                atCapacity: list.isFull)
        if let refusal = ChatLinkClick.refusal(situation) {
            log(source, "tabs", "不打开 \(click) 点击的链接：\(refusalText(refusal))")
            if refusal == .atCapacity { showHint(.limit(capacity: list.capacity), nil) }
            return nil
        }
        guard let makeTab else { preconditionFailure("打开链接的标签页要有建法（AppDelegate 交进来）") }
        guard case .added(let id) = list.insert(rightOf: source.id) else {
            preconditionFailure("上面看过来源在这组里、没到上限")
        }
        let tab = adopt(id, makeTab)
        let position = (tabs.firstIndex { $0 === tab } ?? 0) + 1
        log(tab, "tabs", opening == .foreground
            ? "⇧⌘ 点击链接，打开并切换过去（第 \(position) 个，现在 \(tabs.count) 个）"
            : "⌘ 点击链接，在后台打开（第 \(position) 个，现在 \(tabs.count) 个）")
        if opening == .background { windowController.addBackgroundWebView(tab.runtime.webView) }
        windowController.beginNewTabCover(for: tab.page, awaitingContent: awaitsConversation(tab, url))
        tab.openedURL = url
        tab.runtime.load(url)
        if opening == .foreground {
            select(tab)
        } else {
            tab.awaitsBackgroundHide = true
            stopRenderingBehind(tab, after: backgroundRenderLimit, "到时限（\(String(format: "%g", backgroundRenderLimit)) 秒）")
            watchConversation(tab)
        }
        offerSeveralTabsTip()
        return tab
    }

    /// 在后台打开的 tab 过 delay 秒后不再在显示着的网页视图下面渲染：藏起（ChatWindowController.stopRenderingBehind(_:)），
    /// 写一行“[tabs] 后台打开的页面藏起：reason”（带它的标签）。到点时 tab 已经释放、不在这组里（关闭了）、
    /// 不在下面渲染（已经藏起、切换过去显示过）：什么都不做、不写日志。
    private func stopRenderingBehind(_ tab: ChatTab, after delay: TimeInterval, _ reason: String) {
        Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            // 只藏第一次加载时在下面渲染的那一回（awaitsBackgroundHide）：到时限和加载完成后两个到点只有先到的生效，
            // 后到的不动它——那时它可能正为后台排版又放在下面渲染。
            guard let self, let tab, self.holds(tab) || self.spare === tab,
                  tab.awaitsBackgroundHide, self.playingBehind !== tab else { return }
            tab.awaitsBackgroundHide = false
            guard self.windowController.stopRenderingBehind(tab.runtime.webView) else { return }
            self.log(tab, "tabs", "后台打开的页面藏起：\(reason)")
            // 它在下面渲染的时候窗口变过大小（启动后放回的标签页还在加载就切了模式）：那一轮后台排版跳过了它
            // （hiddenNeedsLayout：在下面渲染的不排），之后没有人再排，第一次切换过去才补排版（用户 12-04）。藏起以后再来一轮
            // （要不要排、这时能不能排，由那一轮到点时看）。
            self.relayoutHiddenTabsSoon()
        }
    }

    /// 不打开 ⌘ 点击的链接的原因写进日志的样子。
    private func refusalText(_ refusal: ChatLinkClick.Refusal) -> String {
        switch refusal {
        case .sourceNotSelected: "点击来自不显示的标签页"
        case .windowNotShown: "窗口没有显示"
        case .appModal: "有应用级的模态框"
        case .launchScreen: "启动画面还在"
        case .atCapacity: "已到上限（\(list.capacity) 个）"
        }
    }

    // MARK: - 按键（3.10）

    /// 标签页的键（窗口的按键监视认出来的 key，和这一刻的情形 context，见 ChatWindowController.handleKeyDown(_:)）。
    /// 返回 true：由这里处理，按键吃掉，不再交给菜单、输入法和网页。做什么由 TabKeys.keyAction(_:_:list:) 按这一刻的 list 定
    /// （规则写在那里：别的窗口、模态框、用户自己的键放过，重复按键吃掉不做），这里只照做：
    /// - pass：返回 false，按键照原来的路走（窗口接着看切换键，再交给菜单和网页）。
    /// - swallow：吃掉，什么都不做；不是重复按键时写一行“[keys] 标签页按键 X：没有可切换到的标签页，按键不交给网页”。
    /// - 别的：先写一行“[keys] 标签页按键 X”（只有键名），再调用入口：⌘T newTab()、⇧⌘T reopenClosedTab()、
    ///   ⌘W closeSelectedTab()、⇧⌘W hideWindowKeepingTabs("⇧⌘W")（和左上角的 × 一样隐藏窗口，标签页都留着；原因不同）、
    ///   切换 select(_:)（要切换到的那一个是 keyAction 问 list 得来的）。入口做不了（启动画面还在、到上限、没有记录）时
    ///   由入口自己写一行（到上限时还有提示），按键照样吃掉。
    ///   只有一个标签页时的 ⌘W 不写这一行：和原来按 ⌘W 一样，只有窗口那一行“[window] 隐藏：⌘W”。
    func handleKey(_ key: TabKeys.Match, _ context: TabKeys.Context) -> Bool {
        let action = TabKeys.keyAction(key.command, context, list: list)
        switch action {
        case .pass:
            return false
        case .swallow:
            if !context.isRepeat { logGroup("keys", "标签页按键 \(key.name)：没有可切换到的标签页，按键不交给网页") }
            return true
        case .closeTab where tabs.count == 1:
            break
        default:
            logGroup("keys", "标签页按键 \(key.name)")
        }
        switch action {
        case .newTab: newTab()
        case .reopenClosedTab: reopenClosedTab()
        case .closeTab: closeSelectedTab()
        case .hideWindow: hideWindowKeepingTabs("⇧⌘W")
        case .select(let id):
            guard let tab = tabs.first(where: { $0.id == id }) else { preconditionFailure("TabList 给出的是这组里的标签页") }
            select(tab)
        case .pass, .swallow: break
        }
        return true
    }

    // MARK: - 菜单（3.11）也用的入口

    /// 隐藏窗口，标签页都留着（⇧⌘W、菜单“关闭窗口 ⇧⌘W”，和左上角的 × 一样）。reason 写进窗口的那一行“[window] 隐藏：…”。
    func hideWindowKeepingTabs(_ reason: String) {
        hideWindow(reason)
    }

    /// 切换到下一个标签页（窗口菜单“显示下一个标签页”）：问 list.nextTab（到头绕回），经 select(_:)；只有一个时什么都不做。
    func selectNextTab() {
        selectTab(list.nextTab)
    }

    /// 切换到上一个标签页（窗口菜单“显示上一个标签页”）：问 list.previousTab，经 select(_:)；只有一个时什么都不做。
    func selectPreviousTab() {
        selectTab(list.previousTab)
    }

    private func selectTab(_ id: TabID?) {
        guard let id, let tab = tabs.first(where: { $0.id == id }) else { return }
        select(tab)
    }

    // MARK: - 标签栏（4.5）

    /// 标签栏上点了标签 id：经 select(_:) 切换过去。已经是选中的、不在这组里（刚关掉）：什么都不做。
    func select(id: TabID) {
        selectTab(id)
    }

    /// 标签栏上点了标签 id 的 ×：经 closeTab(_:) 关掉它，不显示的标签页也一样能关。不在这组里：什么都不做。
    func closeTab(id: TabID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        closeTab(tab)
    }

    /// 标签栏末尾的 ＋：点的这一刻按当时的情形再看一次 TabMenuRules（.tabBarNewTab：模态框、启动画面），能点才经 newTab()
    /// 新增（和 ⌘T 同一条路）。已到上限时它还能点：newTab() 显示到上限的提示，不新增。模型里 ＋ 的样子可能是旧的
    /// （启动画面结束、模态框开关不通知标签栏），所以不看模型，看这一刻的。返回新增的那一个；不新增时返回 nil。
    @discardableResult
    func newTabFromBar() -> ChatTab? {
        let state = TabMenuRules.State(scope: .chatWindow, appModal: windowController.isAppModal(),
                                       launchScreenUp: isLaunchScreenUp, atLimit: list.isFull, tabCount: tabs.count)
        guard TabMenuRules.look(.tabBarNewTab, in: state).enabled else { return nil }
        return newTab()
    }

    // MARK: - 对选中的标签页做的操作

    /// 窗口显示后（窗口的 onDidShow）：聚焦和提前重试都给这一刻选中的标签页。
    /// 不显示的标签页不提前重试：用户看到的只有选中的那个，后台的页面按自己的退避和网络恢复重试。
    private func windowDidShow(_ kind: Diagnostics.ShowKind) {
        let tab = selected
        focusInputSoon(for: tab)
        tab.runtime.windowShown(kind)
        relayoutHiddenTabsSoon()
    }

    /// 新对话（⌘N、文件菜单、顶部的按钮、菜单栏图标的菜单，都经 AppDelegate.newChat）：开在新标签页（用户 11-22 定）。
    /// 写一行“[tabs] 新建对话：开在新标签页”（不带标签），然后走 ⌘T 的同一条路（newTab()：窗口没显示先找回，放在最右，
    /// 遮挡、加载新对话页、切换过去，聚焦照 select，第一次有多个标签页的提示）。原来选中的那一页不动。
    /// 启动画面还在（isLaunchScreenUp，新增不了，见 newTab()）时照原来在按下这一刻选中的标签页里新建（newChat(in:)），
    /// 先写一行（带它的标签）：那时只有启动时的那一页，还没有内容可丢。
    /// 已到上限（list.isFull）：不新建，原来选中的那一页不动；和 ⌘T 一样写一行、显示到上限的提示（newTab()）。用户 12-01。
    /// 选中的那一页已经是空的新对话页也一样，不另外看。
    /// 只有测试改它：到上限时照 12-01 以前那样在选中的标签页里新建，用来走到 newChat(in:) 那条路
    /// （正式运行只有启动画面还在时才走到）。
    var newChatAtLimitStartsInSelectedTab = false

    func newChat() {
        let tab = selected
        if isLaunchScreenUp {
            log(tab, "tabs", "新建对话：启动画面还在，在当前标签页新建")
        } else if list.isFull, newChatAtLimitStartsInSelectedTab {
            log(tab, "tabs", "新建对话：已到上限（\(list.capacity) 个），在当前标签页新建")
        } else if list.isFull {
            // 用户 12-01：到上限时不能不声不响把选中的那一页换成新对话。和 ⌘T 一样：不新建，显示到上限的提示。
            logGroup("tabs", "新建对话：已到上限（\(list.capacity) 个），不在当前标签页新建")
            newTab()
            return
        } else {
            logGroup("tabs", "新建对话：开在新标签页")
            newTab()
            return
        }
        newChat(in: tab)
    }

    /// 在 tab 里新建对话（原来的新对话；现在只在开不了新标签页时，见 newChat()）。先试页面里官方的入口，确定没点到时整页加载新对话页。
    /// 等页面里的结果时选中的可能换了、这个标签页也可能被拿掉：之后只对它做，它已经不在这组里就什么都不做。
    /// 整页加载给它（它不选中也加载：是它自己的页面，不动前台）；聚焦也请求给它，它这时或到点时不是选中的就不聚焦（focusInputSoon(for:)）。
    private func newChat(in tab: ChatTab) {
        Task { [weak self] in
            guard let self else { return }
            let inPage = await self.openNewChat(tab.adapter)
            guard self.holds(tab) else { return }
            guard inPage else { tab.runtime.newChat(); return }
            self.focusInputSoon(for: tab)
        }
    }

    /// 每秒一次（AppDelegate 的定时器）：读选中的标签页的网页媒体状态，只显示、写日志，不控制。
    /// 这一次读哪个标签页在调用这一刻定下，读完显示和写日志的也是它，读的时候换了选中的也不跟着换。
    /// “变了”是和这一页自己上次读到的比（ChatTab.mediaState）：切换标签页后不会写出“换走的那一页的状态 → 这一页的状态”。
    /// 读完时它已经不在这组里就都不做（不显示、不写日志、不改记下的状态）：读到的是一个已经不在的标签页，
    /// 下一秒就读到选中的那个。
    /// 不叠着读：这个标签页上一次还没读完（mediaReadInFlight）就不读，等下一秒。读有时限（正式运行时适配器的 webMediaState：
    /// WebKit 2.5 秒不回答就是 "timeout"，关闭时马上是 "closed"），所以一次读最多占着几秒，读完就放开、不再拿着标签页。
    ///
    /// 切换走时在播放声音、留在下面渲染的那一页（playingBehind）也读，规则一样，只是不交给诊断显示（显示的是选中的那一页）；
    /// 读到不再播放（不是 "playing"，也不是 "timeout"：WebKit 没回答不算停了）就藏起它（stopPlayingBehind(_:_:)）；
    /// 还是 "playing" 或 "timeout" 时再看真的声音输出（checkSoundBehind(_:)）。
    func mediaTick() {
        readMediaState(of: selected)
        if let behind = playingBehind, !isSelected(behind) { readMediaState(of: behind) }
    }

    private func readMediaState(of tab: ChatTab) {
        guard !tab.mediaReadInFlight else { return }
        tab.mediaReadInFlight = true
        let shown = isSelected(tab)
        Task { [weak self] in
            guard let self else { return }
            let state = await self.mediaState(tab.adapter)
            tab.mediaReadInFlight = false
            guard self.holds(tab) else { return }
            if shown { self.diagnostics.recordWebMediaState(state, tab: tab.logTag) }
            if state != tab.mediaState {
                self.log(tab, "media", "WebKit 媒体状态 \(tab.mediaState) → \(state)（窗口可见=\(self.windowController.window?.isVisible ?? false)）")
                tab.mediaState = state
            }
            if self.playingBehind === tab, !self.isSelected(tab) {
                if state != "playing", state != "timeout" {
                    self.stopPlayingBehind(tab, "不再播放（\(state)）")
                } else {
                    self.checkSoundBehind(tab)
                }
            }
        }
    }

    /// 留在下面的那一页 WebKit 还说在播放（或没回答）：看这个应用的媒体进程有没有真的在输出声音（soundOutput）。
    /// 为什么：WebKit 的媒体状态在第一次朗读以后一直是 "playing"，放完、手动停下都不变（11-26 实测 55 分钟以上），
    /// 只看它，这一页永远不藏起；真的声音输出只在朗读出声时有，放完、停下后 0.25 秒内就没了（同一次实测）。
    /// - 有声音：清掉“没有声音”的计时，记下这一刻。有声音时不管哪个时限都不藏起。
    /// - 没有声音：从第一次读到没有声音起算，一直没有声音 behindSilenceLimit 秒（60：网络卡一阵、换输出设备时声音会断一会儿，宁可多留）藏起；中间读到一次有声音就从头算。
    ///   不读到就藏：缓冲、网络停顿、朗读开始前 1～2.4 秒的等待都不该打断它（用户 11-26 定：先保证声音不断，再省资源）。
    /// - 读不出来（nil）：“没有声音”的计时也清掉（不知道这段时间有没有声音）。兜底：留了 behindUnknownLimit 秒（15 分钟）、
    ///   并且最近 behindSilenceLimit 秒里没读到过有声音，才藏起。
    /// 媒体进程是所有标签页共用的：选中的那一页也在出声时，读到的是有声音，留在下面的这一页就多留一会儿，宁可多留。
    /// 藏起时写一行（stopPlayingBehind(_:_:)：带它的标签，没有地址和标题）；每秒的读不写日志。
    private func checkSoundBehind(_ tab: ChatTab) {
        let now = clock()
        switch soundOutput(tab) {
        case true?:
            behindLastSound = now
            behindSilentSince = nil
        case false?:
            let since = behindSilentSince ?? now
            behindSilentSince = since
            if now.timeIntervalSince(since) >= behindSilenceLimit {
                stopPlayingBehind(tab, "\(String(format: "%g", behindSilenceLimit)) 秒没有声音输出")
            }
        case nil:
            behindSilentSince = nil
            let kept = now.timeIntervalSince(behindSince ?? now)
            let recentSound = behindLastSound.map { now.timeIntervalSince($0) < behindSilenceLimit } ?? false
            if kept >= behindUnknownLimit, !recentSound {
                stopPlayingBehind(tab, "读不出有没有声音输出，已经留了 \(String(format: "%g", behindUnknownLimit / 60)) 分钟")
            }
        }
    }

    /// 开始留一页、不再留时（playingBehind 换了）：声音的计时从头算，开始留的时刻是这一刻。
    private func resetSoundBehind() {
        behindSince = playingBehind == nil ? nil : clock()
        behindSilentSince = nil
        behindLastSound = nil
    }

    // MARK: - 切换走时还在播放声音的标签页

    /// 切换走时 tab 还在播放声音（select(_:keepingOutgoingAudio:)）：它的网页视图不藏起，留在显示着的网页视图下面渲染
    /// （ChatWindowController.keepRenderingBehind(_:)），WebKit 不挂起它的媒体，朗读接着放完（已知问题 15、公开 issue #11：
    /// 藏起的页面朗读停下、报错）。最多一个：之前留着的那一个先藏起。写一行（带它的标签，没有地址和标题）。
    /// 之后每秒读它的媒体状态（mediaTick()），不再播放、或一直没有声音输出时藏起（checkSoundBehind(_:)）；
    /// 再选中时就是显示着的；关闭、留着时照那边的收尾。
    private func keepPlayingBehind(_ tab: ChatTab) {
        if let previous = playingBehind, previous !== tab { stopPlayingBehind(previous, "又有一页切换走时在播放") }
        guard windowController.keepRenderingBehind(tab.runtime.webView) else { return }
        playingBehind = tab
        log(tab, "media", "切换走时在播放声音：留在下面渲染，停了再藏起")
    }

    /// 不再让 tab 留在下面渲染：藏起（ChatWindowController.stopRenderingBehind(_:)），写一行（带它的标签）。
    private func stopPlayingBehind(_ tab: ChatTab, _ reason: String) {
        if playingBehind === tab { playingBehind = nil }
        guard windowController.stopRenderingBehind(tab.runtime.webView) else { return }
        log(tab, "media", "切换走时在播放的页面藏起：\(reason)")
    }

    /// 采集证据（诊断窗口、命令行通知）：对开始这一刻选中的标签页做，每一步都对它做，中途换了选中的也不跟着换；
    /// 它不在这组里了就不再往下做，并写一行“没有做完”（PageEvidence 写，每次采集最多一行）。写进诊断的都记下是它的
    /// （报告里那一行带它的标签）。写报告文件由调用方在这之后做，报告的最近日志里有那一行。
    func collectEvidence(measure: Bool) async {
        let tab = selected
        await PageEvidence.collect(from: evidenceTarget(tab), measure: measure, into: diagnostics, tab: tab.logTag) {
            self.holds(tab)
        }
    }

    /// 媒体实验（诊断窗口）：和采集证据一样，对开始这一刻选中的标签页做；日志里的实验行、“没有做完”那一行带它的标签。
    /// 写报告文件由调用方在这之后做。
    func runExperiment(_ kind: ExperimentKind) async {
        let tab = selected
        await PageEvidence.runExperiment(kind, on: evidenceTarget(tab), diagnostics: diagnostics, tab: tab.logTag) {
            self.holds(tab)
        }
    }

    // MARK: - 窗口大小变了以后，藏着的标签页在后台重新排版（用户 11-30）
    //
    // 用户 11-30：关掉一个标签页，它的文字还停留一会儿才换到下一页。原因：切过窗口模式（或拖过边）以后，别的标签页的排版大小
    // 和窗口对不上，第一次再显示时要先在露着的页面下面补排版（0.4–1.6 秒）。所以大小变完（onDidChangeLayout）、窗口显示出来
    // （windowDidShow）以后过 hiddenRelayoutDelay 秒，把要补排版的藏着的标签页一个一个在后台排好：
    // - 哪些：这组里不选中、第一次加载完成了、不在后台播放声音的，和备用的新对话页；窗口说它要补、现在能排
    //   （ChatWindowController.hiddenNeedsLayout(_:)）。离选中的近的先，备用页最后。每一轮每个只试一次。
    // - 怎么排：先记下它的阅读位置（和切换时的补排版一样，holdBeforeCatchUp(_:)，留到它再显示时放回），窗口把它改成现在的大小、
    //   放在下面渲染（beginHiddenLayout(_:)），让网页按这个大小排版（prepareHiddenLayout，和补排版同一个脚本），排好或
    //   hiddenRelayoutLimit 秒后结束（endHiddenLayout：排好的记下新的排版大小，再藏起）。
    // - 窗口没显示（网页不画，排不了）：不排，等窗口显示出来再来。又变了大小：这一轮作废，重新排一轮。
    // - 排的时候切换过去：照原来补排版（排版记作“不知道”）。
    // 每排一个写一行（带它的标签；备用页不写）。

    /// 大小变完以后等多久开始、每一个最多等多久（秒）。只有测试改它们。
    var hiddenRelayoutDelay: TimeInterval = 1.5
    var hiddenRelayoutLimit: TimeInterval = 3
    /// 排好以后深浅还没跟上显示着的页面时最多再等多久（秒）。
    var hiddenShadeLimit: TimeInterval = 1.5
    /// 让 tab 的网页按 size 排版，排好时调用（WebRuntime.prepareLayout(size:done:)）。测试换成记录。
    var prepareHiddenLayout: @MainActor (ChatTab, NSSize, @escaping @MainActor () -> Void) -> Void = {
        $0.runtime.prepareLayout(size: $1, done: $2)
    }
    /// 先按另一种模式的大小排一遍时用的：同上，回调带上网页里的脚本做完了没有（WebRuntime.prepareLayout(size:result:)）。
    var prepareHiddenWarmUp: @MainActor (ChatTab, NSSize, @escaping @MainActor (Bool) -> Void) -> Void = {
        $0.runtime.prepareLayout(size: $1, result: $2)
    }
    private var hiddenRelayout: Task<Void, Never>?
    /// 上一轮到点时显示着的页面正在补排版，没排成：补排版结束时再来一轮。
    private var hiddenRelayoutOwed = false

    /// 过 hiddenRelayoutDelay 秒开始一轮；已经排着的一轮作废，换成这一轮。
    private func relayoutHiddenTabsSoon() {
        hiddenRelayout?.cancel()
        let delay = hiddenRelayoutDelay
        hiddenRelayout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            var tried = Set<ObjectIdentifier>()
            while !Task.isCancelled, let self, self.windowIsVisible(),
                  let tab = self.nextHiddenTabToRelayout(excluding: tried) {
                tried.insert(ObjectIdentifier(tab))
                await self.relayoutBehind(tab)
            }
            // 显示着的页面正在补排版：这时排不了（hiddenNeedsLayout），记下来，它结束时再来一轮（tabShownAndLaidOut(_:)）。
            if !Task.isCancelled, let self, self.windowController.isCatchingUp { self.hiddenRelayoutOwed = true }
            // 都按现在的大小排好了：再让它们先按另一种模式的大小排一遍（见 ChatWindowController“先按另一种模式的大小排一遍”）。
            var warmTried = Set<ObjectIdentifier>()
            while !Task.isCancelled, let self, self.windowIsVisible(), !self.windowController.isCatchingUp,
                  let (tab, size) = self.nextHiddenTabToWarm(excluding: warmTried) {
                warmTried.insert(ObjectIdentifier(tab))
                await self.warmBehind(tab, size: size)
            }
        }
    }

    /// 下一个要在后台排的：离选中的近的先（一样近的左边的先），备用页最后。
    private func nextHiddenTabToRelayout(excluding tried: Set<ObjectIdentifier>) -> ChatTab? {
        let center = tabs.firstIndex { $0.id == list.selected } ?? 0
        let ordered = tabs.enumerated()
            .filter { !isSelected($0.element) && $0.element.page.hasFinishedFirstLoad && $0.element.deferredURL == nil
                && playingBehind !== $0.element }
            .sorted { (abs($0.offset - center), $0.offset) < (abs($1.offset - center), $1.offset) }
            .map(\.element)
        return (ordered + [spare].compactMap { $0 }).first {
            !tried.contains(ObjectIdentifier($0)) && windowController.hiddenNeedsLayout($0.runtime.webView)
        }
    }

    /// 另一种模式下容器的大小（ChatWindowController.otherModeContainerSize()）。测试换掉；nil 就不先排。
    lazy var otherModeSize: @MainActor () -> NSSize? = { [weak windowController] in windowController?.otherModeContainerSize() }

    /// 下一个要先按另一种模式的大小排一遍的：和后台排版同样的那些标签页（不含备用页），这次加载以来没按那个宽度排过的，
    /// 现在能排的（还在下面渲染的不算：它藏起时会再来一轮），离选中的近的先。每一轮每个只试一次；那个宽度真的排过才记下
    /// （warmedWidths），没排成的下一轮再试。
    private func nextHiddenTabToWarm(excluding tried: Set<ObjectIdentifier>) -> (ChatTab, NSSize)? {
        guard let size = otherModeSize() else { return nil }
        let width = Int(size.width.rounded())
        guard width != Int(windowController.containerSize.width.rounded()) else { return nil }
        let center = tabs.firstIndex { $0.id == list.selected } ?? 0
        let tab = tabs.enumerated()
            .filter { !isSelected($0.element) && $0.element.page.hasFinishedFirstLoad && $0.element.deferredURL == nil
                && playingBehind !== $0.element && !$0.element.warmedWidths.contains(width)
                && !tried.contains(ObjectIdentifier($0.element))
                && windowController.hiddenCanWarmUp($0.element.runtime.webView) }
            .sorted { (abs($0.offset - center), $0.offset) < (abs($1.offset - center), $1.offset) }
            .first?.element
        return tab.map { ($0, size) }
    }

    /// 让 prepareHiddenWarmUp 按 size 排 tab，等它回话（排好 true；网页里的脚本没做完 false）或到 hiddenRelayoutLimit 秒（nil）。
    private func layOutBehind(_ tab: ChatTab, _ size: NSSize) async -> Bool? {
        let limit = hiddenRelayoutLimit
        return await withCheckedContinuation { continuation in
            let once = Once()
            prepareHiddenWarmUp(tab, size) { ok in if once.take() { continuation.resume(returning: ok) } }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(limit * 1000)))
                if once.take() { continuation.resume(returning: nil) }
            }
        }
    }

    /// 在后台让 tab 先按另一种模式的大小 size 排一遍，再排回现在的大小。阅读位置先记下，留到它再显示时放回
    /// （和后台排版一样）。中途切换过去、切模式：照原来补排版（排版记作“不知道”）。
    /// 这一轮中途作废了（又来了一轮）也排回去：它这时是另一种模式的大小，新的一轮扫到它时它还在下面渲染、不会管它，
    /// 不排回去的话再显示就要补排版。没排回成（超过时限、脚本没做完）、它现在还能排：这一轮没作废就接着按现在的大小
    /// 排它一次，作废了就再来一轮。另一种宽度只在脚本做完、还是同一个页面时记下。
    private func warmBehind(_ tab: ChatTab, size other: NSSize) async {
        let view = tab.runtime.webView
        guard windowController.hiddenCanWarmUp(view) else { return }
        holdBeforeCatchUp(tab)
        guard let pass = windowController.beginHiddenWarmUp(view, size: other) else { return }
        let started = clock()
        let page = tab.loadedPages
        let warmed = await layOutBehind(tab, other)
        if warmed == true, holds(tab), tab.loadedPages == page { tab.warmedWidths.insert(Int(other.width.rounded())) }
        var recorded = false
        if let size = windowController.continueHiddenLayout(view, pass: pass) {
            let laidOut = await layOutBehind(tab, size) == true
            recorded = windowController.endHiddenLayout(view, pass: pass, size: size, laidOut: laidOut,
                                                        keepsRendering: playingBehind === tab)
            if recorded, tab.loadedPages == page { tab.warmedWidths.insert(Int(size.width.rounded())) }
        } else {
            windowController.endHiddenLayout(view, pass: pass, size: other, laidOut: false, keepsRendering: playingBehind === tab)
        }
        guard holds(tab) else { return }
        let ms = Int(clock().timeIntervalSince(started) * 1000)
        let outcome = warmed == nil ? "超过时限" : warmed == false ? "网页没排成" : recorded ? "排好" : "没排回"
        log(tab, "tabs", "在后台先按另一种模式的大小排一遍：\(outcome)（\(ms)ms）")
        guard !recorded, windowController.hiddenNeedsLayout(view) else { return }
        guard !Task.isCancelled else { return relayoutHiddenTabsSoon() }
        // 接着按现在的大小排一次，照网页里脚本的实际结果记：没做完（页面正在换）、超过时限就留着“不知道”，
        // 再显示时照常补排版，不再重试。
        guard let (size, again) = windowController.beginHiddenLayout(view) else { return }
        let laidOut = await layOutBehind(tab, size) == true
        let fixed = windowController.endHiddenLayout(view, pass: again, size: size, laidOut: laidOut,
                                                    keepsRendering: playingBehind === tab)
        guard holds(tab) else { return }
        log(tab, "tabs", "在后台按现在的窗口大小重新排版：\(fixed ? "排好" : "没排成")（先排一遍没排回之后）")
    }

    /// 在后台排 tab，等它排好或到时限。
    private func relayoutBehind(_ tab: ChatTab) async {
        let isSpare = spare === tab
        if !isSpare { holdBeforeCatchUp(tab) }
        let view = tab.runtime.webView
        guard let (size, pass) = windowController.beginHiddenLayout(view) else { return }
        let started = clock()
        let limit = hiddenRelayoutLimit
        let laidOut: Bool = await withCheckedContinuation { continuation in
            let once = Once()
            prepareHiddenLayout(tab, size) { if once.take() { continuation.resume(returning: true) } }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(limit * 1000)))
                if once.take() { continuation.resume(returning: false) }
            }
        }
        // 深浅和显示着的页面不一样（系统换了深浅色，它藏着没跟上）：留在下面多画一会儿，等它跟上，最多 hiddenShadeLimit 秒。
        var shadeChecksLeft = Int(hiddenShadeLimit / 0.05)
        while laidOut, shadeChecksLeft > 0, !windowController.hiddenShadeMatches(view), !Task.isCancelled {
            shadeChecksLeft -= 1
            try? await Task.sleep(for: .milliseconds(50))
        }
        let recorded = windowController.endHiddenLayout(view, pass: pass, size: size, laidOut: laidOut,
                                                        keepsRendering: playingBehind === tab)
        guard !isSpare, holds(tab) else { return }
        let ms = Int(clock().timeIntervalSince(started) * 1000)
        log(tab, "tabs", "在后台按现在的窗口大小重新排版：\(recorded ? "排好" : laidOut ? "没记下（又变了大小或已经显示）" : "超过时限")（\(ms)ms）")
    }

    /// 只放行第一次。
    @MainActor private final class Once {
        private var taken = false
        func take() -> Bool {
            if taken { return false }
            taken = true
            return true
        }
    }

    // MARK: - 排版变化前后的阅读位置

    // 窗口大小变（切模式、拖边）之前记下选中的标签页的阅读位置（网页里，带编号），变完之后放回给记下它的那一页。
    // 放不放回看连续性规则（ReadingContinuity，用户 11-20 的 D1）：记下的还属于那一页现在显示的内容才放回，
    // 不属于就丢弃，并让网页丢掉那一次记下的（按编号，不动更新的），选没选中都一样。
    // - 规则在每次放回前看，那一页每换一次页面（urlChanged）、每提交一次（mainFrameCommitted）也看：哪一次说丢弃就当场丢弃，
    //   之后换回原来的对话也不再放回。
    // - 新对话页一步拿到对话地址（/ → /c/<id>）：地址分不清是不是同一个对话，放回时请网页确认，确认不了网页自己丢掉那一次。
    // - 该放回时那一页不是选中的（D2）：不马上放回，也不丢，留在那一页上（ChatTab.pendingReadingRestore），
    //   等它再显示并排好版时由 tabShownAndLaidOut(_:) 放回；留着期间规则说丢弃就丢弃。
    // - 关闭标签页时它记下的都作废（dropReadingPositions(of:)，不碰网页、不写日志）；关的是显示着的那一页时，在切换到下一页之前
    //   作废，切换时结束的切模式不会把它那次留到“再显示”。
    // 平常（没换页面）放回、丢弃都不写日志；丢弃、留着、留着的放回各写一行带标签的日志（只有原因，没有地址和内容）。

    /// 窗口大小要变（切模式、拖边）之前：记下这一刻选中的标签页的阅读位置，并记住是它、是哪一次（编号）、那时的样子。
    /// 记下的按先后排着，放回时取最近的一条（后进先出）：两次排版变化可以套着（拖边途中按切换键：拖边记下、切换记下、
    /// 切换放回、拖边放回）。窗口的三处调用都是先记下再放回、一一成对，所以每次放回都有它的那一条。
    private func holdReadingPositionForLayout() {
        let tab = selected
        let token = holdReadingPosition(tab.runtime)
        readingHolds.append(ReadingHold(tab: tab, token: token))
    }

    /// 变完之后：交给记下它的那一页，不是这时选中的。
    /// - 已经丢弃过（换页面、提交时规则说丢弃）、那一页关闭时作废了：什么都不做。
    /// - 那一页已经不在这组里（关闭、拿掉、释放）：作废，不碰它的网页。
    /// - 规则说丢弃：丢弃，网页里也丢掉这一次。
    /// - 那一页不是选中的：留到它再显示并排好版（keepPending(_:on:)）。
    /// - 是选中的：放回（新对话页拿到对话地址的要网页确认）。只有一个标签页时它总是选中的。
    private func restoreReadingPositionAfterLayout() {
        guard let hold = readingHolds.popLast(), !hold.isSettled, let tab = hold.tab, holds(tab) else { return }
        let verdict = hold.continuity(on: tab)
        if case .discard(let reason) = verdict { return discard(hold, on: tab, Self.text(reason)) }
        guard isSelected(tab) else { return keepPending(hold, on: tab) }
        put(hold, backOn: tab, verdict)
    }

    /// 切换标签页（select(_:)）在 tab 按现在的窗口大小排好版时调用（窗口的 laidOut：不用补排版时在窗口显示它的最后一步，
    /// 要补排版时在补排版结束时）：tab 又显示了（是选中的、窗口显示的是它的网页视图），并且已经按现在的窗口大小排好版
    /// （要补排版的排完了、到时限了、或者被切模式、拖边、隐藏窗口先结束了；或者大小和缩放都没变不用排）。
    /// 它有留着的阅读位置（pendingReadingRestore）就在这时按规则放回或丢弃；没有就什么都不做。
    /// tab 不是选中的（不在这组里的也不会是选中的）：什么都不做，留着的继续留着。
    func tabShownAndLaidOut(_ tab: ChatTab) {
        if hiddenRelayoutOwed {
            hiddenRelayoutOwed = false
            relayoutHiddenTabsSoon()
        }
        guard isSelected(tab), let hold = tab.pendingReadingRestore else { return }
        tab.pendingReadingRestore = nil
        let verdict = hold.continuity(on: tab)
        if case .discard(let reason) = verdict { return discard(hold, on: tab, Self.text(reason)) }
        log(tab, "reading", "阅读位置：这一页又显示并排好版，放回留着的位置")
        put(hold, backOn: tab, verdict)
    }

    /// tab 换了页面或提交了：它还没放回的（排版中的和留着的）按规则再看一遍，说丢弃的当场丢弃。
    private func readingPageChanged(_ tab: ChatTab) {
        var live = readingHolds.filter { !$0.isSettled && $0.tab === tab }
        if let pending = tab.pendingReadingRestore { live.append(pending) }
        for hold in live {
            if case .discard(let reason) = hold.continuity(on: tab) { discard(hold, on: tab, Self.text(reason)) }
        }
    }

    /// tab 的主框架提交了（新的一份文档）。不在这组里的不管。
    private func mainFrameCommitted(_ tab: ChatTab) {
        guard tracksPage(of: tab) else { return }
        tab.mainFrameCommits += 1
        readingPageChanged(tab)
    }

    /// 放回 hold：带编号交给网页，规则要网页确认的带上确认。之后这一次就结束了。
    private func put(_ hold: ReadingHold, backOn tab: ChatTab, _ verdict: ReadingContinuity.Verdict) {
        hold.isSettled = true
        restoreReadingPosition(tab.runtime, hold.token, verdict == .confirmOnPage)
    }

    /// 丢弃 hold：网页里按编号丢掉那一次（不动别的编号），留着的也拿掉。之后这一次就结束了。
    private func discard(_ hold: ReadingHold, on tab: ChatTab, _ why: String) {
        hold.isSettled = true
        if tab.pendingReadingRestore === hold { tab.pendingReadingRestore = nil }
        discardReadingPosition(tab.runtime, hold.token)
        log(tab, "reading", "阅读位置：丢弃排版前记下的位置（\(why)）")
    }

    /// 该放回时 tab 不是选中的：留在它上面，等它再显示并排好版（tabShownAndLaidOut(_:)）。
    /// 一页只留一个：已经留着一个时，留更新的那次（编号大的），旧的丢弃。
    private func keepPending(_ hold: ReadingHold, on tab: ChatTab) {
        if let kept = tab.pendingReadingRestore {
            guard kept.token < hold.token else { return discard(hold, on: tab, "这一页留着更新的一次") }
            discard(kept, on: tab, "这一页有了更新的一次")
        }
        tab.pendingReadingRestore = hold
        log(tab, "reading", "阅读位置：这一页没有显示，记下的位置留到它再显示并排好版时放回")
    }

    /// 丢弃的原因写进日志的样子。
    private static func text(_ reason: ReadingContinuity.Reason) -> String {
        switch reason {
        case .reloaded: "页面重新加载过"
        case .unknownAddress: "不知道记下时或现在的地址"
        case .otherConversation: "换了对话"
        case .leftConversation: "从对话到了新对话页"
        case .otherNewChat: "换了新对话页"
        case .notOneStep: "新对话页之后换了不止一次页面"
        case .otherSpace: "新对话页到了别的空间的对话"
        case .notChatPage: "不是聊天页面"
        }
    }

    // MARK: - 设置：每个标签页都改（留着的那一个也改：放回时和别的标签页一样，见 tabsAndParked）

    /// 网页增强脚本（设置里的“网页增强”“Esc 隐藏窗口”）：每个标签页都重新装，从左到右。
    func applyEnhancementScripts() {
        tabsAndParked.forEach { $0.runtime.applyEnhancementScripts() }
    }

    /// 页面缩放：每个标签页都改（藏着的也改；再显示时缩放和离开时不同，窗口先补排版）。
    /// 阅读位置：一般由运行时自己在改缩放前后记下、马上放回（WebRuntime.setPageZoom(_:keepingReadingPosition:)，原来的做法，
    /// 只有一个标签页时总是这样）。留着阅读位置等再显示并排好版的标签页（不显示的；或显示着、还在补排版的）例外：只改缩放，
    /// 不自己记下、放回——网页里那份记录是它和留着的那次共用的，马上放回会在 1.1 秒后放手，之后放回留着的那次就找不到了
    /// （3.2 记下的问题）。留着的那次在它排好版时照常放回（tabShownAndLaidOut(_:)）。
    func setPageZoom(_ zoom: Double) {
        tabsAndParked.forEach { $0.runtime.setPageZoom(zoom, keepingReadingPosition: $0.pendingReadingRestore == nil) }
    }

    /// 允许其他应用读取网页内容：每个标签页都改。
    func setPageAccessibilityAllowed(_ allowed: Bool) {
        tabsAndParked.forEach { $0.runtime.setPageAccessibilityAllowed(allowed) }
    }

    /// 切换界面语言后：每个标签页开着的弹窗都换标题。
    func retitlePopups() {
        tabsAndParked.forEach { $0.runtime.retitlePopups() }
    }

    #if DEBUG
    /// 只给测试用（调试版才有）：把 tab 记作选中的，并让窗口把 tab 的页面当作显示着的，两边保持一致。
    /// 别的都不做：不换网页视图、不把页面状态投到窗口、不采用颜色、不聚焦、不记地址、不放回阅读位置、不写日志。
    /// 切换标签页的入口是 select(_:)；这个只用来单独验证一处规则（事件和排着的任务按所属页处理），不带切换时的那些事。
    func selectForTesting(_ tab: ChatTab) {
        precondition(holds(tab), "只能选这组里的标签页")
        _ = list.select(tab.id)
        windowController.setDisplayedPageForTesting(tab.page)
    }

    /// 只给测试用：把不选中的 tab 从这组里拿掉（列表里也关掉，不记最近关闭），再从网络状态上去掉（tabLeft(_:)）。
    /// 别的都不做：不停它的加载、不拆它的回调、不取消它排着的任务。用来验证排着的任务到点时只靠 holds 检查就不再对它起作用。
    /// 关闭标签页的收尾是 close(_:)。
    func removeForTesting(_ tab: ChatTab) {
        precondition(holds(tab) && !isSelected(tab), "只拿掉这组里不选中的标签页")
        releaseParkedTab("测试拿掉一个标签页")
        if playingBehind === tab { playingBehind = nil }
        _ = list.close(tab.id, url: nil)
        tabs.removeAll { $0 === tab }
        tabLeft(tab)
        refreshTabBar()
        onTabsChanged?()
    }
    #endif
}

/// 退出时记下的一个标签页（ChatTabs.savedTabs()）：对话地址（不含 query）和标签上的标题（没有是 nil）。
struct SavedTab: Equatable {
    let url: URL
    let title: String?
}

/// 退出时记下的标签页，selected 是选中的那一页的位置（它没记就是 nil）。
struct SavedTabs: Equatable {
    var tabs: [SavedTab]
    var selected: Int?
}
