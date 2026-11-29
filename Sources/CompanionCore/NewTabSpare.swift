import Foundation

/// 备用的新对话页（ChatTabs 预先建好、加载好的一个网页，新增标签页时直接用它）能不能用的规则。
/// 不碰 AppKit / WebKit，不写日志。
public enum NewTabSpare {
    /// 备用页最多留多久（秒）：更久的丢弃，另建一个（网页里的版本、登录状态可能都旧了）。
    public static let maxAge: TimeInterval = 30 * 60

    /// 不能用的原因。
    public enum Staleness: Equatable, Sendable {
        /// 建了超过 maxAge。
        case tooOld
        /// 网页现在不在新对话页（跳到了登录页、加载失败退回没有地址）。还在加载的新对话页（WebKit 开始加载时就报要去的地址）算在。
        case notNewChatPage
    }

    /// 建了 age 秒、网页现在的地址是 url 的备用页能不能用：能用是 nil。先看时间，再看地址。
    /// 网页内容进程终止的不经这里：那时调用方马上丢弃。
    public static func staleness(age: TimeInterval, url: URL?, maxAge: TimeInterval = maxAge) -> Staleness? {
        if age > maxAge { return .tooOld }
        if !NavigationPolicy.isNewChatPage(url) { return .notNewChatPage }
        return nil
    }
}
