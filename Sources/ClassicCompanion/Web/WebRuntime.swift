import AppKit
import Network
import WebKit
import CompanionCore

/// WKWebView 运行时：持久化数据存储、导航策略、弹窗、文件选择、下载与受限消息桥。
/// 本类不读取任何 Cookie / Token / 网站数据内容。
@MainActor
final class WebRuntime: NSObject {
    static let homeURL = URL(string: "https://chatgpt.com/")!

    let webView: CompanionWebView
    private let diagnostics: Diagnostics
    /// 这个运行时写的日志都经过它：建的时候给了标签页的标识，每行末尾就带上那个标签页的标签（见 TabLog）。
    /// 弹窗的导航也由这个运行时处理，写的行带的是打开弹窗的那个标签页的标签。
    let log: TabLog
    private let settings: AppSettings
    private var observations: [NSKeyValueObservation] = []
    /// 这一页开着的弹窗的窗口（createWebViewWith 开的，测试用 adoptPopupForTesting 记下的）。窗口关上（不管谁关的）时
    /// 由 tearDownPopup(_:) 拿掉；不在这里的网页视图（关掉的弹窗、不认识的）一律不给做事（见 owns(_:)）。
    private var popupWindows: [NSWindow] = []
    private let imageViewerGuard = ImageViewerGuard()

    /// 主框架 URL 变化（含 SPA pushState）
    var onURLChange: ((URL?) -> Void)?
    /// 主框架加载完成
    var onMainFrameLoaded: (() -> Void)?
    /// 主框架提交时调用，在“提示可以收起”（onLoadProblemChange(.hidden)）之前。
    var onMainFrameCommitted: (() -> Void)?
    /// 主框架加载失败
    var onLoadFailed: (() -> Void)?
    /// 网页请求隐藏窗口（Esc）
    var onEscapeRequest: (() -> Void)?
    /// 地址、能否后退或前进变了（顶部返回箭头跟着变）。
    var onHistoryChange: (() -> Void)?
    /// 这个网页视图的网页内容进程终止了：在照常重新加载之前调用。只有备用的新对话页（ChatTabs）接：它这时丢弃，不重新加载。
    /// 关闭时断开。
    var onContentProcessTerminated: (() -> Void)?
    /// 网页视图报的页面底色（underPageBackgroundColor）变了，参数是它此刻报的颜色。WebKit 只在颜色真的变了时报；
    /// 显示着的、藏着的网页视图都报。ChatTabs.wire(_:) 接到窗口，只用来让新标签页的遮挡在页面开始显示时就撤
    /// （ChatWindowController.pageDidReportColor(_:_:)）；顶部一条和窗口底色跟不跟页面颜色，仍是窗口自己观察显示着的网页视图。
    var onPageColorChange: ((NSColor?) -> Void)?
    /// 网页标题（WKWebView.title）或者网页在不在加载（isLoading）变了，参数是此刻的两样（标签栏的标题规则两样都看，
    /// TabBarRules.displayTitle）。显示着的、藏着的网页视图都报。ChatTabs.wire(_:) 接到这个标签页的标题和标签栏模型。
    /// 标题是对话内容：这里和接它的地方都不写日志、不写诊断。
    var onTitleChange: ((_ title: String?, _ isLoading: Bool) -> Void)?
    /// ⌘ 点击、⇧⌘ 点击聊天链接（3.12，规则在 ChatLinkClick）：请这个页面所在的标签页那一组在新标签页打开 url。
    /// ChatTabs.wire(_:) 接成 ChatTabs.openLink(_:from:_:)（来源就是这个标签页）。没接上（测试里单独建的运行时）：不打开，写一行。
    /// 不管打不打开，这一页的导航都已经取消（不在这一页打开，也不交给浏览器）。
    var onOpenLinkInTab: ((URL, ChatLinkClick.Opening) -> Void)?
    /// 交给默认浏览器打开（外部链接、⌘ 点击不是聊天页面的链接）。正式运行就是 NSWorkspace.shared.open；
    /// 只有测试换它：测试不能打开浏览器。
    var openInBrowser: @MainActor (URL) -> Void = { _ = NSWorkspace.shared.open($0) }
    /// 把登录等弹窗的窗口显示到前面（makeKeyAndOrderFront）。正式运行就是原来的做法；只有测试换它：测试不能显示窗口。
    var showPopupWindow: @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }
    /// 开着的弹窗的窗口在不在屏幕上：可见、没有最小化（isInFront(_:) 看它）。只有测试换它：测试里的弹窗窗口从不显示。
    var popupWindowIsOnScreen: @MainActor (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized }

    /// 加载失败、窗口里没有页面时的恢复（2026-11-11 开机白屏）。见 LoadRecovery。
    private var recovery: LoadRecovery
    private var retryTimer: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    /// 窗口里“无法连接”提示的状态。
    private(set) var loadProblem: LoadRecovery.Status = .hidden
    var onLoadProblemChange: ((LoadRecovery.Status) -> Void)?
    /// 实际发出主框架加载。正式运行是 webView.load；测试换成记录，免得真的联网。
    var loadRequest: @MainActor (URLRequest) -> Void = { _ in }
    /// 主框架是否还在加载（webView.isLoading）。测试可以替换。
    var mainFrameIsLoading: @MainActor () -> Bool = { false }
    /// 窗口里提交过页面。之前一直是空白（首次加载还没完成、失败或被取消），不靠 webView.url 判断。
    private var pageCommitted = false
    /// 最后一次由应用发出的主框架地址（只记允许重试的 https 地址）。窗口还空着时 ⌘R 重新加载它。
    private var lastRequestedURL: URL?
    /// 已经关闭（close()）。之后不再发起任何加载、不再排重试，网页的导航事件和弹窗请求都不理，回调已经断开。不会改回。
    private(set) var isClosed = false
    /// 记下过几次阅读位置，就是最近一次的编号（见 holdReadingPosition()）。测试读它看运行时自己记下过没有。
    private(set) var readingHolds = 0
    /// 排着一次定时自动重试（测试和诊断用）。
    var hasScheduledRetry: Bool { retryTimer != nil }

    /// 这个页面是不是选中的标签页（窗口显示着它）。网页的对话框和新窗口看它（见 WKUIDelegate 那一段）。
    /// ChatTabs.wire(_:) 接成“它是选中的标签页”；不接（测试里单独建的运行时）就总是 true：和只有一个页面时一样。
    var isSelectedTab: @MainActor () -> Bool = { true }
    /// 把网页的对话框真的显示出来，返回用户的回答。正式运行就是原来的做法（runAlert、runConfirm、runOpenPanel）；
    /// 只有测试换它们：测试不能弹模态框、开文件选择。只在轮到显示时调用，每个请求最多一次。
    /// 最后一个参数是这一次显示（ShownDialog）：页面在它显示着时关闭，就调用它的 dismiss（文件选择设成收起面板）。
    var presentAlert: @MainActor (_ host: String, _ message: String, _ shown: ShownDialog) async -> Void = { host, message, _ in
        WebRuntime.runAlert(host: host, message: message)
    }
    var presentConfirm: @MainActor (_ host: String, _ message: String, _ shown: ShownDialog) async -> Bool = { host, message, _ in
        WebRuntime.runConfirm(host: host, message: message)
    }
    var presentOpenPanel: @MainActor (_ allowsMultipleSelection: Bool, _ allowsDirectories: Bool,
                                      _ shown: ShownDialog) async -> [URL]? = {
        await WebRuntime.runOpenPanel(allowsMultipleSelection: $0, allowsDirectories: $1, shown: $2)
    }
    /// 排着等显示的网页对话框，按到达的先后。
    private var heldDialogs: [HeldDialog] = []
    /// 排着的里面放出来的那一个：从放出来（showHeldDialogs()）到它显示完。同一时间最多一个，后面的等它显示完再放。
    private var dialogTurn: HeldDialog?
    /// 正在显示的网页对话框（马上显示的和放出来的都算），按开始显示的先后。
    private var shownDialogs: [ShownDialog] = []
    /// 排着等显示的网页对话框有几个（测试和诊断用）。
    var heldDialogCount: Int { heldDialogs.count }
    /// 这一页的网页对话框已经按取消处理（cancelDialogs()）：之后这一页的对话框一律马上按取消回答，不显示、不排着；
    /// 已经放出来、还没显示的，醒来时也按取消回答，不再放回去排着。不会改回。
    /// 关闭（close()）一定先进入它；关闭显示着的标签页时 ChatTabs.closeTab(_:) 在切换到邻居之前就进入（用户 11-20 的裁定：
    /// 先取消旧页面的对话框请求，再处理邻居），那时这一页还没关闭。
    private(set) var dialogsCancelled = false
    /// cancelDialogs() 那一刻按取消处理的种类和个数（“提示框 1 个、文件选择 1 个”，没有就是空的），写进关闭那一行。
    private var cancelledDialogs = ""
    /// 关闭的标签页留着（park()，ChatTabs.closeTab(_:) 不马上释放它）：网页还活着，但不出声、不显示任何东西——
    /// 对话框马上按取消回答、不排着，新窗口不开，下载取消。unpark()（⇧⌘T 原样放回）改回。关闭以后不再改。
    private(set) var isParked = false
    /// 留着时停掉、放回时放开这个网页视图里的媒体（参数 true 停、false 放开）。正式运行见 suspendMedia(of:_:stillParked:)
    /// （init 里接上）；只有测试换它：测试里核对调用了没有。
    var setMediaSuspended: @MainActor (WKWebView, Bool) -> Void = { _, _ in }

    /// 消息带的东西对不对：应用自己的朗读带参数（这一块的文字；整条回答的各段、从第几段读、回答是怎么认出来的；跳到第几段），
    /// 两种朗读的速度各带一个倍数；别的消息只有类型。
    private static func hasAllowedShape(_ type: String, _ body: [String: Any]) -> Bool {
        if body.count == 1 { return true }
        switch type {
        case "speakBlock": return body.count == 2 && body["text"] is String
        case "readerStart": return body.count == 4 && body["segments"] is [String] && body["index"] is Int && body["root"] is String
        case "readerJump": return body.count == 2 && body["index"] is Int
        case "readAloudRateSet", "readerRateSet": return body.count == 2 && body["rate"] is Double
        case "readAloudSeek": return body.count == 2 && body["seconds"] is Double
        default: return false
        }
    }

    /// 消息桥白名单
    private static let allowedMessageTypes: Set<String> = Set(["escape", "readAloudStart", "readAloudRateSet", "readAloudToggle", "readAloudSeek", "composerTuck", "composerTuckIdle", "speakBlock", "speakBlockStop",
        "readerStart", "readerJump", "readerPause", "readerNext", "readerPrev", "readerRateSet", "readerStop", "readerEmpty", "readerError",
                                                                 "blurToNone", "blurToBody", "blurToField", "blurToOther"])
        .union(composerShowReasons.keys.map { "composerShow" + $0 })
    /// 滚动收起的输入框放出来的原因（页面脚本 autoHideUserScript 发的消息名的后半截），只用于日志。
    private static let composerShowReasons = ["Down": "往后读", "Bottom": "滚到底", "Edge": "鼠标到底边", "Typed": "按键", "App": "应用让它放出来"]

    /// tab：这个运行时属于哪个标签页，日志带上它的标签。正式运行由 ChatTab.make 传；不传（nil）就不带，
    /// 测试里单独建的运行时就是这样。
    init(diagnostics: Diagnostics, settings: AppSettings,
         recovery: LoadRecovery = LoadRecovery(), watchesNetwork: Bool = true, tab: TabID? = nil) {
        self.diagnostics = diagnostics
        let log = TabLog(diagnostics: diagnostics, tab: tab)
        self.log = log
        self.settings = settings
        self.recovery = recovery

        let config = WKWebViewConfiguration()
        // 持久化网站数据存储（WebKit 管理，位于 ~/Library/WebKit/<bundle id>）
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let companionWebView = CompanionWebView(frame: .zero, configuration: config)
        companionWebView.blockAccessibility = !settings.allowPageAccessibility
        companionWebView.onAccessibilityRequest = { [log] request, allowed in
            log("ax", "首次收到无障碍请求 \(request) 放行=\(allowed)")
        }
        companionWebView.readFromHereAllowed = { [settings] in settings.webEnhancements }
        log("ax", "允许其他应用读取网页内容=\(settings.allowPageAccessibility) VoiceOver=\(NSWorkspace.shared.isVoiceOverEnabled)")
        webView = companionWebView
        super.init()
        loadRequest = { [weak self] request in _ = self?.webView.load(request) }
        mainFrameIsLoading = { [weak self] in self?.webView.isLoading ?? false }
        setMediaSuspended = { [weak self] web, suspended in
            WebRuntime.suspendMedia(of: web, suspended) { self?.isParked == true }
        }
        if watchesNetwork { startNetworkMonitor() }

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.pageZoom = settings.pageZoom
        // Safari Web Inspector 只在开发版打开。发布版关闭：Safari 开发菜单不能连上已登录的 ChatGPT 页面
        // （发布回归 2026-11-08，用户选“收起两项”）。装好后看诊断日志里的“网页检查器”。
        #if DEBUG
        webView.isInspectable = true
        #else
        webView.isInspectable = false
        #endif
        log("web", "网页检查器：\(webView.isInspectable ? "开" : "关")")
        // 不设 underPageBackgroundColor：设了就固定住，WebKit 不再报出页面底色，顶部一条的浅深色就跟不上 ChatGPT（0044 实测）。
        // 它也不是切换时那块空白的来源（2309 排查：改成红色，空白不变）。

        diagnostics.dataStoreIsPersistent = config.websiteDataStore.isPersistent
        // 不设置 customUserAgent：不伪造浏览器身份。读回来时已经关闭（新标签页建好马上关了）就不写诊断。
        // 不受“网页增强”开关控制：只读 WebKit 自己的浏览器标识（和每个请求头里发给网站的 User-Agent 一样），不读网页内容，
        // 只进诊断报告的“User-Agent”一行。没指定世界，跑在页面世界；它不装任何东西，放到隔离世界读到的也一样。
        webView.evaluateJavaScript("navigator.userAgent") { [weak self] value, _ in
            MainActor.assumeIsolated {
                if let self, !self.isClosed, let ua = value as? String { self.diagnostics.userAgent = ua }
            }
        }

        // 消息桥只在隔离世界注册：网页自身脚本无法向其发送消息
        config.userContentController.add(WeakMessageHandler(self), contentWorld: .defaultClient, name: "cc")
        applyEnhancementScripts()

        observations.append(webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.onURLChange?(webView.url)
                self?.onHistoryChange?()
            }
        })
        observations.append(webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.onHistoryChange?() }
        })
        observations.append(webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.onHistoryChange?() }
        })
        observations.append(webView.observe(\.underPageBackgroundColor) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.onPageColorChange?(webView.underPageBackgroundColor) }
        })
        observations.append(webView.observe(\.title) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.onTitleChange?(webView.title, webView.isLoading) }
        })
        observations.append(webView.observe(\.isLoading) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.onTitleChange?(webView.title, webView.isLoading) }
        })
    }

    /// 网页增强开着时注入的一段脚本：在哪个世界、什么时候注入。
    struct EnhancementScript {
        enum World {
            /// WKContentWorld.defaultClient（隔离世界）：和网页共享 DOM，网页自己的脚本看不到、改不了这里的变量和函数。
            case isolated
            /// WKContentWorld.page（页面世界）：和网页自己的脚本在同一个环境里，网页看得见、也改得了这里装的东西。
            case page
        }
        let source: String
        let injectionTime: WKUserScriptInjectionTime
        let world: World

        var contentWorld: WKContentWorld { world == .page ? .page : .defaultClient }
        /// 真正注入的那一份：source 外面包上 onlyOnChatGPT(_:)。
        var injectedSource: String { EnhancementScript.onlyOnChatGPT(source) }

        /// 网页增强脚本只在 ChatGPT 主站的页面上做事：外面包一层判断，页面的 origin 不是 https://chatgpt.com 时整段不执行
        /// （不加监听、不换 prototype 和全局函数、不加样式和按钮、不往应用发消息）。登记的用户脚本、applyEnhancementScripts() 里
        /// 马上执行的、ensureEscapeScript() 加载完成后再注入的，都用包好的这一份。和 codeFontUserScript 里原来的判断一样比 origin，
        /// 不比主机名后缀：chatgpt.com 的子域名、auth.openai.com、Google / Apple / Microsoft 等登录页都不算。
        /// 这些脚本都是一整个 (() => { … })()，包进 if 的块里意思不变；后面接着的表达式（ensureEscapeScript 的就位检查）照常返回。
        static func onlyOnChatGPT(_ source: String) -> String {
            "if (location.origin === 'https://chatgpt.com') {\n" + source + "\n}"
        }
    }

    /// 网页增强开着时注入的脚本，按注入顺序（applyEnhancementScripts() 只注入这些）。全部只注入主框架。
    /// 每段都只在 origin 是 https://chatgpt.com 的页面上做事（注入的是 injectedSource，见 EnhancementScript.onlyOnChatGPT(_:)）：
    /// 标签页里打开的登录页、登录弹窗（和这一页共用脚本登记，也注入）、别的网站和 chatgpt.com 的子域名上注入了也整段不执行。
    /// 那些页面上原生仍会在网页里跑的几样，见 AdapterScripts.swift 文件头。
    /// 页面世界只有朗读播放器的两段（readAloudCleanStart、readAloudReleaseMediaKey）：官方页面朗读用的 audio 不在文档里，
    /// 隔离世界找不到它；要接住页面自己对它调用的 play()、pause()，只能在页面世界里换掉 HTMLMediaElement.prototype 上的方法
    /// （隔离世界里的 prototype 是另一份，换了页面也不用）。
    /// 它们认播放器靠的是特征，不认“朗读”本身，页面上别的符合特征的 audio 也会被管到：
    /// - readAloudReleaseMediaKey：调用 play() 时不在文档里的 audio（页面里普通的 new Audio() 也算）。播完或页面自己停止时
    ///   把它静音，下次播放前恢复；不是页面调用 pause() 引起的暂停不让页面看到。文档里的 audio 和所有 video 不碰。
    ///   最近播放的那个还按应用的朗读速度设播放速度，并照应用的意思暂停、继续、前后跳（只在已经收到的声音里）、给应用自己的
    ///   朗读让路（Symbol.for 的 cc.readAloudRate、cc.readAloudToggle、cc.readAloudSeek、cc.readAloudHold；应用只传一个数字或固定的词）；
    ///   在 html 上记 data-cc-read-aloud（playing / paused）给控制条看，网页也看得见。
    /// - readAloudCleanStart：来源是 MediaSource 地址、还没开始、还不能播的 audio。它的 play() 最多推迟 8 秒，等到能播。
    ///   为了认出这种地址，它还包住了 URL.createObjectURL / revokeObjectURL，只记 MediaSource 的地址字符串（最多 50 个）。
    /// 改的是开始播放的时机、静音、系统暂停让不让页面看到、播放速度和播放位置。不读正文和音频内容，不发请求；页面世界里没有消息桥
    /// （只在隔离世界注册，见 init），它们也不往原生发任何东西。
    /// 还原（关掉网页增强）换回原来的 play()、pause() 和 URL 那两个函数，速度改回 1 倍，但已经管过的 audio 上的事件监听留到这个元素被丢弃
    /// 或页面重新加载：暂停和播完的监听不再做事；播放的监听还会在下次播放时把这段脚本自己静音过的那个 audio 的静音去掉，
    /// 免得它一直没有声音。正在等着能播的 play() 照常等完。还在播的那个 audio 记在 window[Symbol.for('cc.readAloudLast')] 上
    /// （网页看得见），再打开网页增强时接回来。
    /// 隔离世界的 speakBlockUserScript 是唯一把网页正文交给应用的：用户点它的朗读按钮或右键菜单“从这里朗读”时，
    /// 把读的那部分文字用 readerStart 消息交给应用的系统语音（BlockSpeaker）。
    /// 改这张表里的世界时，同步 AdapterScripts.swift 文件头和 docs/review.md（EnhancementScriptWorldTests 核对）。
    static let enhancementScripts: [EnhancementScript] = [
        // 此脚本还负责输入法 Esc 和光标保护，不随“Esc 隐藏窗口”开关停用；是否隐藏由原生 escape 消息处理时判断。
        EnhancementScript(source: AdapterScripts.escapeUserScript, injectionTime: .atDocumentEnd, world: .isolated),
        EnhancementScript(source: AdapterScripts.quickHideUserScript, injectionTime: .atDocumentEnd, world: .isolated),
        EnhancementScript(source: AdapterScripts.codeFontUserScript, injectionTime: .atDocumentEnd, world: .isolated),
        EnhancementScript(source: AdapterScripts.readAloudStartUserScript, injectionTime: .atDocumentEnd, world: .isolated),
        EnhancementScript(source: AdapterScripts.readAloudCleanStartUserScript, injectionTime: .atDocumentStart, world: .page),
        EnhancementScript(source: AdapterScripts.readAloudReleaseMediaKeyUserScript, injectionTime: .atDocumentStart, world: .page),
        EnhancementScript(source: AdapterScripts.autoHideUserScript, injectionTime: .atDocumentEnd, world: .isolated),
        EnhancementScript(source: AdapterScripts.speakBlockUserScript, injectionTime: .atDocumentEnd, world: .isolated),
        // 折叠回答：和朗读的三段一样，开着时重新套用不重装（它记着哪几条折叠了），只在关掉网页增强时还原。
        EnhancementScript(source: AdapterScripts.collapseAnswerUserScript, injectionTime: .atDocumentEnd, world: .isolated),
    ]

    /// 根据设置注入或移除网页增强脚本（下次页面加载生效）。
    /// 开头的还原只调用这些脚本自己留下的还原函数，没有就什么都不做（removeInstalledEnhancements(from:readAloudToo:)）。
    /// 开着时只还原不是朗读的四段再重装；朗读的三段（speakBlockUserScript 和页面世界的朗读播放器两段）只在关掉网页增强时还原。
    /// 这一页开着的弹窗（登录等）用的是 WebKit 交来的配置，和这一页共用同一份脚本登记，加载时也装了这些脚本：
    /// 网页增强关着时，弹窗里已经装上的也一并还原（朗读的三段也是）。开着时不动弹窗（它加载时已经装好，再打开的弹窗照登记注入）。
    /// 应用自己的朗读（BlockSpeaker）只会属于这一页：弹窗发来的消息一律不收（userContentController 只认 message.webView === webView），
    /// 所以关掉时只对这一页调 BlockSpeaker.stop(ifFor:)，弹窗没有可停的。
    func applyEnhancementScripts() {
        let ucc = webView.configuration.userContentController
        ucc.removeAllUserScripts()
        guard settings.webEnhancements else {
            // 控制条要拿掉了：这一页应用自己的朗读一起停，不然没有地方暂停、停止。排在还原前面：停的时候还要告诉控制条和让路的播放器。
            BlockSpeaker.shared.stop(ifFor: webView)
            Self.removeInstalledEnhancements(from: webView, readAloudToo: true)
            popupWindows.compactMap { $0.contentView as? WKWebView }.forEach { Self.removeInstalledEnhancements(from: $0, readAloudToo: true) }
            return
        }
        Self.removeInstalledEnhancements(from: webView, readAloudToo: false)
        for script in Self.enhancementScripts {
            ucc.addUserScript(WKUserScript(source: script.injectedSource, injectionTime: script.injectionTime,
                                           forMainFrameOnly: true, in: script.contentWorld))
        }
        // 已加载的页面立即生效（不是 https://chatgpt.com 的页面上什么都不做，见 onlyOnChatGPT(_:)；朗读的三段已经装着时是空操作：脚本自己认得已经装过）
        for script in Self.enhancementScripts {
            webView.evaluateJavaScript(script.injectedSource, in: nil, in: script.contentWorld) { _ in }
        }
        // 控制条在 speakBlockUserScript 里：装好以后再把官方朗读的速度告诉它。
        applyReadAloudRate()
    }

    /// 把一个网页视图里已经装上的网页增强脚本还原（各脚本自己留下的还原函数；没有装过就什么都不做）。
    /// readAloudToo：朗读的三段和折叠回答也还原。只在关掉网页增强时这样：朗读的三段记着正在读什么、正在播的是哪个播放器、让路的是哪个，
    /// 折叠回答记着哪几条折叠了；开着的时候重装（比如换了“Esc 隐藏窗口”）会把这些丢掉——控制条和高亮没了、调过的速度退回 1 倍、
    /// 折叠的回答全部展开。
    private static func removeInstalledEnhancements(from webView: WKWebView, readAloudToo: Bool) {
        // Remove the installed listener too when enhancements are disabled.
        webView.evaluateJavaScript("window.__ccRemoveEscape?.(); window.__ccRemoveQuickHide?.(); window.__ccRemoveCodeFont?.(); window.__ccRemoveAutoHide?.()", in: nil, in: .defaultClient) { _ in }
        guard readAloudToo else { return }
        webView.evaluateJavaScript("window.__ccRemoveSpeakBlock?.(); window.__ccRemoveCollapse?.()", in: nil, in: .defaultClient) { _ in }
        // 后装的先还原：它包在“从头出声”的 play() 外面。
        webView.evaluateJavaScript("window[Symbol.for('cc.readAloudReleaseMediaKey')]?.(); window[Symbol.for('cc.readAloudCleanStart')]?.()", in: nil, in: .page) { _ in }
    }

    /// 朗读刚开始的这段时间（#11）：窗口被别的窗口完全挡住时，网页仍算可见，还没出声的播放不会被 WebKit 暂停。
    /// 到时间改回去。只管“被挡住”；窗口收起（⌥Space）和切到别的标签页不在这里。
    /// 用的是 WKWebView 没有公开的开关，系统里没有它时什么都不做，朗读和以前一样。
    private var coveredVisibilityReset: DispatchWorkItem?
    /// 朗读刚开始、还在保持可见的时间里：到什么时候为止。切到别的标签页时窗口拿它决定这一页先不藏起
    /// （ChatWindowController.display）。不在这段时间里是 nil。
    private(set) var keepVisibleUntil: Date?
    /// 窗口问：webView 这一页还要保持可见多少秒。不在保持可见的时间里是 nil。运行时在这里登记自己（不持有）。
    private static let runtimes = NSMapTable<WKWebView, WebRuntime>.weakToWeakObjects()

    /// 官方朗读的播放速度（用户 12-07；文件菜单里选）。存在本机设置里，所有标签页共用。
    static let readAloudRates: [Double] = [1, 1.25, 1.5, 1.75, 2]
    static let readAloudRateRange: ClosedRange<Double> = 0.5...3
    /// 0.05 倍一格。
    static func readAloudRateRounded(_ rate: Double) -> Double { (rate * 20).rounded() / 20 }
    static var readAloudRate: Double {
        get {
            let saved = UserDefaults.standard.double(forKey: "readAloudRate")
            return readAloudRateRange.contains(saved) ? readAloudRateRounded(saved) : 1
        }
        set {
            guard readAloudRateRange.contains(newValue) else { return }
            UserDefaults.standard.set(readAloudRateRounded(newValue), forKey: "readAloudRate")
            for case let runtime as WebRuntime in runtimes.objectEnumerator()?.allObjects ?? [] { runtime.applyReadAloudRate() }
        }
    }

    static func readAloudRateTitle(_ rate: Double) -> String {
        (rate == rate.rounded() ? String(Int(rate)) : String(readAloudRateRounded(rate))) + "×"
    }

    /// 把现在的朗读速度告诉这一页的脚本（页面每次加载完也告诉一次）。只对 https://chatgpt.com 的页面：
    /// 收这个数字的两个函数是增强脚本装的，别的网站上没有；页面世界里那个名字别的网站自己可以占，不往那里传。
    func applyReadAloudRate() {
        guard settings.webEnhancements else { return }
        guard let url = webView.url, url.scheme == "https", url.host == "chatgpt.com" else { return }
        webView.evaluateJavaScript("window.__ccReadAloudSpeed?.('\(Self.readAloudRateTitle(Self.readAloudRate))', \(Self.readAloudRate))", in: nil, in: .defaultClient) { _ in }
        webView.evaluateJavaScript("window[Symbol.for('cc.readAloudRate')]?.(\(Self.readAloudRate))", in: nil, in: .page) { _ in }
    }
    static func keepVisibleRemaining(for webView: WKWebView) -> TimeInterval? {
        guard let until = runtimes.object(forKey: webView)?.keepVisibleUntil else { return nil }
        let left = until.timeIntervalSinceNow
        return left > 0 ? left : nil
    }
    static let keepVisibleSeconds: TimeInterval = 15

    private func keepVisibleWhileCovered() {
        Self.runtimes.setObject(self, forKey: webView)
        guard Self.setOcclusionDetection(false, on: webView) else {
            log("media", "朗读开始：这个系统没有遮挡判断的开关，没有处理")
            return
        }
        log("media", "朗读开始：\(Int(Self.keepVisibleSeconds)) 秒内被挡住也算可见")
        coveredVisibilityReset?.cancel()
        keepVisibleUntil = Date().addingTimeInterval(Self.keepVisibleSeconds)
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.keepVisibleUntil = nil
            _ = Self.setOcclusionDetection(true, on: self.webView)
            self.log("media", "朗读开始的保持可见已结束")
        }
        coveredVisibilityReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepVisibleSeconds, execute: reset)
    }

    /// 返回 false：这个系统的 WKWebView 没有这个开关。
    static func setOcclusionDetection(_ enabled: Bool, on webView: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard webView.responds(to: selector), let imp = webView.method(for: selector) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Setter.self)(webView, selector, enabled)
        return true
    }

    /// 0217 实测：真实页面中 Esc 脚本不存在（探针 esc=null）。atDocumentEnd 用户脚本可能错过替换脚本时已在进行的加载
    /// （启动和模式切换都会重装脚本）。每次主框架加载完成后再注入一次（脚本可重复注入），并记录是否就位；失败只记脚本自身的异常。
    /// 结果回来时已经关闭就不记（关闭以后这个运行时什么都不写）。
    /// 和登记的脚本一样包上 EnhancementScript.onlyOnChatGPT(_:)：不是 https://chatgpt.com 的页面上不装，日志记“就位=false”。
    private func ensureEscapeScript() {
        guard settings.webEnhancements else { return }
        // 小窗藏按钮的样式同理：每次加载完成后再注入一次（可重复注入）。
        webView.evaluateJavaScript(EnhancementScript.onlyOnChatGPT(AdapterScripts.quickHideUserScript)
                                   + "\n!!document.getElementById('cc-quick-hide')",
                                   in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                if case .success(let value) = result { self.log("esc", "小窗藏按钮样式就位=\((value as? Bool) == true)") }
            }
        }
        webView.evaluateJavaScript(EnhancementScript.onlyOnChatGPT(AdapterScripts.escapeUserScript) + "\ntypeof window.__ccRemoveEscape",
                                   in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                switch result {
                case .success(let value):
                    self.log("esc", "Esc 脚本就位=\((value as? String) == "function")")
                case .failure(let error):
                    let e = error as NSError
                    let message = (e.userInfo["WKJavaScriptExceptionMessage"] as? String).map { String($0.prefix(120)) } ?? "-"
                    self.log("esc", "Esc 脚本注入失败 \(e.domain)#\(e.code) \(message)")
                }
            }
        }
    }

    /// 改页面缩放（已经是这个缩放时什么都不做）。keepingReadingPosition：改之前记下阅读位置、改完马上放回（原来的做法）；
    /// 为 false 时只改缩放，不碰网页里记下的阅读位置——这一页留着一次等它再显示并排好版时放回的（见 ChatTabs.setPageZoom(_:)）。
    func setPageZoom(_ zoom: Double, keepingReadingPosition: Bool = true) {
        guard webView.pageZoom != zoom else { return }
        let hold = keepingReadingPosition ? holdReadingPosition() : nil
        webView.pageZoom = zoom
        if let hold { restoreReadingPosition(hold) }
        log("zoom", "页面缩放 \(Int(zoom * 100))%")
    }

    /// 排版变化前记下正在读的内容，变化后放回原处。
    /// 切模式前留下当前画面。不等下一次屏幕更新：网页忙的时候也要马上拿到。
    func snapshotPage(_ done: @escaping @MainActor (NSImage?) -> Void) {
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        webView.takeSnapshot(with: config) { image, _ in
            MainActor.assumeIsolated { done(image) }
        }
    }

    /// 网页已经改成目标大小后调用，画好时回调。没有回调的情况由调用方的时限兜底。
    /// 画好时已经关闭（或运行时已经释放）：不写分段那一行，照样回调（窗口按那一次的身份核对，不会再做事）。
    /// 不受“网页增强”开关控制：切换窗口大小、模式靠它等网页排好版。脚本只读窗口宽度和帧时间；放回阅读位置（__ccReadingHold）、
    /// 读滚动区的数值（__ccScroll）用的是网页增强脚本装的函数，没有就跳过。开关一直关着时网页里没有它们；
    /// 页面加载以后才关掉的，__ccReadingHold 马上卸掉，__ccScroll 留到这一页重新加载为止（只返回几个数字）。
    func prepareLayout(size: NSSize, done: @escaping @MainActor () -> Void) {
        prepareLayout(size: size) { _ in done() }
    }

    /// 同上，回调带上网页里的脚本做完了没有（false：脚本出错——页面正在换、网页内容进程没了；或者已经关闭）。
    func prepareLayout(size: NSSize, result done: @escaping @MainActor (Bool) -> Void) {
        let width = Self.cssWidth(points: size.width, zoom: webView.pageZoom)
        let started = Date()
        webView.callAsyncJavaScript(AdapterScripts.layoutReadyScript, arguments: ["width": width], in: nil, in: .defaultClient) { [weak self, log] result in
            // 共计减去三段，是脚本开始之前的等待（网页忙或消息排队）。
            if self?.isClosed == false, case .success(let value) = result, let steps = value as? [String: Any] {
                let ms = { (key: String) in (steps[key] as? NSNumber)?.intValue ?? -1 }
                log("window", "网页排版分段：共 \(Int(Date().timeIntervalSince(started) * 1000))ms 到宽度 \(ms("match"))ms "
                                + "排版 \(ms("layout"))ms 放回 \(ms("restore"))ms 可滚动高度 \(ms("height"))")
                done(true)
            } else {
                done(false)
            }
        }
    }

    /// 网页视图 view 画好下一帧时调用 done（网页里等两次 requestAnimationFrame，AdapterScripts.paintedScript）。
    /// 切换标签页时窗口先把换上来的放在下面、等它画好再换上来（ChatWindowController.onAwaitPaint）。
    /// 脚本出错（没有页面、网页内容进程没了）也马上调用；网页一直不画（藏着、很忙）就不调用，由窗口的时限兜底。
    /// 不读网页内容，不写日志。不受“网页增强”开关控制：切换标签页靠它。
    static func awaitPaint(of view: WKWebView, _ done: @escaping @MainActor () -> Void) {
        view.callAsyncJavaScript(AdapterScripts.paintedScript, arguments: [:], in: nil, in: .defaultClient) { _ in done() }
    }

    nonisolated static func cssWidth(points: CGFloat, zoom: Double) -> Int {
        Int((points / zoom).rounded())
    }

    /// 网页里记下正在读的内容（AdapterScripts 里的 __ccReadingHold），返回这一次的编号：之后按编号放回
    /// （restoreReadingPosition(_:confirmingContinuation:)）或丢弃（discardReadingPosition(_:)），只动这一次记下的。
    /// 编号在这个运行时里从 1 起往上数，不重复。关闭以后不碰网页（编号照发，网页里什么都没记下）。
    /// 记下、放回、丢弃都不看“网页增强”开关：__ccReadingHold 是网页增强脚本（escapeUserScript）装的，关着时网页里没有它，
    /// 这几次调用什么都不做。
    @discardableResult
    func holdReadingPosition() -> Int {
        readingHolds += 1
        let token = readingHolds
        guard !isClosed else { return token }
        webView.evaluateJavaScript("window.__ccReadingHold?.save(\(token)); 0", in: nil, in: .defaultClient) { _ in }
        return token
    }

    /// 放回编号 token 那一次记下的阅读位置。
    /// confirmingContinuation：新对话页拿到对话地址时（ReadingContinuity 的 confirmOnPage），先让网页确认记下时看着的
    /// 那段对话还在原处，确认不了网页就丢掉这一次、不放回。确认的结果写一行日志（只有结果，没有内容）。
    /// 关闭以后什么都不做（不碰网页、不写日志）。
    func restoreReadingPosition(_ token: Int, confirmingContinuation: Bool = false) {
        guard !isClosed else { return }
        guard confirmingContinuation else {
            webView.evaluateJavaScript("window.__ccReadingHold?.restore(\(token)); 0", in: nil, in: .defaultClient) { _ in }
            return
        }
        webView.evaluateJavaScript("window.__ccReadingHold?.restore(\(token), true) ?? 'none'",
                                   in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                self.log("reading", Self.confirmationLine((try? result.get()) as? String))
            }
        }
    }

    /// 丢掉编号 token 那一次记下的阅读位置（它已不属于这一页现在显示的内容）：网页里不再留着，之后再记下也不会沿用它。
    /// 同一份记录被更新的编号沿用着时，只去掉这一个编号，不动更新的。关闭以后什么都不做。
    func discardReadingPosition(_ token: Int) {
        guard !isClosed else { return }
        webView.evaluateJavaScript("window.__ccReadingHold?.discard(\(token)); 0", in: nil, in: .defaultClient) { _ in }
    }

    /// 网页确认的结果（__ccReadingHold.restore(编号, true) 的返回值）写成的日志。
    nonisolated static func confirmationLine(_ result: String?) -> String {
        switch result {
        case "restored": "阅读位置：网页确认记下时看着的那段对话还在，放回"
        case "unconfirmed": "阅读位置：网页确认不了还是同一段对话，丢弃"
        default: "阅读位置：网页里已经没有这次记下的位置"
        }
    }

    func setPageAccessibilityAllowed(_ allowed: Bool) {
        webView.blockAccessibility = !allowed
        log("ax", "允许其他应用读取网页内容=\(allowed)")
    }

    /// 应用发出主框架加载都经过这里（启动、自动重试、网络恢复、窗口显示后、⌘R 有失败地址时、新对话，
    /// 和新标签页的第一次加载：新增、重新打开、⌘ 点击链接）。关闭以后什么都不发。
    func load(_ url: URL) {
        guard !isClosed else { return }
        log("nav", "加载 \(Redactor.describe(url))")
        if LoadRecovery.isRetryable(url) { lastRequestedURL = url }
        loadRequest(URLRequest(url: url))
    }

    func newChat() {
        load(Self.homeURL)
    }

    /// WebKit 媒体（GPU）进程的名字；结束进程前用它核对 pid 确实是媒体进程。
    static let mediaProcessName = "com.apple.WebKit.GPU"

    /// 结束这个应用自己的 WebKit 媒体进程，WebKit 会马上另起一个；页面不重新加载，正在播放的声音会停。
    /// 用途：应用运行期间音频输出设备变过以后，媒体进程可能一直往旧设备送声音（issue #16），重启整个应用能恢复。
    /// 2026-11-23 在独立的测试程序里试过：结束后 2 秒内新进程起来，之后播放正常，网页内容进程不受影响。
    /// 这一步能不能清掉“停在旧设备上”的状态还没有在故障现场验证过。
    /// 媒体进程的 pid 来自 WKWebView 的非公开属性；取不到、或 pid 对不上媒体进程的名字时什么都不做，返回 false。
    @discardableResult
    func restartMediaProcess() -> Bool {
        guard let pid = Self.mediaProcessID(of: webView) else {
            log("media", "重启音频：找不到媒体进程，没有操作")
            return false
        }
        guard kill(pid, SIGKILL) == 0 else {
            log("media", "重启音频：结束媒体进程失败 errno \(errno)")
            return false
        }
        log("media", "重启音频：已结束媒体进程 \(pid)，等 WebKit 重新启动")
        return true
    }

    /// 网页视图的媒体进程 pid；没有媒体进程、系统不提供这个属性、或 pid 不是媒体进程时为 nil。
    static func mediaProcessID(of webView: WKWebView) -> pid_t? {
        let key = "_gpuProcessIdentifier"
        guard webView.responds(to: Selector(key)),
              let pid = (webView.value(forKey: key) as? NSNumber)?.int32Value,
              isMediaProcess(pid: pid, name: processName(pid)) else { return nil }
        return pid
    }

    /// 只认 pid 有效、不是自己、名字是 WebKit 媒体进程的情况。
    static func isMediaProcess(pid: pid_t, name: String?) -> Bool {
        pid > 1 && pid != getpid() && name == mediaProcessName
    }

    private static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// ⌘R、窗口里的“重新加载”、网页内容进程终止后都走这里。
    /// 窗口里没有页面时 reload() 不会重新请求（2026-11-11 实测），所以显式 load：有失败地址就加载它；
    /// 首次加载还没完成或被取消时，重新加载最后请求的地址。关闭以后什么都不做（它也会直接 webView.reload()，不只经过 load）。
    func reload() {
        guard !isClosed else { return }
        if let url = recovery.manualReload() {
            retryTimer?.cancel()
            retryTimer = nil
            log("nav", "重新加载失败的地址")
            load(url)
            publishLoadProblem()
            return
        }
        if !pageCommitted, let url = lastRequestedURL {
            log("nav", "还没有页面，重新加载请求的地址")
            load(url)
            return
        }
        webView.stopLoading()
        webView.reload()
    }

    /// 窗口从隐藏唤醒、或已可见的窗口被叫到前面时：页面还没加载成功、还在等自动重试，就提前试一次（算一次自动重试）。
    /// 切换小窗／完整窗口不算：用户没有离开，来回切几次也不该把次数用完。
    func windowShown(_ kind: Diagnostics.ShowKind = .wake) {
        guard kind != .modeSwitch else { return }
        handle(recovery.windowShown(), trigger: "窗口显示")
    }

    /// 只有从断网变成在线才触发重试；断网期间不发请求。关闭以后不理（不记日志、不重试）：
    /// 正式运行时关闭时也从共用的网络状态上去掉了（ChatTabs.close），这里是运行时自己的规则。
    func networkChanged(online: Bool) {
        guard !isClosed else { return }
        if online != recovery.online { log("net", online ? "网络可用" : "网络不可用") }
        handle(recovery.networkChanged(online: online), trigger: "网络恢复")
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            MainActor.assumeIsolated { self?.networkChanged(online: online) }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
    }

    private func retryTimerFired() {
        retryTimer = nil
        handle(recovery.retryTimerFired(), trigger: "定时")
    }

    /// 同一时间最多一个定时器：排新的或马上重试时，先取消旧的。
    /// 关闭以后不重试、不排定时器、不改提示（窗口显示后、定时器、加载失败和取消都经过这里）。
    private func handle(_ action: LoadRecovery.Action, trigger: String) {
        guard !isClosed else { return }
        switch action {
        case .none:
            break
        case .retry(let url):
            retryTimer?.cancel()
            retryTimer = nil
            log("nav", "自动重试（\(trigger)）第 \(recovery.autoRetries) 次")
            load(url)
        case .schedule(let delay):
            retryTimer?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.retryTimerFired() }
            }
            retryTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            log("nav", "\(String(format: "%g", delay)) 秒后自动重试")
        }
        publishLoadProblem()
    }

    /// 窗口里有页面了（主框架已提交或加载完成）：收起提示，取消排着的重试。
    private func pageArrived() {
        pageCommitted = true
        retryTimer?.cancel()
        retryTimer = nil
        recovery.loadSucceeded()
        publishLoadProblem()
    }

    private func publishLoadProblem() {
        let status = recovery.status
        guard status != loadProblem else { return }
        loadProblem = status
        log("nav", "无法连接提示：\(status)")
        onLoadProblemChange?(status)
    }

    /// 外部链接（不在应用里打开的地址）交给默认浏览器——只在发出它的网页视图 webView 在前面（isInFront(_:)）时。
    /// 不在前面：不交给浏览器，写一行（地址经 Redactor，带标签），调用方照样取消这次导航、不给新窗口。不显示的标签页的网页
    /// 自己跳到外部地址、window.open 外部地址，不会在用户看着别的标签页时突然打开浏览器、把浏览器放到前面。
    /// 选中的标签页（和没接上标签页的运行时，isSelectedTab 总是 true）照原来交给浏览器。
    /// 不显示的标签页的网页什么时候真的这样做（网页自己的跳转、脚本、计时器）这里测不到：真的触发要在 M1 的屏幕检查上看。
    private func openExternally(_ url: URL, from webView: WKWebView) {
        guard isInFront(webView) else {
            let source = webView === self.webView ? "不显示的标签页"
                : owns(webView) ? "不显示的标签页的弹窗（窗口不在屏幕上）" : "关掉的弹窗或不认识的网页视图"
            log("nav", "\(source)要把外部链接交给默认浏览器：不交，取消：\(Redactor.describe(url))")
            return
        }
        log("nav", "外部链接交给默认浏览器：\(Redactor.describe(url))")
        openInBrowser(url)
    }

    /// 发出请求的网页视图 webView 现在是不是在用户眼前（外部链接交不交给浏览器看它）：
    /// - 这一页自己的网页视图：这一页是选中的标签页（isSelectedTab；没接上的运行时总是 true）。
    /// - 这一页开着的弹窗，窗口在屏幕上（popupWindowIsOnScreen）：是。弹窗是自己的窗口，切换标签页时不藏起来，
    ///   用户可能正在用它（比如点登录页上的条款链接），所以不跟着标签页选不选中。
    /// - 这一页开着的弹窗，窗口不在屏幕上（藏起、最小化，还没关）：和这一页一样（isSelectedTab）。
    /// - 别的（窗口已经关上的弹窗、不认识的网页视图）：不是，不管这一页选不选中（owns(_:)）。
    private func isInFront(_ webView: WKWebView) -> Bool {
        if webView === self.webView { return isSelectedTab() }
        guard let window = popupWindow(of: webView) else { return false }
        return popupWindowIsOnScreen(window) || isSelectedTab()
    }

    /// 网页发起的下载（下载链接、显示不了的文件）给不给做：和外部链接一样，只在发出它的网页视图在前面（isInFront(_:)）时。
    /// 留着的标签页、不显示的标签页（和它窗口不在屏幕上的弹窗）：取消，写一行（不带地址和文件名）。不然不显示的标签页的网页
    /// 能在用户看着别的标签页时往“下载”文件夹里写文件（2026-12-21 复查）。右键菜单的下载是用户在眼前的页面上点的，不走这里。
    /// 代价：点了下载马上切到别的标签页，下载还没开始的话会被取消，要回到那一页再点一次。
    func mayDownload(from webView: WKWebView) -> Bool {
        if isParked {
            log("download", "留着的标签页要下载：取消")
            return false
        }
        guard isInFront(webView) else {
            log("download", "不显示的标签页要下载：取消")
            return false
        }
        return true
    }

    /// webView 是不是这一页开着的弹窗的网页视图，并且弹窗的窗口在屏幕上（popupWindowIsOnScreen）。这一页自己的网页视图不是。
    private func isPopupOnScreen(_ webView: WKWebView) -> Bool {
        popupWindow(of: webView).map(popupWindowIsOnScreen) ?? false
    }

    /// webView 是这一页开着的哪个弹窗的网页视图；不是（这一页自己的、窗口已经关上的弹窗的、不认识的）就是 nil。
    private func popupWindow(of webView: WKWebView) -> NSWindow? {
        guard webView !== self.webView else { return nil }
        return popupWindows.first { $0.contentView === webView }
    }

    /// webView 是这一页的：自己的网页视图，或者开着的弹窗的（窗口还没关上，在不在屏幕上都算）。
    /// 不是的（窗口关上以后的弹窗、不认识的网页视图）发来的请求一律不给做：导航取消、不给新窗口、对话框不显示按取消回答、
    /// 外部链接不交给浏览器、内容进程终止时不重新加载。窗口关上以后代理留着（tearDownPopup(_:)）：还活着的网页视图的请求到这里，由这条规则拒绝。
    private func owns(_ webView: WKWebView) -> Bool {
        webView === self.webView || popupWindow(of: webView) != nil
    }

    /// 这次导航是不是在新标签页打开的 ⌘ 点击（3.12）：是这个页面自己的网页视图（不是它开的弹窗：弹窗里的 ⌘ 点击照原来交给
    /// 浏览器），并且 ChatLinkClick 说是（点链接、按着 ⌘、聊天页面；⇧ 决定切不切过去）。不是就是 nil，照原来的路走。
    private func tabOpening(for action: WKNavigationAction, in webView: WKWebView) -> ChatLinkClick.Opening? {
        guard webView === self.webView else { return nil }
        let flags = action.modifierFlags
        return ChatLinkClick.opening(url: action.request.url, linkActivated: action.navigationType == .linkActivated,
                                     command: flags.contains(.command), shift: flags.contains(.shift))
    }

    /// 在新标签页打开 url：交给标签页那一组（onOpenLinkInTab）。打不打开、放在哪由它定，这里不写日志（它写 [tabs] 那一行，
    /// 没有地址）。没接上：不打开，写一行（没有地址）。调用方之后取消这一页的导航（或不给新窗口）。
    private func openInTab(_ url: URL, _ opening: ChatLinkClick.Opening) {
        guard let onOpenLinkInTab else {
            log("nav", "⌘ 点击的聊天链接：没有接上标签页，不打开")
            return
        }
        onOpenLinkInTab(url, opening)
    }

    // MARK: - 留着（关闭的标签页还没释放）

    /// 关闭的标签页留着（ChatTabs.closeTab(_:)，最多 TabList.closedTabKeepSeconds 秒）：网页不释放，但不出声、不弹出东西。
    /// 1. 开着的弹窗（登录、看图）都拆掉再关窗口，和关闭时一样（tearDownPopup(_:)）。
    /// 2. 网页的对话框：排着的、放出来还没显示的、显示着的都按取消回答（显示着的文件选择收起），各正好一次；之后来的也马上按取消回答。
    ///    和 cancelDialogs() 不同的只有一样：放回（unpark()）以后网页的对话框又照常显示。
    /// 3. 媒体：先结束全屏、画中画，再暂停所有媒体、停住（不让网页自己再播），见 suspendMedia(of:_:)。
    /// 之后到放回或关闭：新窗口不开、下载取消（导航策略、UI 代理里看 isParked）；外部链接本来就不交给浏览器（它不是选中的标签页）。
    /// 网页自己的加载、脚本、网络请求照常（不停，ChatGPT 正在生成的回答怎么样由网页定）。
    /// 已经关闭、已经留着：什么都不做。写一行（只有弹窗、对话框的个数和种类）。
    func park() {
        guard !isClosed, !isParked else { return }
        isParked = true
        BlockSpeaker.shared.stop(ifFor: webView)
        let popups = popupWindows
        popups.forEach {
            tearDownPopup($0)
            $0.close()
        }
        let dialogs = answerDialogsWithCancel()
        setMediaSuspended(webView, true)
        log("web", "留着：停掉媒体\(popups.isEmpty ? "" : "，关掉 \(popups.count) 个弹窗")"
                   + (dialogs.isEmpty ? "" : "，网页的对话框按取消处理（\(dialogs)）"))
    }

    /// 留着的标签页原样放回（⇧⌘T）：对话框、新窗口、下载照常，媒体不再停住（暂停了的不自己接着播）。
    /// 没有留着、已经关闭：什么都不做。不写日志（ChatTabs 写“原样放回”那一行）。
    func unpark() {
        guard !isClosed, isParked else { return }
        isParked = false
        setMediaSuspended(webView, false)
    }

    /// 正式运行时留着、放回对媒体做的（WKWebView 的公开接口，macOS 15 上都有）：
    /// 停：closeAllMediaPresentations（结束全屏、画中画），pauseAllMediaPlayback（暂停），暂停完、还留着（stillParked）再
    /// setAllMediaPlaybackSuspended(true)（停住：网页自己调 play() 也不出声，直到放开）。先暂停再停住：放开时不会自己接着播。
    /// 暂停完之前已经放回了：不再停住（不然放回以后媒体一直停着）。
    /// 放开：setAllMediaPlaybackSuspended(false)。
    static func suspendMedia(of webView: WKWebView, _ suspended: Bool,
                             stillParked: @escaping @MainActor () -> Bool = { true }) {
        guard suspended else {
            webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
            return
        }
        webView.closeAllMediaPresentations(completionHandler: nil)
        webView.pauseAllMediaPlayback { [weak webView] in
            guard stillParked() else { return }
            webView?.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
    }

    // MARK: - 关闭

    /// 关闭这个页面（关闭标签页时由 ChatTabs.close(_:) 调用；入口是 ChatTabs.closeTab(_:)，应用里是多于一个标签页时的 ⌘W
    /// 和菜单里的“关闭标签页”）。
    /// 先进入关闭态，之后这个运行时自己不再发起任何加载：定时重试、网络变化、窗口显示后、内容进程终止后的重新加载、
    /// ⌘R、新对话都不加载（load、reload、handle 都先看它），网页的导航事件（提交、加载完成、失败、取消）也不再改恢复状态、
    /// 不再转给窗口、不再排计时。所以下面停止加载引起的取消（-999）不会再排一次重试。
    /// 然后：取消排着的重试；停止加载；断开八个回调（接线的闭包持有页面状态，断开后不再驱动它；含报页面底色的 onPageColorChange、
    /// 报标题的 onTitleChange）和在新标签页打开链接的那一个（onOpenLinkInTab：关闭以后导航判断本来就先取消，这里只是不再拿着它）；
    /// 停掉地址、页面底色、标题和加载中的观察、消息桥；关掉这个页面开的弹窗（先 tearDownPopup(_:) 再关窗口）；网页的对话框按取消处理（cancelDialogs()：排着的不再显示，
    /// 显示着的文件选择收起，每一个都按取消回答 WebKit，各正好一次；关闭显示着的标签页时 ChatTabs 已经先做过，这里不再做）。
    /// 关闭以后网页自己发起的导航、新窗口、提示框、确认框、文件选择、媒体采集也都按取消处理（见各代理方法）；
    /// 记下、放回、丢弃阅读位置也不再碰网页。关闭之前发出、之后才返回的网页脚本（加载完成后的 Esc 脚本、渲染自检、
    /// 排版、确认阅读位置、读浏览器标识）回来时什么都不写。所以关闭以后这个运行时只写关闭的那一行；
    /// 例外是关闭之前已经开始的下载：这里不取消它，运行时还在时下载代理照常写“下载完成/失败”（下载怎么处理还没定，D10）。
    /// 关两遍：第二遍什么都不做。
    /// 不做的：从共用的网络状态上去掉（登记是 ChatTabs 做的，去掉也由它做）；从窗口拿掉网页视图（关的不是显示着的：
    /// ChatTabs.closeTab(_:) 先换上邻居，ChatTabs.close(_:) 再从窗口里拿出来）；取消进行中的网页脚本（没有办法取消：适配器的
    /// 由它自己的关闭态挡住剩下的步骤，ChatTabs 的操作在 holds 检查处停下，见 ChatTabs.close(_:)）；停掉网页里正在播放的声音
    /// （网页视图释放时随网页一起结束；关闭后要不要先显式停掉，等 M1 实测）。
    func close() {
        guard !isClosed else { return }
        isClosed = true
        BlockSpeaker.shared.stop(ifFor: webView)
        let hadRetry = retryTimer != nil
        retryTimer?.cancel()
        retryTimer = nil
        webView.stopLoading()
        onURLChange = nil
        onMainFrameLoaded = nil
        onMainFrameCommitted = nil
        onLoadFailed = nil
        onEscapeRequest = nil
        onLoadProblemChange = nil
        onPageColorChange = nil
        onTitleChange = nil
        onOpenLinkInTab = nil
        onHistoryChange = nil
        onContentProcessTerminated = nil
        observations.forEach { $0.invalidate() }
        observations = []
        pathMonitor?.cancel()
        pathMonitor = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "cc", contentWorld: .defaultClient)
        // 每个弹窗先拆（tearDownPopup：停止加载、不再认它（代理留着，请求一律拒绝）、不再记着），再关窗口；关窗口时的通知已经不听，不会再拆一遍。
        let popups = popupWindows
        popups.forEach {
            tearDownPopup($0)
            $0.close()
        }
        // 已经取消过（关闭显示着的标签页时，切换到邻居之前）就不再做，那时取消的种类和个数照样写进这一行。
        cancelDialogs()
        let dialogs = cancelledDialogs
        log("web", "关闭网页：停止加载\(hadRetry ? "，取消排着的自动重试" : "")\(popups.isEmpty ? "" : "，关掉 \(popups.count) 个弹窗")"
                   + (dialogs.isEmpty ? "" : "，网页的对话框按取消处理（\(dialogs)）"))
    }
}

// MARK: - 后退、前进

extension WebRuntime: HistoryPage {
    func canGo(_ direction: HistoryDirection) -> Bool {
        switch direction {
        case .back: webView.canGoBack
        case .forward: webView.canGoForward
        }
    }

    /// 只走这个 WKWebView 自己的历史（goBack / goForward）。跨文档的条目照常经过下面的导航策略（decidePolicyFor），
    /// 这里不放宽、不绕开；网页自己 pushState 出来的同一文档条目由网页处理。日志只写脱敏后的地址类别。
    @discardableResult
    func go(_ direction: HistoryDirection, source: String) -> Bool {
        guard canGo(direction) else {
            log("nav", "\(direction.logName)（\(source)）：没有可去的页面")
            return false
        }
        let list = webView.backForwardList
        let item = direction == .back ? list.backItem : list.forwardItem
        log("nav", "\(direction.logName)（\(source)）→ \(Redactor.describe(item?.url))")
        switch direction {
        case .back: _ = webView.goBack()
        case .forward: _ = webView.goForward()
        }
        return true
    }

    /// 顶部返回箭头是否显示（见 HistoryNavigation.showsBackButton）。
    var showsBackButton: Bool {
        HistoryNavigation.showsBackButton(url: webView.url, canGoBack: canGo(.back))
    }
}

// MARK: - 导航策略

/// 关闭以后（isClosed）：网页自己发起的导航、下载一律取消，导航事件一律不理（不改状态、不写日志、不转给窗口）。
/// 不是这一页的网页视图（窗口已经关上的弹窗、不认识的，owns(_:)）：导航和导航响应取消（导航写一行，没有地址），
/// 内容进程终止时不重新加载。
///
/// 外部链接（外部网站，和 ⌘ 点击不在新标签页打开的链接）交给默认浏览器，只在发出它的网页视图在前面时（openExternally(_:from:)）：
/// 不显示的标签页（和它窗口不在屏幕上的弹窗）要打开外部地址，取消、写一行，不交给浏览器。选中的标签页照原来。
///
/// ⌘ 点击链接（点链接并按着 ⌘，原来整支交给默认浏览器）：这个页面自己的网页视图里点的聊天页面链接（ChatLinkClick）改为
/// 在新标签页打开（3.12：⌘ 在后台，⇧⌘ 切换过去，见 openInTab(_:_:)），这一页的导航取消；打不打开都一样取消
/// （到上限、启动画面还在、点击来自不显示的标签页等不打开时，这一页也不跳转、也不交给浏览器）。别的 ⌘ 点击照原来交给浏览器。
/// 目标是新窗口的链接（target=_blank）：WebKit 先在这里问一次（没有目标 frame，照原来放行），再要新窗口
/// （webView(_:createWebViewWith:for:windowFeatures:)），在那里判断。
extension WebRuntime: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard !isClosed else { return (.cancel, preferences) }
        guard owns(webView) else {
            log("nav", "关掉的弹窗或不认识的网页视图要导航：取消")
            return (.cancel, preferences)
        }
        if navigationAction.shouldPerformDownload {
            return (mayDownload(from: webView) ? .download : .cancel, preferences)
        }
        // 子框架（例如 Cloudflare 验证 iframe）由网页自行管理
        guard let frame = navigationAction.targetFrame, frame.isMainFrame else { return (.allow, preferences) }

        let url = navigationAction.request.url
        let kind = NavigationPolicy.classify(url)
        let userOpensElsewhere = navigationAction.navigationType == .linkActivated &&
            navigationAction.modifierFlags.contains(.command)
        // 后退、前进（菜单、⌘[ ⌘]、鼠标侧键、顶部箭头、触控板轻扫）到别的文档时也经过这里，按同样的规则处理。
        // 记一笔，查“按一下走了两次”时用。
        if navigationAction.navigationType == .backForward, webView === self.webView {
            log("nav", "后退/前进导航：\(Redactor.describe(url))（\(kind)）")
        }

        switch kind {
        case .chat, .auth:
            if userOpensElsewhere, let url {
                if let opening = tabOpening(for: navigationAction, in: webView) {
                    openInTab(url, opening)
                    return (.cancel, preferences)
                }
                openExternally(url, from: webView)
                return (.cancel, preferences)
            }
            if webView === self.webView, kind == .auth {
                log("nav", "认证跳转：\(Redactor.describe(url))")
            }
            // Google 登录请求没有说要不要选账号：补上 prompt=select_account 再加载（这一页或它的登录弹窗里都一样）。
            // 不补的话，应用里已经登录着一个 Google 账号时 Google 不问就用它继续，换不了账号。只改 GET；改过的地址带着
            // prompt，再到这里时不会再改。
            let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
            if kind == .auth, method == "GET", let asking = NavigationPolicy.googleSignInAskingForAccount(url) {
                log("nav", "Google 登录：加上选择账号再加载")
                var request = navigationAction.request
                request.url = asking
                webView.load(request)
                return (.cancel, preferences)
            }
            return (.allow, preferences)
        case .external:
            if let url { openExternally(url, from: webView) }
            return (.cancel, preferences)
        case .blocked:
            log("nav", "已阻止导航：\(Redactor.describe(url))")
            return (.cancel, preferences)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard !isClosed, owns(webView) else { return .cancel }
        if navigationResponse.canShowMIMEType { return .allow }
        return mayDownload(from: webView) ? .download : .cancel
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    /// 右键菜单“下载图像 / 下载链接文件”发起的下载不走上面两个公开回调，WebKit 只通过这个导航代理方法交出来
    /// （WKNavigationDelegatePrivate）。没人接时下载被悄悄丢掉（2026-11-24 实测）。只是响应一个方法名，不调用私有接口。
    /// 和网页发起的下载一样：关闭以后、不是这一页的网页视图（owns(_:)）发起的，取消。
    @objc(_webView:contextMenuDidCreateDownload:)
    func webView(_ webView: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
        guard !isClosed, owns(webView), !isParked else {
            if !isClosed { log("download", isParked ? "留着的标签页要下载：取消" : "关掉的弹窗或不认识的网页视图要下载：取消") }
            download.cancel(nil)
            return
        }
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !isClosed, webView === self.webView else { return }
        recovery.navigationStarted()
        publishLoadProblem()
    }

    /// 页面一提交就取消重试、记下有页面，并告诉窗口“提示可以收起”。窗口先收到提交，
    /// 会把提示留到加载完成再淡出（2026-11-15：提交时网页还没画出来，立刻收起会露出空白白色）。
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !isClosed, webView === self.webView else { return }
        onMainFrameCommitted?()
        pageArrived()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyReadAloudRate()
        guard !isClosed else { return }
        log("nav", "加载完成 \(Redactor.describe(webView.url))")
        guard webView === self.webView else { return }
        pageArrived()
        ensureEscapeScript()
        onMainFrameLoaded?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { self?.runRenderCheck() }
        }
    }

    /// 无正文的渲染自检：只取数量。加载完成 3 秒后做一次。已经关闭就不做；自检脚本返回时已经关闭也不记。
    /// 只为诊断日志，没有功能靠它：网页增强关着就不做（“网页增强”关着时不自动在网页里跑只为诊断的脚本）。
    /// 开关看两次：发出之前，和结果回来、写日志之前。网页忙的时候结果会晚回来，这中间关掉网页增强的，也不写那一行。
    /// 只在 ChatGPT 主站的页面上做（地址是 https://chatgpt.com，和注入的脚本同一个范围）：登录页和别的网站上不数它们的元素。
    func runRenderCheck() {
        guard !isClosed, settings.webEnhancements else { return }
        guard let url = webView.url, url.scheme == "https", url.host == "chatgpt.com" else { return }
        let size = webView.frame.size
        let js = "JSON.stringify({rs: document.readyState, els: document.getElementsByTagName('*').length, vis: document.visibilityState})"
        // 回调只弱引用运行时：网页一直忙、脚本一直不回来，也不拿着关闭了的运行时（和它的网页视图）。
        webView.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed, self.settings.webEnhancements else { return }
                let summary = (try? result.get()) as? String ?? "error"
                self.log("render", "自检 frame=\(Int(size.width))x\(Int(size.height)) \(summary)")
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        logNavError(error, webView: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        logNavError(error, webView: webView)
    }

    private func logNavError(_ error: Error, webView: WKWebView) {
        guard !isClosed else { return }
        let ns = error as NSError
        // NSURLErrorCancelled（-999）与 WebKit 框架中断（102）是正常的导航取消，不算加载故障。
        if ns.code == NSURLErrorCancelled || (ns.domain == "WebKitErrorDomain" && ns.code == 102) {
            // 被新的加载顶掉时 isLoading 仍为 true，交给新的加载；什么都没在加载时，空白窗口回到等待，不一直显示“正在重新连接”。
            if webView === self.webView, !mainFrameIsLoading() {
                handle(recovery.navigationCancelled(), trigger: "导航取消")
            }
            return
        }
        log("nav", "加载失败 \(ns.domain)#\(ns.code) @ \(Redactor.describe(webView.url))")
        guard webView === self.webView else { return }
        // 还没提交过页面就是空白窗口（首次加载失败时 webView.url 也是 nil）；提交过的页面失败后仍留在窗口里。
        let hasPage = pageCommitted
        let failingURL = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
        handle(recovery.loadFailed(url: failingURL, domain: ns.domain, code: ns.code, hasPage: hasPage),
                trigger: "加载失败")
        onLoadFailed?()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isClosed, owns(webView) else { return }
        log("web", "网页内容进程终止，重新加载")
        if webView === self.webView {
            onContentProcessTerminated?()
            reload()
        } else {
            webView.reload()
        }
    }
}

// MARK: - 下载（保存到 ~/Downloads，仅在用户点击网页下载时发生）

extension WebRuntime: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var dest = dir.appendingPathComponent(suggestedFilename)
        let base = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var i = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(base) \(i)" + (ext.isEmpty ? "" : ".\(ext)"))
            i += 1
        }
        log("download", "开始下载（文件名已省略）")
        return dest
    }

    func downloadDidFinish(_ download: WKDownload) {
        log("download", "下载完成")
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let ns = error as NSError
        log("download", "下载失败 \(ns.domain)#\(ns.code)")
    }
}

// MARK: - UI 代理：新窗口、文件选择、JS 对话框、媒体权限

/// 关闭以后（isClosed）：不开新窗口，提示框、确认框、文件选择都按取消处理（不显示），媒体采集照样拒绝、不写日志。
/// 对话框按取消处理从 dialogsCancelled 起（关闭一定先进入它；关闭显示着的标签页时更早，在切换到邻居之前）。
///
/// 网页的对话框（提示框、确认框、文件选择）属于发出它的网页视图（WebKit 交来的 webView），按 runDialog(_:from:cancel:present:)
/// 的规则显示。先看是谁发出的：
/// - 这一页开着的弹窗（登录等），弹窗的窗口在屏幕上（popupWindowIsOnScreen）：属于那个弹窗。马上显示，不管这一页是不是选中的，
///   也不排在这一页的队里（不等这一页排着的、放出来的）。弹窗是自己的窗口，切换标签页时不藏起来，用户看得见它、可能正在用它
///   （登录页的确认框不能等到切回那个标签页才出来，弹窗的网页在等回答时一直停着）。这一页不是选中的时写一行（只有种类）。
///   显示的样子和这一页的一样（presentAlert、presentConfirm、presentOpenPanel：应用级模态框、文件选择面板），
///   不挂在弹窗的窗口上（挂上去要换显示的做法，留给以后定）。
/// - 窗口已经关上的弹窗、不认识的网页视图（owns(_:)）：不显示、不排着，马上按取消回答，写一行（只有种类）。
///   弹窗的窗口不管怎么关上（关闭按钮、网页 window.close()、这一页关闭）都先拆掉（tearDownPopup(_:)：停止加载、不再认它（代理留着，请求一律拒绝））。
/// - 这一页自己的网页视图，和窗口不在屏幕上（藏起、最小化，还没关）的弹窗：属于这个标签页，按标签页的规则：
///   - 这一页是选中的（isSelectedTab）、没有排着的：马上显示，和原来一样（只有一个页面时总是这样，窗口隐藏、最小化时也是）。
///   - 不是选中的：排在这一页上（heldDialogs，按到达的先后），什么都不显示，写一行（只有种类和个数）；
///     这一页被选中、窗口显示它以后（ChatTabs.select(_:) 最后调用 showHeldDialogs()）一次放出一个，显示完再放下一个。
/// - 不管是谁发出的：排着时、放出来还没显示时、显示着时这一页的对话框按取消处理了（cancelDialogs()，关闭这个标签页时，
///   和原来一样）：按取消回答（提示框：结束；确认框：false；文件选择：nil）。关闭时它开着的弹窗也一起关掉。
/// 标签页换到后台时，它开着的弹窗照旧开着（不关、不藏，原来就这样，没有改）：登录可能正做到一半，关掉要重新来；
/// 所以弹窗的对话框跟着弹窗的窗口走，不跟着标签页。
/// 每个请求 WebKit 的回调都正好调用一次：代理方法每次调用正好返回一次，返回时由 WebKit 的接口调用回调。
/// 排着的不设上限，个数不会自己一直涨：提示框、确认框让发出它的网页停下等回答，一个网页一次只有一个在等；
/// 文件选择 WebKit 一个网页一次只发一个（两样都有测试实测，TabDialogTests）。一个标签页排着的最多是它的网页和它开着的
/// 每个弹窗各一两个。排着的提示框、确认框让那一页的网页停着，直到选中它或关闭它（关闭时按取消回答，网页接着跑完、随后释放）。
/// 网页要求输入文字（prompt()）：不支持，故意不实现那个代理方法（webView(_:runJavaScriptTextInputPanelWithPrompt:…)）。
/// WebKit 的说明：不实现时当作用户点了“取消”。实测（TabDialogTests 里 prompt 那几条，真的网页）：选中的标签页、不选中的、
/// 它开的弹窗、关闭以后，网页都马上拿到 null 接着往下跑，什么都不显示、不排着、不写日志，也没有等着回答的回调。
/// 要支持时再实现，并按上面对话框的规则走（runDialog）。
///
/// 新窗口（登录等弹窗）：不是选中的标签页要开，不开（返回 nil，写一行）。WebKit 要当场拿到弹窗的网页视图，不能像对话框那样等。
/// 窗口已经关上的弹窗、不认识的网页视图要开：不开，也不把外部地址交给浏览器（写一行，没有地址）。
/// 目标是外部地址的新窗口：不开弹窗，交给默认浏览器（openExternally(_:from:)：发出它的网页视图不在前面就不交，写一行）。
/// 例外（3.12）：⌘ 点击目标是新窗口的聊天页面链接，不开弹窗，在新标签页打开（返回 nil），在上面这条之前判断。
extension WebRuntime: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !isClosed else { return nil }
        guard owns(webView) else {
            log("nav", "关掉的弹窗或不认识的网页视图要开新窗口：不开")
            return nil
        }
        guard !isParked else {
            log("nav", "留着的标签页要开新窗口：不开")
            return nil
        }
        let url = navigationAction.request.url
        // 内嵌图片（data:）：WebKit 不肯把 data: 地址当顶层页面打开，交给它只会得到空白弹窗。
        // 和弹窗一样：不是选中的标签页要开，不开；开的看图窗口记作这一页的弹窗（presentPopup），关上、这一页关闭时拆掉。
        if let image = ImageDataURL.decode(url) {
            guard isSelectedTab() else {
                log("nav", "不显示的标签页要开弹窗：不开")
                return nil
            }
            log("nav", "在新窗口打开内嵌图片 \(image.mimeType)")
            openImageViewer(image)
            return nil
        }
        let kind = NavigationPolicy.classify(url)
        if kind == .external, let url {
            openExternally(url, from: webView)
            return nil
        }
        if kind == .blocked { return nil }
        // ⌘ 点击目标是新窗口（target=_blank）的聊天页面链接（3.12）：不开弹窗，在新标签页打开（openInTab），给 WebKit nil
        // （没有新窗口，链接什么都不做）。放在下面“不显示的标签页不开弹窗”之前：点击来自不显示的标签页时由标签页那一组不打开、
        // 写它自己的那一行，不写弹窗那一行。window.open() 不是点链接（WebKit 报 .other），不算，照下面原来的路走。
        if let url, let opening = tabOpening(for: navigationAction, in: webView) {
            openInTab(url, opening)
            return nil
        }
        // 不是选中的标签页：不开。开了就是一个新窗口出现在显示着的那一页上面；网页拿到 null（和弹窗被拦下一样），
        // 用户切回这一页再点一次。不写地址。
        guard isSelectedTab() else {
            log("nav", "不显示的标签页要开弹窗：不开")
            return nil
        }
        // 认证等弹窗：使用 WebKit 提供的 configuration 以保留 window.opener 关系
        log("nav", "打开弹窗：\(Redactor.describe(url))")
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        presentPopup(popup, show: true)
        return popup
    }

    private func presentPopup(_ view: WKWebView, show: Bool) {
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = L10n.string("window.popup")
        window.contentView = view
        window.center()
        // 先记下再显示：显示以后到来的请求都认得它。
        trackPopup(window)
        if show { showPopupWindow(window) }
    }

    /// 单独显示一张内嵌图片。和 ChatGPT 页面隔开：不带网站数据，不运行脚本。测试传 show: false，不显示窗口。
    /// 和别的弹窗一样记下、拆掉（presentPopup），但导航代理是 ImageViewerGuard，不是这个运行时：
    /// 只放行应用自己的那一次加载，之后一律取消（拆掉以后也一样）。
    @discardableResult
    func openImageViewer(_ image: ImageDataURL.Payload, show: Bool = true) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let viewer = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: config)
        viewer.navigationDelegate = imageViewerGuard
        presentPopup(viewer, show: show)
        viewer.loadHTMLString(Self.imageViewerHTML(image), baseURL: URL(string: "about:blank")!)
        return viewer
    }

    /// 图片只放在 <img> 里显示，不当作文档打开：SVG 里的链接、内嵌网页（foreignObject）、子框架和外部资源都不起作用。
    /// 内容安全策略只允许这一张 data: 图片和行内样式。
    static func imageViewerHTML(_ image: ImageDataURL.Payload) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <style>html,body{height:100%;margin:0}body{display:flex;align-items:center;justify-content:center}        img{max-width:100%;max-height:100%}</style></head>
        <body><img src="data:\(image.mimeType);base64,\(image.data.base64EncodedString())"></body></html>
        """
    }

    /// 切换界面语言后，已经开着的弹窗也换标题。
    func retitlePopups() {
        popupWindows.forEach { $0.title = L10n.string("window.popup") }
    }

    #if DEBUG
    /// 只给测试用（调试版才有）：把一个不显示的窗口当作这个运行时开着的弹窗记下（和真的弹窗一样听它关上）。
    /// 真的弹窗要网页来开，开的时候还会显示在屏幕上，测试不能那样做。
    func adoptPopupForTesting(_ window: NSWindow) {
        trackPopup(window)
    }

    /// 只给测试用：这个窗口是不是还记作这一页开着的弹窗。
    func tracksPopupForTesting(_ window: NSWindow) -> Bool {
        popupWindows.contains { $0 === window }
    }
    #endif

    /// 记下一个弹窗的窗口，并听它关上（NSWindow.willCloseNotification）：用户点关闭按钮、网页 window.close()、
    /// 这一页关闭，都走 tearDownPopup(_:)。观察者是这个运行时自己（按选择子），运行时释放时 NotificationCenter 自动不再通知。
    private func trackPopup(_ window: NSWindow) {
        popupWindows.append(window)
        NotificationCenter.default.addObserver(self, selector: #selector(popupWindowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
    }

    /// 弹窗的窗口要关上了（多半是用户点了关闭按钮）：拆掉它。已经拆过（网页先 window.close()、这一页先关闭）的不会到这里：
    /// 拆的时候已经不听了。
    @objc private func popupWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, tearDownPopup(window) else { return }
        log("web", "弹窗的窗口关上了：停止加载，不再认它")
    }

    /// 拆掉一个弹窗，每个弹窗只拆一次（不再记着它的就什么都不做，返回 false）：不再记着它、不再听它关上；
    /// 它的网页视图停止加载；导航和 UI 代理留着（它的请求还到这个运行时，owns(_:) 不认它，一律拒绝）；
    /// 网页视图从窗口里拿出来放到下一轮（关窗口的通知里、WebKit 的回调里当场换掉窗口的内容视图不保险），
    /// 到那时之前窗口也由这一步拿着，关窗口的过程中不会被释放。不写日志（调用的地方写）。不关窗口：调用的地方关，或者正在关。
    @discardableResult
    private func tearDownPopup(_ window: NSWindow) -> Bool {
        guard let index = popupWindows.firstIndex(where: { $0 === window }) else { return false }
        popupWindows.remove(at: index)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        let web = window.contentView as? WKWebView
        web?.stopLoading()
        // 代理留着（还是这个运行时）：网页视图可能还活着，没有代理时 WebKit 默认放行；留着就由 owns(_:) 一律拒绝。
        // 看图窗口的导航代理是 ImageViewerGuard，本来就只放行第一次加载。
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let web, window.contentView === web { window.contentView = nil }
            }
        }
        return true
    }

    /// 网页自己 window.close()：拆掉弹窗（tearDownPopup(_:)），再关它的窗口（这时已经不听关上，不会再拆一遍）。
    /// 不是这一页开着的弹窗的：什么都不做。
    func webViewDidClose(_ webView: WKWebView) {
        guard let window = popupWindow(of: webView) else { return }
        tearDownPopup(window)
        window.close()
        log("web", "网页关掉了弹窗：停止加载，不再认它")
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        // 仅响应网页上的用户操作；不会自动上传任何文件
        let multiple = parameters.allowsMultipleSelection, directories = parameters.allowsDirectories
        return await runDialog(.openPanel, from: webView, cancel: nil) { shown in
            await presentOpenPanel(multiple, directories, shown)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        await runDialog(.alert, from: webView, cancel: ()) { shown in
            await presentAlert(frame.securityOrigin.host, message, shown)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await runDialog(.confirm, from: webView, cancel: false) { shown in
            await presentConfirm(frame.securityOrigin.host, message, shown)
        }
    }

    // MARK: 网页的对话框：排着、放出来、取消

    /// 网页的一个对话框（webView 发出的）按这一页的规则走一遍，返回给 WebKit 的回答：
    /// - 这一页的对话框已经按取消处理（dialogsCancelled：关闭了，或者正在关闭、还没切换到邻居）：cancel，不显示、不排着、
    ///   不写日志（3.1 的规则）。弹窗发出的也一样。
    /// - webView 不是这一页的（窗口已经关上的弹窗、不认识的，owns(_:)）：cancel，不显示、不排着，写一行（只有种类）。
    ///   排着时、显示着时发出它的弹窗关上了：放出来时不显示、按 cancel 回答；显示着的照样显示完，回答换成 cancel。
    /// - 弹窗的窗口在屏幕上、webView 是那个弹窗的（isPopupOnScreen(_:)）：马上显示，不排着；这一页不是选中的时写一行
    ///   “弹窗的…：弹窗在屏幕上，马上显示”（只有种类）。
    /// - 这一页是选中的，没有排着的，也没有放出来还没显示完的：马上显示（present），和原来一样，不写日志。
    /// - 不然排在这一页上（写一行“排着等显示”），等放出来（waitForTurn(_:)）再显示（写一行“显示排着的”）；
    ///   等着时按取消处理了：cancel，不显示。
    /// - 显示着时按取消处理了：cancelDialogs() 调用这一次的 dismiss（能收起的收起），present 返回后按 cancel 回答
    ///   （不管用户选了什么）。
    /// 放出来的那一个显示完，放下一个（showHeldDialogs()）。present 最多调用一次；这个函数每次调用正好返回一次。
    private func runDialog<Answer>(_ kind: WebDialogKind, from webView: WKWebView, cancel: Answer,
                                   present: (ShownDialog) async -> Answer) async -> Answer {
        guard !dialogsCancelled, !isParked else { return cancel }
        guard owns(webView) else {
            log("web", "关掉的弹窗或不认识的网页视图的\(kind.name)：不显示，按取消回答")
            return cancel
        }
        var held: HeldDialog?
        if isPopupOnScreen(webView) {
            if !isSelectedTab() { log("web", "弹窗的\(kind.name)：弹窗在屏幕上，马上显示（标签页不显示）") }
        } else if !isSelectedTab() || !heldDialogs.isEmpty || dialogTurn != nil {
            let waiting = HeldDialog(kind)
            heldDialogs.append(waiting)
            log("web", "网页的\(kind.name)排着等显示（排着 \(heldDialogs.count) 个）")
            guard await waitForTurn(waiting) else { return cancel }
            // 排着的时候发出它的弹窗关上了：不显示，按取消回答，放下一个。
            guard owns(webView) else {
                log("web", "排着的\(kind.name)的弹窗已经关上：不显示，按取消回答")
                if dialogTurn === waiting {
                    dialogTurn = nil
                    showHeldDialogs()
                }
                return cancel
            }
            log("web", "显示排着的\(kind.name)（还排着 \(heldDialogs.count) 个）")
            held = waiting
        }
        let shown = ShownDialog(kind, held: held)
        shownDialogs.append(shown)
        let answer = await present(shown)
        shownDialogs.removeAll { $0 === shown }
        if let held, dialogTurn === held {
            dialogTurn = nil
            showHeldDialogs()
        }
        // 显示着时发出它的弹窗关上了：用户的回答不交给它（文件选择不把选的文件给关上的弹窗）。
        // 显示着时这一页留着了（park()）：也按取消回答。
        return dialogsCancelled || shown.cancelled || !owns(webView) ? cancel : answer
    }

    /// 排着的 held 等到放出来。返回 true：该显示了（这时它是 dialogTurn，这一页是选中的、对话框没有按取消处理）；
    /// false：按取消处理了（关闭，或正在关闭），按取消回答。
    /// 继续它的只有两处，各正好一次：showHeldDialogs() 放出它（先把它设成 dialogTurn）、cancelDialogs() 取消它
    /// （先进入 dialogsCancelled）。
    /// 放出来以后、真的显示之前（下一轮）：先看按取消处理了没有——关闭显示着的标签页时，放出来的那一个醒来时这一页已经
    /// 不是选中的，要按取消回答，不能当作“又切换走了”放回去排着；没有按取消处理、这一页又不是选中的了（又切换走了）：
    /// 放回最前面接着等，不写日志。
    private func waitForTurn(_ held: HeldDialog) async -> Bool {
        while true {
            await withCheckedContinuation { held.waiting = $0 }
            if dialogsCancelled || held.cancelled { return false }
            if isSelectedTab() { return true }
            if dialogTurn === held { dialogTurn = nil }
            heldDialogs.insert(held, at: 0)
        }
    }

    /// 放出排着的第一个：它在之后的一轮里显示（这一轮的切换、关闭先做完），显示之前再看一次这一页还是不是选中的、关没关闭。
    /// 调用的地方：ChatTabs.select(_:) 的最后一步（这一页被选中、窗口显示了它）；放出来的那一个显示完时（runDialog）。
    /// 对话框按取消处理了（关闭、正在关闭）、这一页不是选中的、已经放出一个还没显示完、没有排着的：什么都不做。
    func showHeldDialogs() {
        guard !dialogsCancelled, !isParked, isSelectedTab(), dialogTurn == nil, !heldDialogs.isEmpty else { return }
        let next = heldDialogs.removeFirst()
        dialogTurn = next
        next.resume()
    }

    /// 这一页的网页对话框都按取消处理，之后来的也是（进入 dialogsCancelled，不会改回）：
    /// 排着的都继续（看到已经按取消处理，按取消回答），放出来还没显示的醒来时也按取消回答（不放回去排着），
    /// 显示着的调用 dismiss（文件选择收起；模态框收不起，用户点掉以后按取消回答）。每一个都正好回答一次。
    /// 只做一次：再调用什么都不做。调用的地方：close()（总是）；ChatTabs.closeTab(_:) 关显示着的标签页时，在切换到邻居之前
    /// （先取消这一页的，邻居排着的对话框才放出来）。不写日志：取消的种类和个数（“提示框 1 个、文件选择 1 个”，只有种类和
    /// 个数，没有网页的文字和文件名）记在 cancelledDialogs，由 close() 写进关闭那一行，只写一次。
    func cancelDialogs() {
        guard !dialogsCancelled else { return }
        dialogsCancelled = true
        cancelledDialogs = answerDialogsWithCancel()
    }

    /// 这一刻排着的、放出来还没显示的、显示着的对话框都按取消回答（cancelDialogs() 和留着时 park() 共用）：每一个记上已取消，
    /// 排着的都继续（醒来看到已取消，按取消回答），放出来的那一个不再算轮到它，显示着的调用 dismiss。每一个都正好回答一次。
    /// 返回取消的种类和个数（“提示框 1 个、文件选择 1 个”，没有就是空的）。不写日志。
    private func answerDialogsWithCancel() -> String {
        let waiting = heldDialogs
        heldDialogs = []
        var kinds = waiting.map(\.kind)
        if let turn = dialogTurn, !shownDialogs.contains(where: { $0.held === turn }) {
            kinds.append(turn.kind)
            turn.cancelled = true
        }
        dialogTurn = nil
        kinds += shownDialogs.map(\.kind)
        waiting.forEach {
            $0.cancelled = true
            $0.resume()
        }
        shownDialogs.forEach {
            $0.cancelled = true
            $0.dismiss?()
        }
        return WebDialogKind.allCases.compactMap { kind in
            let count = kinds.filter { $0 == kind }.count
            return count == 0 ? nil : "\(kind.name) \(count) 个"
        }.joined(separator: "、")
    }

    /// 原来的提示框：应用级模态框（runModal），标题是网页的主机名，正文是网页给的文字。
    static func runAlert(host: String, message: String) {
        let alert = NSAlert()
        alert.messageText = host
        alert.informativeText = message
        // 按钮写明，否则用系统语言，和手动选的界面语言不一致。网页给的文字原样显示。
        alert.addButton(withTitle: L10n.string("common.ok"))
        alert.runModal()
    }

    /// 原来的确认框：应用级模态框，点“好”是 true。
    static func runConfirm(host: String, message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = host
        alert.informativeText = message
        alert.addButton(withTitle: L10n.string("common.ok"))
        alert.addButton(withTitle: L10n.string("common.cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 原来的文件选择：不是模态的面板（begin），选好是选的文件，取消是 nil。页面在它显示着时关闭：收起面板（按取消）。
    static func runOpenPanel(allowsMultipleSelection: Bool, allowsDirectories: Bool, shown: ShownDialog) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = allowsMultipleSelection
        panel.canChooseDirectories = allowsDirectories
        panel.canChooseFiles = true
        shown.dismiss = { panel.cancel(nil) }
        let response = await panel.begin()
        return response == .OK ? panel.urls : nil
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        // Phase 0 不开启麦克风/摄像头（实时 Voice Chat 属于 P1）。关闭以后也拒绝，不写日志。
        guard !isClosed else { return .deny }
        log("media", "已拒绝媒体采集请求（Phase 0 不启用）")
        return .deny
    }
}

// MARK: - 消息桥（限制来源、frame、类型、参数）

extension WebRuntime: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView,
              message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              message.frameInfo.securityOrigin.host == "chatgpt.com",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String,
              Self.allowedMessageTypes.contains(type),
              Self.hasAllowedShape(type, body) else {
            log("bridge", "已拒绝不符合约束的消息")
            return
        }
        switch type {
        case "escape":
            guard settings.webEnhancements, settings.escapeHidesWindow else { return }
            onEscapeRequest?()
        case "readAloudToggle":
            // 用户点了页面上控制条的暂停 / 继续：交给页面环境里的脚本去停、去接着播。
            guard settings.webEnhancements else { return }
            webView.evaluateJavaScript("window[Symbol.for('cc.readAloudToggle')]?.()", in: nil, in: .page) { _ in }
        case "readAloudSeek":
            // 用户点了控制条上的后退 / 前进几秒：交给页面环境里的脚本在已经收到的声音里跳。
            guard settings.webEnhancements, let seconds = body["seconds"] as? Double, abs(seconds) <= 60 else { return }
            webView.evaluateJavaScript("window[Symbol.for('cc.readAloudSeek')]?.(\(seconds))", in: nil, in: .page) { _ in }
        case "readAloudRateSet":
            // 用户在页面上的控制条里换了官方朗读速度（滚轮或点常用倍数）：所有标签页一起换。
            guard settings.webEnhancements, let rate = body["rate"] as? Double else { return }
            Self.readAloudRate = rate
            log("media", "朗读速度：\(Self.readAloudRateTitle(Self.readAloudRate))")
        case "readAloudStart":
            guard settings.webEnhancements else { return }
            BlockSpeaker.shared.stop()
            keepVisibleWhileCovered()
        case "speakBlock":
            // 用户点了代码块或表格旁边的朗读按钮：这一块的文字只交给系统语音，不写日志（只写字数和语音）。
            guard settings.webEnhancements, !isParked, !isClosed, let text = body["text"] as? String else { return }
            let voice = BlockSpeaker.shared.speak(text, for: webView)
            log("speech", "朗读代码块或表格：\(text.count) 字，\(voice)")
        case "speakBlockStop":
            BlockSpeaker.shared.stop(resumeReadAloud: true)
        case "readerStart":
            // 用户点了回答里一段正文旁边的按钮：从这一段起读完这条回答。文字只交给系统语音，不写日志（只写段数和语音）。
            guard settings.webEnhancements, !isParked, !isClosed,
                  let segments = body["segments"] as? [String], let index = body["index"] as? Int, let root = body["root"] as? String,
                  segments.count <= 3000 else { return }
            let voice = BlockSpeaker.shared.read(segments, from: index, for: webView, resumeAtEnd: root == "block")
            log("speech", "朗读回答：\(segments.count) 段，从第 \(index + 1) 段，范围 \(root.prefix(40))，\(voice)")
        case "readerJump":
            if let index = body["index"] as? Int { BlockSpeaker.shared.jump(to: index, for: webView) }
        case "readerPause": BlockSpeaker.shared.togglePause(for: webView)
        case "readerNext": BlockSpeaker.shared.next(for: webView)
        case "readerPrev": BlockSpeaker.shared.previous(for: webView)
        case "readerRateSet":
            guard let rate = body["rate"] as? Double else { return }
            BlockSpeaker.shared.setRate(rate, for: webView)
            log("speech", "朗读语速：\(BlockSpeaker.rateLabel(BlockSpeaker.shared.rate))")
        case "readerStop": BlockSpeaker.shared.userStop(for: webView)
        case "readerEmpty": log("speech", "朗读回答：这条回答里没有拆出可读的段")
        case "readerError": log("speech", "朗读回答：拆段时出错")
        case "composerTuck":
            // 输入框收起放出都是页面自己的事，这里只写日志。
            log("page", "滚动收起输入框")
        case "composerTuckIdle":
            log("page", "停着不动收起输入框")
        case _ where type.hasPrefix("composerShow"):
            log("page", "输入框放出来：\(Self.composerShowReasons[String(type.dropFirst("composerShow".count))] ?? "")")
        case "blurToNone", "blurToBody", "blurToField", "blurToOther":
            // 诊断（用户 11-28：新标签页输入框失焦）：输入框失去焦点、焦点去了哪一类（不读正文、不写是哪个元素）。
            let to = ["blurToNone": "离开网页或没有去处", "blurToBody": "页面本身", "blurToField": "别的输入框", "blurToOther": "别的元素"][type] ?? type
            log("focus", "输入框失焦：\(to)")
        default:
            break
        }
    }
}

/// 网页的对话框的种类。日志里只写种类和个数，不写网页给的文字、主机名和文件名。
enum WebDialogKind: CaseIterable {
    case alert, confirm, openPanel

    var name: String {
        switch self {
        case .alert: "提示框"
        case .confirm: "确认框"
        case .openPanel: "文件选择"
        }
    }
}

/// 正在显示的一个网页对话框（WebRuntime 的 presentAlert、presentConfirm、presentOpenPanel 拿到的那一次）。
/// 显示它的一方可以设上 dismiss：页面在它显示着时关闭，WebRuntime 调用它（文件选择设成收起面板）。没设就什么都不做。
@MainActor
final class ShownDialog {
    let kind: WebDialogKind
    /// 显示的是排着、放出来的那一个时是它；马上显示的是 nil。
    fileprivate let held: HeldDialog?
    var dismiss: (() -> Void)?
    /// 显示着时按取消处理了（关闭、留着）：不管用户选了什么，都按取消回答。
    fileprivate var cancelled = false

    fileprivate init(_ kind: WebDialogKind, held: HeldDialog?) {
        self.kind = kind
        self.held = held
    }
}

/// 排着等显示的一个网页对话框：等着的那一刻的续体。放出来（showHeldDialogs()）或按取消处理（cancelDialogs()，关闭时）时继续，
/// 每次等正好继续一次。
@MainActor
fileprivate final class HeldDialog {
    let kind: WebDialogKind
    var waiting: CheckedContinuation<Void, Never>?
    /// 按取消处理了（关闭、留着）：醒来时按取消回答，不显示、不放回去排着。
    var cancelled = false

    init(_ kind: WebDialogKind) {
        self.kind = kind
    }

    /// 继续等着的那一次，并清掉：同一次不会继续两遍。
    func resume() {
        let continuation = waiting
        waiting = nil
        continuation?.resume()
    }
}

/// 避免 WKUserContentController 强引用造成循环
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(_ target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}

/// 图片查看窗口的导航代理：只放行应用自己发出的那一次加载，之后的任何导航（链接、跳转、子框架、下载）一律取消。
final class ImageViewerGuard: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let initialLoad = navigationAction.navigationType == .other
            && navigationAction.targetFrame?.isMainFrame == true
            && navigationAction.request.url?.absoluteString == "about:blank"
        return initialLoad ? .allow : .cancel
    }
}
