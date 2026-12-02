import SwiftUI
import CompanionCore

/// 窗口顶部一条：左边隐藏窗口，右边新建对话和切换小窗 / 完整窗口（按钮布局参考用户给的图，2026-11-08）。
/// 不是聊天页面、并且能后退时，隐藏按钮右边多一个返回箭头。
/// 底色和网页一样，看起来是同一块；按钮是圆形玻璃。查找会话（⌘K）和设置（⌘,）在菜单和快捷键里。
/// 决策 A：不显示播放状态，也不提供朗读控制；朗读只通过官方界面开始和停止。
struct WebBar: View {
    let onClose: () -> Void
    let onNewChat: () -> Void
    let onToggleMode: () -> Void
    /// 双击空白处，和系统标题栏一样（见 BarDoubleClick）。
    let onDoubleClick: () -> Void
    /// 空白处每次按下：第几下（系统给的 clickCount）、窗口有没有被拖动。写进日志，查双击没反应。
    var onBarPress: (_ clickCount: Int, _ moved: Bool) -> Void = { _, _ in }
    /// 关闭按钮右边的返回箭头，只在 state.showsBack 时出现。
    var onBack: () -> Void = {}
    @ObservedObject var state: ToolbarState
    @ObservedObject var appearance: PageAppearance
    /// 关闭按钮右边的闪电。测试和预览里换成指定的图。
    var icon: NSImage = BarIdentity.bolt
    @ObservedObject private var languages = LanguageController.shared

    var body: some View {
        let hide = L10n.string("bar.hideWindow"), newChat = L10n.string("menu.newChat")
        let toggle = L10n.string(state.quick ? "bar.toFull" : "bar.toQuick")
        let back = L10n.string("menu.back")
        HStack(spacing: 10) {
            GlassCircleButton(symbol: "xmark", label: hide, help: Self.hideHelp(state.hideShortcut), action: onClose)
            // 只在不是聊天页面、并且能后退时出现（例如未登录时点进的介绍页；登录后的 /gpts、分享页等也一样）；
            // 聊天页面上这一条和以前一样。
            if state.showsBack {
                GlassCircleButton(symbol: "chevron.left", label: back,
                                  help: L10n.format("format.withShortcut", back, HistoryNavigation.shortcutName(.back)),
                                  action: onBack)
            }
            BarIdentity(icon: icon)
            Spacer(minLength: 0)
            GlassCircleButton(symbol: "square.and.pencil", label: newChat, help: L10n.format("format.withShortcut", newChat, "⌘N"),
                              action: onNewChat)
            GlassCircleButton(symbol: state.quick ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                              label: toggle, help: L10n.format("format.withShortcut", toggle, state.modeKeyLabel),
                              action: onToggleMode)
        }
        .padding(.horizontal, 12)
        .frame(height: WebBar.height)
        .frame(maxWidth: .infinity)
        // 空白处拖动、双击窗口：这一条占了原来标题栏的位置。
        .background {
            BarBackground(color: Color(nsColor: appearance.background ?? .windowBackgroundColor))
                .overlay(BarDragArea(onDoubleClick: onDoubleClick, onPress: onBarPress))
        }
    }

    static let height: CGFloat = 52

    /// 左上角 × 的提示：“隐藏窗口（键）”，键是 ToolbarState.hideShortcut（3.11：一个标签页 ⌘W，多个 ⇧⌘W）；没有键时只有“隐藏窗口”。
    static func hideHelp(_ shortcut: String?, in language: AppLanguage? = nil) -> String {
        let hide = L10n.string("bar.hideWindow", in: language)
        return shortcut.map { L10n.format("format.withShortcut", in: language, hide, $0) } ?? hide
    }
}

/// 关闭按钮右边的闪电和应用名：这一条和别的聊天应用的窗口长得太像，容易点错，靠它认出是哪个应用（用户 2026-11-18）。
/// 闪电和菜单栏图标是同一张模板图，和名字一样是灰色。试过应用图标（白底方块和圆形按钮并排不协调）、
/// 团子线条和实心团子（太抢眼），用户定为只放闪电。
/// 只是标识：不收鼠标事件，这一块仍然可以拖动和双击；辅助功能里窗口标题已经是应用名，不再重复。
/// 窗口窄时名字可以被挤短，闪电不缩。
struct BarIdentity: View {
    let icon: NSImage

    var body: some View {
        HStack(spacing: 5) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: BarIdentity.iconSide, height: BarIdentity.iconSide)
            Text(BarIdentity.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static let name = "Classic Companion"
    /// 菜单栏图标的原始大小。
    static let iconSide: CGFloat = 18

    /// 菜单栏用的那张闪电模板图。没打包运行时没有这个资源，和菜单栏一样退回系统符号。
    static var bolt: NSImage {
        let image = NSImage(named: "MenuBarIconTemplate")
            ?? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

/// 顶部一条的底：上沿是半透明磨砂，透出窗口后面的桌面；往下渐变成页面底色，下沿和页面连成一块（用户 2026-11-08）。
/// 浅深色跟着这一条的外观（页面颜色）走。
private struct BarBackground: View {
    let color: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let frost = scheme == .dark ? BarFrost.dark : BarFrost.light
        ZStack {
            BehindWindowBlur()
            LinearGradient(stops: frost.frostStops.map { .init(color: frost.tint.color.opacity($0.opacity), location: $0.location) },
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: frost.page.map { .init(color: color.opacity($0.opacity), location: $0.location) },
                           startPoint: .top, endPoint: .bottom)
        }
    }
}

/// 磨砂浓度。1329：透感不明显（`.titlebar` 材质，上沿叠 20% 页面底色）。1347：太透（`.fullScreenUI`，上沿什么都不叠）。
/// 用户要“加一些白色的磨砂”：上沿叠一层白色，往下淡掉。深色里白色多了像一条灰带，改为少量白色加一点页面底色。
/// 1407：用户说渐变不够自然。两层都改成同一条缓动曲线，两端斜率为 0，没有折点，落到下沿时看不出线。
/// 1606：用户说“Darkmode 下面透明区域应该是黑色底色”。深色的磨砂改成黑色：白 12% 看着是一层灰，比页面亮；
/// 黑 30% 仍偏灰，黑 70% 几乎不透，取黑 50%。
/// 浓度是在彩色条纹上并排截图挑的（2026-11-08）。
struct BarFrost {
    enum Tint: Equatable {
        case white, black
        var color: Color { self == .white ? .white : .black }
    }

    /// 磨砂的底色。
    let tint: Tint
    /// 上沿磨砂底色的不透明度，到下沿为 0。
    let frost: Double
    /// 上沿页面底色的不透明度，到下沿为 1。
    let pageTop: Double

    static let light = BarFrost(tint: .white, frost: 0.35, pageTop: 0)
    static let dark = BarFrost(tint: .black, frost: 0.5, pageTop: 0.25)

    /// 0（上沿）到 1（下沿）。smootherstep 两端斜率为 0；先取 t 的 1.4 次方，变化偏到下半段，上半部分保持透。
    nonisolated static func ease(_ t: Double) -> Double {
        let u = pow(min(max(t, 0), 1), 1.4)
        return u * u * u * (u * (u * 6 - 15) + 10)
    }

    private static let locations = (0...24).map { Double($0) / 24 }

    var page: [(opacity: Double, location: Double)] {
        Self.locations.map { (pageTop + (1 - pageTop) * Self.ease($0), $0) }
    }

    var frostStops: [(opacity: Double, location: Double)] {
        Self.locations.map { (frost * (1 - Self.ease($0)), $0) }
    }
}

/// 顶部空白处：按住拖动窗口，双击按系统设置处理。
/// 直接收 AppKit 的鼠标事件，是不是双击用系统给的 clickCount，和系统标题栏一样，第二下按下就生效。
/// 1329 用的 SwiftUI 拖动手势和双击手势会互相抢：两下之间手稍微一动，双击就不算了。
private struct BarDragArea: NSViewRepresentable {
    let onDoubleClick: () -> Void
    let onPress: (Int, Bool) -> Void

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ view: DragView, context: Context) {
        view.onDoubleClick = onDoubleClick
        view.onPress = onPress
    }

    final class DragView: NSView {
        var onDoubleClick: () -> Void = {}
        var onPress: (Int, Bool) -> Void = { _, _ in }

        override var mouseDownCanMoveWindow: Bool { false }
        // 窗口不在前面时，第一下也能拖，和标题栏一样。
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            let before = window?.frame.origin
            switch event.clickCount {
            case 1: window?.performDrag(with: event)
            case 2: onDoubleClick()
            default: break
            }
            onPress(event.clickCount, window?.frame.origin != before)
        }
    }
}

/// 窗口后面的内容模糊后透出来。浅深色跟着这一条的外观（页面颜色）走。
/// `.fullScreenUI` 比 `.titlebar` 透：后面的颜色看得出来（2026-11-08 并排截图比较）。
private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .fullScreenUI
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// 双击顶部空白处做什么：跟随“系统设置 → 桌面与程序坞 → 连按窗口标题栏”。
/// 缩放、填充（默认）和系统标题栏一样：窗口铺满屏幕的可用区域，再双击回到原来的大小（用户 2026-11-30：
/// 完整窗口还不够大时双击反而缩成小窗；小窗和完整窗口之间用右上角的按钮切换）。最小化就最小化；“不执行任何操作”就不动。
enum BarDoubleClick: Equatable {
    case zoom, minimize, none

    static func action(systemSetting: String?) -> BarDoubleClick {
        switch systemSetting {
        case "Minimize": .minimize
        case "None": .none
        default: .zoom
        }
    }

    static var current: BarDoubleClick {
        action(systemSetting: UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick"))
    }
}

/// 圆形玻璃按钮。macOS 26 起用系统的 Liquid Glass，之前的系统用半透明材质。
/// 玻璃上叠一层底色，鼠标移上去时更实、稍微放大（用户 1501：“可读性有点差”）。
struct GlassCircleButton: View {
    let symbol: String
    let label: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    /// 1442 是 32 点，用户说有点小（2026-11-08）。顶部一条 52 点高，上下各留 8 点。
    static let size: CGFloat = 36

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: Self.size, height: Self.size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(GlassCircle(hovering: hovering))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
        .accessibilityLabel(label)
    }
}

/// 按钮底色、边和悬停放大。浅色：白底，黑色图标；深色：浅灰底，白色图标。数值在彩色条纹上截图挑的。
struct GlassButtonLook: Equatable {
    /// 底色不透明度（浅色是白，深色是白叠在深色上）。
    let fill: Double
    /// 边线不透明度（浅色是黑，深色是白）。
    let stroke: Double
    let shadow: Double
    let scale: Double

    init(dark: Bool, hovering: Bool) {
        switch (dark, hovering) {
        case (false, false): (fill, stroke, shadow, scale) = (0.72, 0.10, 0.12, 1)
        case (false, true): (fill, stroke, shadow, scale) = (0.95, 0.18, 0.2, 1.06)
        case (true, false): (fill, stroke, shadow, scale) = (0.14, 0.14, 0.25, 1)
        case (true, true): (fill, stroke, shadow, scale) = (0.26, 0.24, 0.35, 1.06)
        }
    }
}

struct GlassCircle: ViewModifier {
    let hovering: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let look = GlassButtonLook(dark: dark, hovering: hovering)
        let filled = content
            .background(Circle().fill(Color.white.opacity(look.fill)))
            .overlay(Circle().strokeBorder((dark ? Color.white : Color.black).opacity(look.stroke), lineWidth: 0.5))
        Group {
            if #available(macOS 26, *) {
                filled.glassEffect(.regular.interactive(), in: .circle)
            } else {
                filled.background(.regularMaterial, in: Circle())
            }
        }
        .shadow(color: .black.opacity(look.shadow), radius: hovering ? 4 : 3, y: 1)
        .scaleEffect(look.scale)
    }
}

@MainActor
final class ToolbarState: ObservableObject {
    @Published var quick = true
    /// 小窗和完整窗口切换键，工具条提示用。
    @Published var modeKeyLabel = HotKeyCombo.modeStandard.label
    /// 关闭按钮右边的返回箭头（见 HistoryNavigation.showsBackButton）。
    @Published var showsBack = false
    /// 左上角 × 的提示里写的键（3.11，TabMenus 跟着标签页的个数改）：一个标签页是 ⌘W（和原来一样），多个是 ⇧⌘W；
    /// nil 时不写键（⇧⌘W 是用户自己的键）。
    @Published var hideShortcut: String? = "⌘W"
}

/// 页面第一次加载完之前盖在网页上。底色用窗口此刻的页面颜色（上次记下的，和顶部一条、窗口底色同一个），
/// 没有记下时跟随系统。图标跟随应用图标资源，换正式图标时不用改这里。
/// 两种样子（kind）只差图标、应用名和进度圈的大小：启动画面有图标和应用名，进度圈是小的（16 点）；
/// 新标签页的遮挡只有页面底色和进度圈，进度圈是普通大小（32 点，小的那个看不清，用户 2026-11-22）。底色、外观都一样。
struct LaunchScreen: View {
    @ObservedObject var appearance: PageAppearance
    /// 哪一种遮挡的样子。不指定是启动画面（原来的样子）。
    var kind = PageLoadState.CoverKind.launch
    /// 遮挡结束后淡出的那层用：底色固定，不再跟着页面颜色变（文字和图标的外观由宿主视图固定）。
    var fixedBackground: NSColor?
    @ObservedObject private var languages = LanguageController.shared

    var body: some View {
        VStack(spacing: 16) {
            if kind == .launch {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                Text("Classic Companion").font(.title3.weight(.semibold))
            }
            ProgressView()
                .controlSize(kind == .newTab ? .regular : .small)
                .accessibilityLabel(L10n.string("launch.opening"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: fixedBackground ?? appearance.background ?? .textBackgroundColor))
    }
}

@MainActor
final class LoadProblemModel: ObservableObject {
    @Published var status: LoadRecovery.Status = .hidden
    var onReload: () -> Void = {}
}

/// 加载失败、窗口里没有页面时盖在网页上，代替一片空白（2026-11-11 开机白屏）。页面加载成功就收起。
struct LoadProblemView: View {
    @ObservedObject var model: LoadProblemModel
    @ObservedObject var appearance: PageAppearance
    /// 收起后淡出的那层用：底色固定，不再跟着页面颜色变（文字和图标的外观由宿主视图固定）。
    var fixedBackground: NSColor?
    @ObservedObject private var languages = LanguageController.shared

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(L10n.string("load.problem.title")).font(.title3.weight(.semibold))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if model.status == .connecting {
                ProgressView().controlSize(.small)
            } else {
                Button(L10n.string("menu.reload")) { model.onReload() }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: fixedBackground ?? appearance.background ?? .textBackgroundColor))
    }

    private var detail: String {
        switch model.status {
        case .connecting: L10n.string("load.problem.connecting")
        case .waiting: L10n.string("load.problem.waiting")
        case .stopped, .hidden: L10n.string("load.problem.stopped")
        }
    }
}

/// 诊断窗口的日志列表要不要跟到最底下：用户本来就在底部才跟着新行走；往上翻看旧行时不拉回去，翻回底部再接着跟。
/// 窗口第一次出现时从底部开始。只有可见区域移动了（用户滚动、程序滚到底、系统把位置夹在边上）才重新判断在不在底部；
/// 内容变长、窗口变矮这类尺寸变化不算用户离开——新行刚把列表撑长、滚到底还没落地的那一刻，看上去也不在底部。
/// 跟随时尺寸一变，只要没贴到内容末端就再滚一次，不按“差一行以内”放过：列表的可见区域是从顶上量的，
/// 窗口变矮时底边往上收，拖动窗口一次只收几点，每一步都在一行以内，放过的话最后一行会被遮住大半。
/// 可见区域单独移动（用户滚动、滚动落地）从不要求再滚，所以滚动落地本身不会引出下一次滚动；
/// 每次滚动都对应一次尺寸变化（或第一次排好、最后一行变了），不会自己循环。
/// 用引用类型：滚动时每帧都调用 `moved(to:)`，改它不该让整个窗口重算。
final class LogFollow {
    /// 列表滚动的竖直几何量，单位点。offset 是可见区域顶边在内容里的位置。
    struct Position: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var containerHeight: CGFloat
        var bottomInset: CGFloat = 0
    }

    /// 最后一行的身份和次数。新行（缓冲满 300 行以后也一样）和合并的重复行都会让它变；
    /// 只看条数的话，满 300 行以后就不变了，合并重复也从来不变。
    struct Tail: Equatable {
        let id: UUID?
        let count: Int

        init(_ entries: [Diagnostics.Entry]) {
            id = entries.last?.id
            count = entries.last?.count ?? 0
        }
    }

    /// 用户滚动时，离末端不超过这么多点就算在底部（停止或接着跟随）。约一行。
    static let tolerance: CGFloat = 24

    /// 跟随时滚到的位置是内容末端（列表底下约 10 点的留白也露出来，和用户自己滚到底一样）；
    /// 差不到 1 点（像素取整）算已经贴到末端。
    static let endSlack: CGFloat = 1

    /// 最后一行变了时要不要滚到底。一开始是 true，所以第一次出现时从底部开始。
    private(set) var following = true
    private var last: Position?

    /// 可见区域底边到内容末端还差多少点；滚过了头是负数。
    static func distanceToEnd(_ p: Position) -> CGFloat {
        p.contentHeight + p.bottomInset - (p.offset + p.containerHeight)
    }

    static func isAtBottom(_ p: Position) -> Bool { distanceToEnd(p) <= tolerance }

    static func isAtEnd(_ p: Position) -> Bool { distanceToEnd(p) <= endSlack }

    /// 列表的几何量变了。返回 true 表示要滚到内容末端。
    func moved(to p: Position) -> Bool {
        // 还没排版（高度是 0）时不判断。
        guard p.contentHeight > 0, p.containerHeight > 0 else { return false }
        defer { last = p }
        // 第一次排好：还在跟随就滚到末端。
        guard let last else { return following && !Self.isAtEnd(p) }
        let resized = p.contentHeight != last.contentHeight || p.containerHeight != last.containerHeight
            || p.bottomInset != last.bottomInset
        if p.offset != last.offset {
            if Self.isAtBottom(p) {
                following = true
            } else if p.offset < last.offset {
                following = false
                return false
            }
            // 只有可见区域移动（用户滚动、滚动落地）：不再滚，不跟用户抢。
            // 往下移了但还没到底（比如滚动落地时最后一行很高）也保持原样。
            if !resized { return false }
            // 同一步里尺寸也变了（滚动落地的同时窗口又变矮）：下面照尺寸变化处理。
        }
        // 尺寸变了：还在跟随就滚回末端。
        return following && !Self.isAtEnd(p)
    }
}

extension LogFollow.Position {
    init(_ geometry: ScrollGeometry) {
        self.init(offset: geometry.contentOffset.y, contentHeight: geometry.contentSize.height,
                  containerHeight: geometry.containerSize.height, bottomInset: geometry.contentInsets.bottom)
    }
}

struct DiagnosticsView: View {
    @ObservedObject var diagnostics: Diagnostics
    let build: String
    let onCollect: () -> Void
    let onExperiment: (ExperimentKind) -> Void
    @State private var rate = 1.5
    @State private var follow = LogFollow()
    @ObservedObject private var languages = LanguageController.shared

    /// 窗口里的标签和按钮按界面语言；数值、页面类型、选择器这些机器字段原样显示。复制的报告保持原来的中文字段名。
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.string("diag.title")).font(.headline)
                Spacer()
                Button(L10n.string("diag.collect"), action: onCollect)
                    .help(L10n.string("diag.collect.help"))
                Button(L10n.string("diag.copyReport")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diagnostics.report(build: build), forType: .string)
                }
                .help(L10n.string("diag.copyReport.help"))
                Button(L10n.string("diag.copyLog")) {
                    let style = timeStyle
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Diagnostics.logText(diagnostics.entries) { $0.formatted(style) }, forType: .string)
                }
                .help(L10n.string("diag.copyLog.help"))
                Button(L10n.string("diag.resetGateC")) { diagnostics.resetCycleCounters() }
            }
            let c = diagnostics.capabilities
            let page = Self.pageTexts(diagnostics)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row(L10n.string("diag.row.build"), build)
                row(L10n.string("diag.row.hotkey"), GlobalHotKey.statusText(diagnostics.hotKeyRegistration).string())
                row(L10n.string("diag.row.dataStore"),
                    L10n.string(diagnostics.dataStoreIsPersistent ? "diag.dataStore.persistent" : "diag.dataStore.ephemeral"))
                row(L10n.string("diag.row.page"), page.page)
                row(L10n.string("diag.row.input"), L10n.format("diag.input.value", String(c.inputFound), String(c.inputFocused)))
                row(L10n.string("diag.row.messages"),
                    L10n.format("diag.messages.value", L10n.plural("diag.messageCount", c.messageCount), c.assistantCount,
                                String(c.streaming), String(c.overlayOpen)))
                row(L10n.string("diag.row.selectors"), c.selectorHits)
                row(L10n.string("diag.row.gateC"),
                    L10n.format("diag.gateC.value", diagnostics.hotKeyCount, diagnostics.showCount, diagnostics.hideCount,
                                diagnostics.activateCount, diagnostics.modeSwitchCount, diagnostics.focusRestoreOK,
                                diagnostics.focusRestoreFailed))
                row(L10n.string("diag.row.frontApps"), diagnostics.appDistribution.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: ", "))
                row(L10n.string("diag.row.inputFocus"), diagnostics.inputFocusResults.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: ", "))
            }
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)

            GroupBox(L10n.string("diag.readAloud")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(page.media)
                    Text(page.structure).lineLimit(6)
                    Text(page.rate).lineLimit(3)
                    Divider()
                    Text(L10n.string("diag.experiments.warning"))
                        .font(.caption).foregroundStyle(.orange)
                    HStack {
                        Button(L10n.string("diag.exp.measure")) { onExperiment(.measure) }
                        Button(L10n.string("diag.exp.suspend")) { onExperiment(.suspendAll) }
                        Button(L10n.string("diag.exp.resume")) { onExperiment(.resumeAll) }
                        Button(L10n.string("diag.exp.pauseAll")) { onExperiment(.pauseAll) }
                    }
                    HStack {
                        Picker("DOM playbackRate", selection: $rate) {
                            ForEach([0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { Text(String(format: "%.2f", $0)).tag($0) }
                        }
                        .fixedSize()
                        Button(L10n.string("diag.exp.setRate")) { onExperiment(.setRate(rate)) }
                    }
                    ForEach(Array(page.experiments.enumerated()), id: \.offset) { Text($0.element).font(.caption2) }
                }
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            ScrollViewReader { proxy in
                List {
                    ForEach(diagnostics.entries) { e in
                        Text(e.line(time: e.date.formatted(timeStyle)))
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    // 末端标记：跟随时滚到这里。
                    Color.clear.frame(height: 1).listRowInsets(EdgeInsets()).id(Self.logEnd)
                }
                .onScrollGeometryChange(for: LogFollow.Position.self, of: LogFollow.Position.init) { _, position in
                    // 这个回调在排版当中。第一次排好时在这里直接滚会被列表丢掉，所以放到下一轮主循环。
                    // 轮到它时再看一次：这中间用户往上翻了，就不再拉回末端。
                    if follow.moved(to: position) { DispatchQueue.main.async { if follow.following { scrollToEnd(proxy) } } }
                }
                .onChange(of: LogFollow.Tail(diagnostics.entries)) {
                    if follow.following { scrollToEnd(proxy) }
                }
            }
        }
        .padding(14)
        .environment(\.locale, languages.locale)
        .frame(minWidth: 720, minHeight: 680)
    }

    /// 窗口里说某一个页面的那几样，每样前面带上它是哪个标签页的（Diagnostics.owner：写下它时绑定的那个，不是现在选中的；
    /// 那个标签页关闭了就说“已关闭的”）。只有创建序号，没有标题、地址、内容。body 照这些显示，测试核对的也是这些（不开窗口）。
    /// 最近一次回答提取窗口里本来不显示，这里也不加。
    struct PageTexts: Equatable {
        /// 页面能力那一份快照的“页面”一行（页面类型和位置）。同一份快照的输入框、消息、选择器几行紧跟在下面，不再重复标。
        var page: String
        var media: String
        var structure: String
        var rate: String
        /// 最近 6 条实验记录，每条带它自己的标签页（按 experimentTabs 一一对应，和报告一样）。
        var experiments: [String]
    }

    static func pageTexts(_ d: Diagnostics, in language: AppLanguage? = nil) -> PageTexts {
        let c = d.capabilities
        return PageTexts(
            page: tagged("\(c.pageKind) · \(c.location)", d.owner(c.tab), in: language),
            media: tagged(L10n.format("diag.readAloud.media", in: language, d.webMediaState), d.owner(d.webMediaStateTab), in: language),
            structure: tagged(L10n.format("diag.readAloud.structure", in: language, shown(d.readAloudEvidence, in: language)),
                              d.owner(d.readAloudEvidenceTab), in: language),
            rate: tagged(L10n.format("diag.readAloud.rate", in: language, shown(d.mediaMeasurement, in: language)),
                         d.owner(d.mediaMeasurementTab), in: language),
            experiments: zip(d.experiments, d.experimentTabs).suffix(6).map { tagged($0, d.owner($1), in: language) })
    }

    /// text 前面加上它是哪个标签页的：“【标签页 N】”，那个标签页关闭了是“【已关闭的标签页 N】”（按界面语言，diag.tab.*）。
    /// 放在前面：结构、速率那几行很长、限了行数，放在末尾会被截掉。没有标签页的（nil）照原样。
    static func tagged(_ text: String, _ owner: Diagnostics.TabOwner?, in language: AppLanguage? = nil) -> String {
        guard let owner else { return text }
        return owner.closed ? L10n.format("diag.tab.closed", in: language, owner.number, text)
                            : L10n.format("diag.tab.open", in: language, owner.number, text)
    }

    private static let logEnd = "log-end"

    /// 滚到内容末端：让最后一行之后的末端标记对齐可见区域顶边，列表滚不了那么远，就停在末端，连底下的留白一起露出来。
    /// 不对齐最后一行本身：对齐它的顶边时，那一行比列表还高就停在它的开头，末尾还在下面；
    /// 对齐它的下沿又比末端差约 10 点，跟随规则会当成没到底。
    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        proxy.scrollTo(Self.logEnd, anchor: .top)
    }

    /// 日志列表和复制的日志用同一种时间写法，跟界面语言。
    private var timeStyle: Date.FormatStyle {
        Date.FormatStyle(date: .omitted, time: .standard).locale(languages.locale)
    }

    /// 还没采集、没测量时，报告里写的是固定的中文；窗口里按界面语言显示。
    private static func shown(_ value: String, in language: AppLanguage?) -> String {
        switch value {
        case Diagnostics.notCollected: L10n.string("diag.notCollected", in: language)
        case Diagnostics.notMeasured: L10n.string("diag.notMeasured", in: language)
        default: value
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v.isEmpty ? "-" : v).lineLimit(3)
        }
    }
}
