import Foundation

/// 主框架导航的分类结果。子框架（iframe，例如 Cloudflare 验证）由网页自行管理，不经过此分类。
public enum NavigationKind: Equatable, Sendable {
    /// ChatGPT 聊天页面（应用内加载）
    case chat
    /// 认证相关页面（应用内加载，用户自行完成登录）
    case auth
    /// 其他外部链接（交给系统默认浏览器）
    case external
    /// 不处理的 scheme（例如 javascript:、file:）
    case blocked
}

public enum NavigationPolicy {
    /// 聊天主站
    static let chatHosts: Set<String> = ["chatgpt.com"]

    /// 登录流程可能经过的域名。仅用于“在应用内继续加载”，应用不会读取这些页面的内容或凭证。
    static let authHostSuffixes: [String] = [
        "openai.com",              // auth.openai.com / auth0.openai.com
        "accounts.google.com",
        "appleid.apple.com",
        "idmsa.apple.com",
        "login.microsoftonline.com",
        "login.live.com",
        "account.live.com",
        "challenges.cloudflare.com",
    ]

    public static func classify(_ url: URL?) -> NavigationKind {
        guard let url, let scheme = url.scheme?.lowercased() else { return .blocked }
        switch scheme {
        case "about", "blob", "data":
            // about:blank 等由 WebKit 内部使用，视为当前页面的一部分
            return .chat
        case "https":
            break
        case "http", "mailto", "tel":
            return .external
        default:
            return .blocked
        }
        guard let host = url.host?.lowercased() else { return .blocked }
        if chatHosts.contains(host) || chatHosts.contains(where: { host.hasSuffix("." + $0) }) {
            return .chat
        }
        if authHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) || isGoogleAccountsHost(host) {
            return .auth
        }
        return .external
    }

    /// Google 登录完成后会跳转到地区账号域名（例如 accounts.google.co.jp）和 accounts.youtube.com 写入登录状态。
    /// 2026-11-03 实测：缺少地区域名时，跳转被交给外部浏览器，登录流程中断（Google 400）。
    /// 只认 Google 自己公布的地区域名（googleRegionSuffixes）。原来只看形状（accounts.google. 后面一两段、每段两三个字母），
    /// 别人注册的域名也能长成这样（例如 accounts.google.evl.io），会被当成登录页留在应用里加载（2026-12-21 复查）。
    static func isGoogleAccountsHost(_ host: String) -> Bool {
        if host == "accounts.youtube.com" { return true }
        let prefix = "accounts.google."
        guard host.hasPrefix(prefix) else { return false }
        return googleRegionSuffixes.contains(String(host.dropFirst(prefix.count)))
    }

    /// google. 后面的地区后缀，取自 Google 公布的清单 https://www.google.com/supported_domains（2026-12-21，187 个）。
    /// 清单里没有的新地区域名会被交给外部浏览器（登录在那一步中断）：出现时在这里补上。
    static let googleRegionSuffixes: Set<String> = [
        "ad", "ae", "al", "am", "as", "at", "az", "ba", "be", "bf", "bg", "bi", "bj", "bs", "bt", "by", "ca", "cat", "cd", "cf",
        "cg", "ch", "ci", "cl", "cm", "cn", "co.ao", "co.bw", "co.ck", "co.cr", "co.id", "co.il", "co.in", "co.jp", "co.ke",
        "co.kr", "co.ls", "co.ma", "co.mz", "co.nz", "co.th", "co.tz", "co.ug", "co.uk", "co.uz", "co.ve", "co.vi", "co.za",
        "co.zm", "co.zw", "com", "com.af", "com.ag", "com.ar", "com.au", "com.bd", "com.bh", "com.bn", "com.bo", "com.br",
        "com.bz", "com.co", "com.cu", "com.cy", "com.do", "com.ec", "com.eg", "com.et", "com.fj", "com.gh", "com.gi", "com.gt",
        "com.hk", "com.jm", "com.kh", "com.kw", "com.lb", "com.ly", "com.mm", "com.mt", "com.mx", "com.my", "com.na", "com.ng",
        "com.ni", "com.np", "com.om", "com.pa", "com.pe", "com.pg", "com.ph", "com.pk", "com.pr", "com.py", "com.qa", "com.sa",
        "com.sb", "com.sg", "com.sl", "com.sv", "com.tj", "com.tr", "com.tw", "com.ua", "com.uy", "com.vc", "com.vn", "cv",
        "cz", "de", "dj", "dk", "dm", "dz", "ee", "es", "fi", "fm", "fr", "ga", "ge", "gg", "gl", "gm", "gr", "gy", "hn", "hr",
        "ht", "hu", "ie", "im", "iq", "is", "it", "je", "jo", "kg", "ki", "kz", "la", "li", "lk", "lt", "lu", "lv", "md", "me",
        "mg", "mk", "ml", "mn", "mu", "mv", "mw", "ne", "nl", "no", "nr", "nu", "pl", "pn", "ps", "pt", "ro", "rs", "ru", "rw",
        "sc", "se", "sh", "si", "sk", "sm", "sn", "so", "sr", "st", "td", "tg", "tl", "tm", "tn", "to", "tt", "vu", "ws",
    ]

    /// Google 登录请求（accounts.google.com 的 /o/oauth2/auth、/o/oauth2/v2/auth，带 client_id）没有 prompt 参数时，
    /// 返回补上 prompt=select_account 的地址；别的都是 nil（不改）。
    /// 应用里已经登录着一个 Google 账号时，没有这个参数 Google 不问就用它继续，用户换不了账号（用户 12-10 反馈）。
    /// 只在查询串末尾加一段，原来的参数和编码一个字不动；已经有 prompt（不管什么值）的不改，所以改过的地址不会再改一遍。
    public static func googleSignInAskingForAccount(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https", url.host?.lowercased() == "accounts.google.com",
              url.path == "/o/oauth2/auth" || url.path == "/o/oauth2/v2/auth",
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = comps.percentEncodedQuery, let items = comps.queryItems,
              items.contains(where: { $0.name == "client_id" }),
              !items.contains(where: { $0.name.lowercased() == "prompt" }) else { return nil }
        comps.percentEncodedQuery = query + "&prompt=select_account"
        return comps.url
    }

    /// 是否为主站首页（新对话页，路径 / 或空），https、主站域名。query 和 fragment 不看。标签栏显示“新聊天”用（TabBarRules）。
    public static func isNewChatPage(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), chatHosts.contains(host) else { return false }
        return url.path.isEmpty || url.path == "/"
    }

    /// 是否为聊天页面：主站的首页（新对话，路径 /）、对话（/c/<id>）和 GPT（/g/<gpt>、/g/<gpt>/c/<id>）。
    /// 就是 Redactor 单独列出的那几类路径；主站的其他路径（例如 /pricing、/auth/login）、认证页面、
    /// 其他网站和 about:、data: 页面都不是。和 restorableConversationURL、适配器的 onChatPage 一样只认 https 和主站域名。
    /// 只看路径：query 和 fragment（例如 /?model=…、/#settings）不改变结果。
    public static func isChatPage(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), chatHosts.contains(host) else { return false }
        guard let first = url.path.split(separator: "/").first else { return true }
        return first == "c" || first == "g"
    }

    /// 是否为可恢复的对话 URL（/c/<id> 或 /g/<gpt>/c/<id>）。返回去掉 query/fragment 的 URL。
    /// 查询参数里带临时聊天参数的（isTemporaryChat(_:)）不管路径都不算：临时聊天不保存，去掉参数后按普通对话再打开不可靠。
    /// 最近关闭的记录（RecentlyClosedTabs）和下次启动恢复的对话地址（lastConversationURL）都经这里，所以两处都不记它
    /// （用户 11-20 裁定：临时聊天不进最近关闭；认不准时，确认不了能恢复的地址不记）。
    /// 真实页面上临时聊天有了对话 id 以后地址还带不带这个参数，还没核对（M1）：不带的话这里认不出来。
    /// 有这条规则以前已经记下的值也认不出来：记下的是去掉查询参数的地址，那时从临时聊天记下的看起来就是普通对话（/c/<id>）。
    /// 启动时直接打开记下的 lastConversationURL，不再经过这里，所以这条规则管不到已经记下的值。
    /// （最近关闭的记录只在内存里，没有以前记下的。）
    public static func restorableConversationURL(_ url: URL?) -> URL? {
        guard let url, classify(url) == .chat, url.scheme == "https",
              let host = url.host?.lowercased(), chatHosts.contains(host), !isTemporaryChat(url) else { return nil }
        let parts = url.path.split(separator: "/")
        let isConversation =
            (parts.count == 2 && parts[0] == "c") ||
            (parts.count == 4 && parts[0] == "g" && parts[2] == "c")
        guard isConversation else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = host
        comps.path = url.path
        return comps.url
    }

    /// 地址是主站的一段对话（/c/<id> 或 /g/<gpt>/c/<id>，https）时返回对话 id，别的都是 nil。查询参数和片段不看，
    /// 临时聊天参数也不看（和 restorableConversationURL 不同：这里只问“是不是、是哪一段对话”）。
    /// 用来认“网页还在要打开的那段对话上”：同一个 id 就算，路径前面多了或少了 /g/<gpt> 也算（ChatTabs 的等对话内容）。
    /// id 不写进日志。
    public static func conversationID(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), chatHosts.contains(host) else { return nil }
        let parts = url.path.split(separator: "/")
        if parts.count == 2, parts[0] == "c" { return String(parts[1]) }
        if parts.count == 4, parts[0] == "g", parts[2] == "c" { return String(parts[3]) }
        return nil
    }

    /// 临时聊天的查询参数名。代码里能找到的地址只有 /?temporary-chat=true（新建临时聊天的首页）。
    static let temporaryChatParameter = "temporary-chat"

    /// 地址的查询参数里有临时聊天参数：不管路径、值（有没有值、是不是 true），名字不分大小写（百分号编码的也认）。
    /// 只看查询参数，片段（#…）里的不算。
    static func isTemporaryChat(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        return items.contains { $0.name.lowercased() == temporaryChatParameter }
    }
}
