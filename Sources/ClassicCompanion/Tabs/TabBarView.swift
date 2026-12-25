import AppKit
import Combine
import SwiftUI
import CompanionCore

/// 标签栏（阶段 4，最小的一版）：顶部一条下面的一行，多于一个标签页时显示（ChatWindowController.setTabBarVisible(_:)）。
/// 32 点高，页面底色，没有分隔线。标签一样宽（TabBarRules.tabWidth），不窄于 120 点：放不下的横向滚动（TabBarHost），＋ 固定在右边；每个标签都是一块胶囊（像 Safari）：
/// 都有一圈细边，不选中的底很淡，鼠标在上面时深一点，选中的明显更深（TabBarView.capsuleLook）。
/// 标题 12 点、一行、放不下在末尾截断；没有标题时是本地化的“新聊天”（tabs.untitled）。鼠标停在标签上时用系统提示显示完整标题（TabBarHost 的提示区域）。
/// 每个标签右边的 × 一直占着位置，只用透明度显隐（鼠标在这个标签上或它是选中的时显示），所以标题不会跟着跳。
/// 鼠标在 × 上时它后面有一个圆底、× 变深（画在 × 那一块里面，不改排版）。
/// 末尾是 ＋，置灰（到上限等，TabBarRules.newTabButton(in:)）时明显变淡；能不能新增在点的那一刻由 ChatTabs 再看。
/// 只读模型（TabBarModel），点按交给模型上的回调（ChatTabs 接上），这里不做决定。
/// 中键点标签关掉它，在宿主视图里做（TabBarHost）。
/// 不做：拖动、右键菜单、换顺序。
/// 不拿键盘焦点：按钮都不可聚焦，宿主视图（TabBarHost）不当第一响应者，网页里的输入框一直留着焦点。
/// 标题是对话内容：这里只显示（读屏也读得到），不写日志。
struct TabBarView: View {
    @ObservedObject var model: TabBarModel
    @ObservedObject var appearance: PageAppearance
    @ObservedObject private var languages = LanguageController.shared
    /// 鼠标在哪个标签上。
    @State private var hovered: TabID?
    /// 鼠标在哪个标签的 × 上。
    @State private var closeHovered: TabID?
    /// 测试用：每个标签的标题那一块在标签栏里的位置（不开窗口量排版）。正式运行时是 nil。
    private let onTitleFrames: (@MainActor @Sendable ([TabID: CGRect]) -> Void)?

    static let height: CGFloat = 32
    /// 选中的标签的胶囊（也是每个标签可点的那一块）的高度。
    static let capsuleHeight: CGFloat = 26
    static let closeSize: CGFloat = 16
    private static let space = "tabBar"

    /// 胶囊的底色和细边（0.5 点）的不透明度。颜色是 primary：宿主视图的外观跟着页面，浅色页面是黑、深色是白。
    /// 细边都一样；底色：不选中 0.05，鼠标在上面 0.08，选中 0.12（鼠标在上面也不变）。
    static func capsuleLook(selected: Bool, hovered: Bool) -> (fill: Double, stroke: Double) {
        (selected ? 0.12 : hovered ? 0.08 : 0.05, 0.12)
    }

    /// 鼠标在 × 上时它后面那个圆底（closeSize 大小）的不透明度。
    static let closeHoverFill = 0.12

    /// hovered：一开始鼠标在哪个标签上，只给测试用（不开窗口没有鼠标）。
    init(model: TabBarModel, appearance: PageAppearance, hovered: TabID? = nil,
         onTitleFrames: (@MainActor @Sendable ([TabID: CGRect]) -> Void)? = nil) {
        self.model = model
        self.appearance = appearance
        _hovered = State(initialValue: hovered)
        self.onTitleFrames = onTitleFrames
    }

    var body: some View {
        GeometryReader { geometry in
            let available = geometry.size.width, count = model.items.count
            let width = TabBarRules.tabWidth(availableWidth: available, tabCount: count)
            HStack(spacing: TabBarRules.gap) {
                HStack(spacing: TabBarRules.gap) {
                    ForEach(model.items) { item in
                        tab(item, width: width)
                    }
                }
                .padding(.leading, TabBarRules.sideMargin)
                .offset(x: -TabBarRules.clampedScroll(model.scroll, availableWidth: available, tabCount: count))
                .frame(width: TabBarRules.tabsViewport(availableWidth: available), height: geometry.size.height, alignment: .leading)
                .clipped()
                // 裁掉的那一段也点不着（clipped 只管画）。
                .contentShape(Rectangle())
                newTabButton
            }
            .frame(width: available, height: geometry.size.height, alignment: .leading)
        }
        .frame(height: Self.height)
        .background(Color(nsColor: appearance.background ?? .windowBackgroundColor))
        .coordinateSpace(.named(Self.space))
        .onPreferenceChange(TitleFrames.self) { [onTitleFrames] frames in
            guard let onTitleFrames else { return }
            MainActor.assumeIsolated { onTitleFrames(frames) }
        }
    }

    private func tab(_ item: TabBarModel.Item, width: CGFloat) -> some View {
        let showsClose = item.isSelected || hovered == item.id
        let closeHighlighted = showsClose && closeHovered == item.id
        let look = Self.capsuleLook(selected: item.isSelected, hovered: hovered == item.id)
        return HStack(spacing: 0) {
            Button { model.onSelect?(item.id) } label: {
                Text(item.title ?? L10n.string("tabs.untitled"))
                    .font(.system(size: 12))
                    .foregroundStyle(item.isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: TitleFrames.self,
                                               value: [item.id: geometry.frame(in: .named(Self.space))])
                    })
                    .padding(.leading, 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityAddTraits(item.isSelected ? .isSelected : [])
            Button { model.onClose?(item.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(closeHighlighted ? .primary : .secondary)
                    .frame(width: Self.closeSize, height: Self.closeSize)
                    .background(Circle().fill(Color.primary.opacity(closeHighlighted ? Self.closeHoverFill : 0)))
                    .padding(.leading, 4)
                    .padding(.trailing, 6)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            // 位置一直留着，只改透明度；看不见时也点不着。
            .opacity(showsClose ? 1 : 0)
            .allowsHitTesting(showsClose)
            .onHover { inside in
                if inside {
                    closeHovered = item.id
                } else if closeHovered == item.id {
                    closeHovered = nil
                }
            }
            .accessibilityLabel(L10n.string("menu.closeTab"))
        }
        .frame(width: width, height: Self.capsuleHeight)
        .background(Capsule()
            .fill(Color.primary.opacity(look.fill))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(look.stroke), lineWidth: 0.5)))
        .onHover { inside in
            if inside {
                hovered = item.id
            } else if hovered == item.id {
                hovered = nil
            }
        }
    }

    private var newTabButton: some View {
        Button { model.onNewTab?() } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: TabBarRules.newTabButtonWidth, height: Self.capsuleHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .opacity(model.newTabButton.dimmed ? 0.3 : 1)
        .focusable(false)
        .accessibilityLabel(L10n.string("menu.newTab"))
    }
}

/// 每个标签的标题那一块在标签栏里的位置（测试量排版用）。
private struct TitleFrames: PreferenceKey {
    static let defaultValue: [TabID: CGRect] = [:]

    static func reduce(value: inout [TabID: CGRect], nextValue: () -> [TabID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 放标签栏的视图：不当第一响应者，点标签栏不把键盘焦点从网页拿走。
/// 中键（buttonNumber 2）点标签关掉它，像浏览器：在一个标签的胶囊里按下、在同一个标签里松开时，走和点 × 同一条路
/// （model.onClose，即 ChatTabs.closeTab(id:)，同样的规则和日志），不管选没选中，也不先选中它。松开时才关：按下后移开就不关，
/// 和浏览器一样。按下、拖动、松开都不交给 SwiftUI（标签上的按钮不会因为中键被点）。＋、空白处：什么都不做。
/// 别的键照常交给 SwiftUI。只有落在标签栏上的事件到这里：网页里的中键不经过这里；侧键（3、4）在窗口的事件监视里就被拿走了
/// （ChatWindowController.handleHistoryMouse，只管 3、4）。
///
/// 悬停提示：鼠标停在一个标签的胶囊上时，系统提示显示它的完整标题（标签上放不下时被截断）。用 AppKit 自己的提示区域
/// （addToolTip(_:owner:userData:)，每个标签一块，位置照 tab(at:) 的同一套排版），不用 SwiftUI 的 .help（在这个窗口里不出现，2026-12-07 实测）。
/// 提示文字在要显示的那一刻才问（view(_:stringForToolTip:point:userData:)），标题变了不用重建；大小、排版、标签数或滚动量变了重建区域。
final class TabBarHost: NSHostingView<TabBarView>, NSViewToolTipOwner {
    override var acceptsFirstResponder: Bool { false }

    /// 这里加的提示区域（只删自己加的，不碰 SwiftUI 可能加的）。
    private var toolTipTags: [NSView.ToolTipTag] = []
    /// 上次建提示区域时的大小、标签数和滚动量，没变就不重建。
    private var toolTipLayout: (size: NSSize, count: Int, scroll: Double)?
    private var itemsWatch: AnyCancellable?
    private var selectionWatch: AnyCancellable?
    /// 现在登记着的提示区域（测试看它跟着大小变）。
    private(set) var registeredToolTipRects: [NSRect] = []

    required init(rootView: TabBarView) {
        super.init(rootView: rootView)
        itemsWatch = rootView.model.$items
            .map(\.count)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshToolTips() }
            }
        selectionWatch = rootView.model.$items
            .sink { [weak self] items in
                MainActor.assumeIsolated { self?.keepScroll(for: items) }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        refreshToolTips()
    }

    // MARK: - 横向滚动

    /// 这一刻真正滚了多少。
    private var scroll: Double {
        TabBarRules.clampedScroll(rootView.model.scroll, availableWidth: bounds.width, tabCount: rootView.model.items.count)
    }

    /// 标签要换成 items（$items 发出来时模型里还是旧的）：换了选中的标签（点、快捷键、新增、关掉），或者选中的原来整个露着、
    /// 关了它左边的会被带到外面去：滚到它整个露出来。别的时候（只是标题变了、用户把选中的滚出去了）不动用户滚到的位置。
    /// 滚动量按新的标签数收一次并写回模型：不然标签关到放得下、以后又多起来时，会跳回早先的位置。
    private func keepScroll(for items: [TabBarModel.Item]) {
        guard bounds.width > 0 else { return }
        let model = rootView.model, old = model.items
        var wanted = TabBarRules.clampedScroll(model.scroll, availableWidth: bounds.width, tabCount: items.count)
        if let index = items.firstIndex(where: \.isSelected) {
            let before = old.firstIndex(where: \.isSelected)
            let sameTab = before.map { old[$0].id == items[index].id } ?? false
            let wasVisible = before.map {
                TabBarRules.isFullyVisible($0, scroll: model.scroll, availableWidth: bounds.width, tabCount: old.count)
            } ?? false
            if !sameTab || wasVisible {
                wanted = TabBarRules.scroll(revealing: index, from: wanted, availableWidth: bounds.width, tabCount: items.count)
            }
        }
        guard wanted != model.scroll else { return }
        model.scroll = wanted
        refreshToolTips()
    }

    /// 滚到选中的标签整个露出来（已经露着就不动）。items：$items 发出来时模型里还是旧的，用发出来的这一份。
    private func revealSelected(in items: [TabBarModel.Item]) {
        guard bounds.width > 0, let index = items.firstIndex(where: \.isSelected) else { return }
        let model = rootView.model
        let wanted = TabBarRules.scroll(revealing: index, from: model.scroll, availableWidth: bounds.width, tabCount: items.count)
        guard wanted != model.scroll else { return }
        model.scroll = wanted
        refreshToolTips()
    }

    /// 窗口变宽变窄（切换小窗和完整窗口）以后，选中的标签还要看得到。
    /// 标签栏开始藏着、高 0，多于一个标签页时才改高度：大小变了也要重建提示区域，不然停在高 0 时的位置（2026-12-08 实测，
    /// 要等标签数变了才出提示）。
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { revealSelected(in: rootView.model.items) }
        refreshToolTips()
    }

    /// 触控板横着滑、鼠标滚轮（只有上下的也算）：滚标签。都放得下时照常往上交。
    override func scrollWheel(with event: NSEvent) {
        let model = rootView.model
        guard TabBarRules.maxScroll(availableWidth: bounds.width, tabCount: model.items.count) > 0 else {
            return super.scrollWheel(with: event)
        }
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let delta = (abs(dx) >= abs(dy) ? dx : dy) * (event.hasPreciseScrollingDeltas ? 1 : Self.wheelStep)
        let wanted = TabBarRules.clampedScroll(scroll - delta, availableWidth: bounds.width, tabCount: model.items.count)
        guard wanted != model.scroll else { return }
        model.scroll = wanted
        refreshToolTips()
    }

    /// 普通滚轮一格（系统报 1 行）滚多少点。
    static let wheelStep: Double = 30

    /// 每个标签的胶囊（本视图的坐标，滚动以后的位置；滚出去的在露出来的那一段外面）。
    func tabRects() -> [NSRect] {
        let count = rootView.model.items.count
        let scroll = scroll
        let width = TabBarRules.tabWidth(availableWidth: bounds.width, tabCount: count)
        guard width > 0 else { return [] }
        let y = bounds.midY - TabBarView.capsuleHeight / 2
        return (0..<count).map { index in
            NSRect(x: TabBarRules.sideMargin + Double(index) * (width + TabBarRules.gap) - scroll, y: y,
                   width: width, height: TabBarView.capsuleHeight)
        }
    }

    private func refreshToolTips() {
        let count = rootView.model.items.count
        let scroll = scroll
        if let last = toolTipLayout, last.size == bounds.size, last.count == count, last.scroll == scroll { return }
        toolTipLayout = (bounds.size, count, scroll)
        toolTipTags.forEach(removeToolTip)
        registeredToolTipRects = tabRects()
        if TabBarRules.maxScroll(availableWidth: bounds.width, tabCount: count) > 0 {
            // 放不下时只登记露出来的那一段：滚到 ＋ 下面、滚出左边的不算。
            let visible = NSRect(x: 0, y: 0, width: TabBarRules.tabsViewport(availableWidth: bounds.width), height: bounds.height)
            registeredToolTipRects = registeredToolTipRects.map { $0.intersection(visible) }.filter { !$0.isEmpty }
        }
        toolTipTags = registeredToolTipRects.map { addToolTip($0, owner: self, userData: nil) }
    }

    /// 提示文字：这一点落在哪个标签上，就是它的完整标题；没有标题时是“新聊天”。
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        toolTip(at: point) ?? ""
    }

    func toolTip(at point: NSPoint) -> String? {
        guard let id = tab(at: point), let item = rootView.model.items.first(where: { $0.id == id }) else { return nil }
        return item.title ?? L10n.string("tabs.untitled")
    }

    /// 中键在哪个标签上按下的（还没松开）。
    private var middlePressed: TabID?

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        middlePressed = tab(at: convert(event.locationInWindow, from: nil))
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDragged(with: event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        let pressed = middlePressed
        middlePressed = nil
        guard let pressed, tab(at: convert(event.locationInWindow, from: nil)) == pressed else { return }
        rootView.model.onClose?(pressed)
    }

    /// 这一点（本视图的坐标）落在哪个标签的胶囊上：横向照 TabBarRules.tabIndex（和 TabBarView 的排版用同一套宽度），
    /// 纵向在居中的 capsuleHeight 那一条里。边距、间距、＋、上下空出来的地方是 nil。
    func tab(at point: NSPoint) -> TabID? {
        guard abs(point.y - bounds.midY) <= TabBarView.capsuleHeight / 2 else { return nil }
        let items = rootView.model.items
        guard let index = TabBarRules.tabIndex(atX: point.x, availableWidth: bounds.width, tabCount: items.count,
                                               scroll: scroll) else { return nil }
        return items[index].id
    }
}
