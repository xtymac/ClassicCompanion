import Foundation

/// 日志脱敏：只保留 host 与路径类别，不记录对话 ID、query、fragment。
/// - 不是 http(s) 的地址（mailto:、tel: 等）只写协议名：冒号后面就是邮箱、号码这类内容。
/// - 路径的第一段只对 ChatGPT 和 OpenAI 自己的主机保留（/log-in、/share 这类页面类别）；别的网站的第一段
///   可能是用户名之类，一律写成 /<other>。
public enum Redactor {
    public static func describe(_ url: URL?) -> String {
        guard let url else { return "<nil>" }
        guard let scheme = url.scheme else { return "<invalid>" }
        guard scheme == "http" || scheme == "https" else { return "\(scheme.lowercased()):<…>" }
        let host = url.host ?? "<no-host>"
        let parts = url.path.split(separator: "/")
        let kind: String
        if parts.isEmpty {
            kind = "/"
        } else if parts.first == "c" {
            kind = "/c/<id>"
        } else if parts.first == "g" {
            kind = parts.contains("c") ? "/g/<gpt>/c/<id>" : "/g/<gpt>"
        } else if isOwnHost(host) {
            // 只保留第一段路径，其余省略
            kind = "/\(parts[0])/…"
        } else {
            kind = "/<other>"
        }
        let q = (url.query?.isEmpty == false) ? "?<redacted>" : ""
        return "\(scheme)://\(host)\(kind)\(q)"
    }

    /// ChatGPT 和 OpenAI 自己的主机（含子域名）：路径第一段是页面类别，可以留。
    private static func isOwnHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return ["chatgpt.com", "openai.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
