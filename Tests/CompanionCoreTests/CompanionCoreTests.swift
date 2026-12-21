import Foundation
import Testing
@testable import CompanionCore

@Suite struct NavigationPolicyTests {
    @Test func chatHosts() {
        #expect(NavigationPolicy.classify(URL(string: "https://chatgpt.com/")) == .chat)
        #expect(NavigationPolicy.classify(URL(string: "https://chatgpt.com/c/abc")) == .chat)
        #expect(NavigationPolicy.classify(URL(string: "https://cdn.chatgpt.com/x.js")) == .chat)
        #expect(NavigationPolicy.classify(URL(string: "about:blank")) == .chat)
    }

    @Test func authHosts() {
        #expect(NavigationPolicy.classify(URL(string: "https://auth.openai.com/log-in")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.com/o/oauth2")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://appleid.apple.com/auth")) == .auth)
    }

    @Test func googleRegionalAccountHosts() {
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.co.jp/accounts/SetSID")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.com.hk/accounts/SetSID")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.de/accounts/SetSID")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.youtube.com/accounts/SetSID")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.evil.example.com/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.c0m/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://www.google.co.jp/search")) == .external)
        // 形状像地区域名、但不在 Google 公布的清单里：别人能注册的域名，不当成登录页。
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.evl.io/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.io/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.com.de/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.co.jp.evil.io/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google./")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.co.uk/accounts/SetSID")) == .auth)
        #expect(NavigationPolicy.classify(URL(string: "https://accounts.google.com.tw/accounts/SetSID")) == .auth)
        #expect(NavigationPolicy.googleRegionSuffixes.count == 187)
    }

    @Test func externalAndBlocked() {
        #expect(NavigationPolicy.classify(URL(string: "https://example.com/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://evilopenai.com/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "https://chatgpt.com.evil.io/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "http://chatgpt.com/")) == .external)
        #expect(NavigationPolicy.classify(URL(string: "file:///etc/passwd")) == .blocked)
        #expect(NavigationPolicy.classify(URL(string: "javascript:alert(1)")) == .blocked)
        #expect(NavigationPolicy.classify(nil) == .blocked)
    }

    /// 顶部返回箭头用：首页、对话和 GPT 是聊天页面，主站的其他路径、认证页面和其他网站不是。
    @Test func chatPages() {
        for url in ["https://chatgpt.com/", "https://chatgpt.com", "https://chatgpt.com/?model=gpt-5",
                    "https://chatgpt.com/#settings/General", "https://chatgpt.com/?temporary-chat=true",
                    "https://chatgpt.com/c/abc-123", "https://chatgpt.com/c/abc-123?x=1#y",
                    "https://chatgpt.com/g/g-abc", "https://chatgpt.com/g/g-abc/c/123", "https://CHATGPT.com/c/1",
                    "https://chatgpt.com/g/g-p-123-project/project"] {
            #expect(NavigationPolicy.isChatPage(URL(string: url)), "\(url)")
        }
    }

    @Test func notChatPages() {
        for url in ["https://chatgpt.com/pricing", "https://chatgpt.com/features/voice", "https://chatgpt.com/auth/login",
                    "https://chatgpt.com/gpts", "https://chatgpt.com/share/abc", "https://chatgpt.com/codex",
                    "https://chatgpt.com/cat", "https://chatgpt.com/library",
                    "https://auth.openai.com/log-in", "https://openai.com/chatgpt/pricing/",
                    "https://accounts.google.com/o/oauth2", "https://cdn.chatgpt.com/c/1", "https://chatgpt.com.evil.io/",
                    "http://chatgpt.com/", "https://example.com/c/1", "about:blank", "data:text/html,x"] {
            #expect(!NavigationPolicy.isChatPage(URL(string: url)), "\(url)")
        }
        #expect(!NavigationPolicy.isChatPage(nil))
    }

    @Test func restorable() {
        let u = NavigationPolicy.restorableConversationURL(URL(string: "https://chatgpt.com/c/123?model=x#y"))
        #expect(u?.absoluteString == "https://chatgpt.com/c/123")
        #expect(NavigationPolicy.restorableConversationURL(URL(string: "https://chatgpt.com/g/g-1/c/9")) != nil)
        #expect(NavigationPolicy.restorableConversationURL(URL(string: "https://chatgpt.com/")) == nil)
        #expect(NavigationPolicy.restorableConversationURL(URL(string: "https://auth.openai.com/c/1")) == nil)
    }

    /// 对话 id：主站的 /c/<id> 和 /g/<gpt>/c/<id>（查询参数、片段不看，临时聊天参数也不看）；别的都是 nil。
    @Test func conversationID() {
        #expect(NavigationPolicy.conversationID(URL(string: "https://chatgpt.com/c/abc?model=x#y")) == "abc")
        #expect(NavigationPolicy.conversationID(URL(string: "https://chatgpt.com/g/g-p-1/c/abc")) == "abc")
        #expect(NavigationPolicy.conversationID(URL(string: "https://chatgpt.com/c/abc?temporary-chat=true")) == "abc")
        for url in ["https://chatgpt.com/", "https://chatgpt.com/g/g-1", "https://chatgpt.com/c", "https://chatgpt.com/c/a/b",
                    "https://auth.openai.com/c/abc", "http://chatgpt.com/c/abc", "https://chatgpt.com.evil.io/c/abc",
                    "https://chatgpt.com/auth/login", "about:blank"] {
            #expect(NavigationPolicy.conversationID(URL(string: url)) == nil, "\(url)")
        }
        #expect(NavigationPolicy.conversationID(nil) == nil)
    }

    /// 查询参数里带临时聊天参数的地址，不管路径、值、名字大小写、在第几个，都不算可恢复（用户 11-20 裁定：
    /// 临时聊天不进最近关闭；认不准时，确认不了能恢复的地址不记）。只在查询参数里认，片段里的不算；别的查询参数照旧去掉。
    @Test func temporaryChatAddressesAreNeverRestorable() {
        let temporary = [
            "https://chatgpt.com/?temporary-chat=true",
            "https://chatgpt.com/c/abc?temporary-chat=true",
            "https://chatgpt.com/g/g-1/c/9?temporary-chat=true",
            "https://chatgpt.com/c/abc?model=x&temporary-chat=true#y",
            "https://chatgpt.com/c/abc?temporary-chat",
            "https://chatgpt.com/c/abc?temporary-chat=false",
            "https://chatgpt.com/c/abc?Temporary-Chat=1",
            "https://chatgpt.com/c/abc?temporary%2Dchat=true",
        ]
        for address in temporary {
            let url = URL(string: address)
            #expect(url.map(NavigationPolicy.isTemporaryChat) == true, "\(address)")
            #expect(NavigationPolicy.restorableConversationURL(url) == nil, "\(address)")
        }
        let ordinary = [
            ("https://chatgpt.com/c/abc?model=x", "https://chatgpt.com/c/abc"),
            ("https://chatgpt.com/c/abc?chat=temporary", "https://chatgpt.com/c/abc"),
            ("https://chatgpt.com/c/abc#temporary-chat=true", "https://chatgpt.com/c/abc"),
            ("https://chatgpt.com/c/abc?temporary-chats=true", "https://chatgpt.com/c/abc"),
        ]
        for (address, restored) in ordinary {
            let url = URL(string: address)
            #expect(url.map(NavigationPolicy.isTemporaryChat) == false, "\(address)")
            #expect(NavigationPolicy.restorableConversationURL(url)?.absoluteString == restored, "\(address)")
        }
    }
}

@Suite struct RedactorTests {
    @Test func redactsIdsAndQuery() {
        #expect(Redactor.describe(URL(string: "https://chatgpt.com/c/abc-123?x=1")) == "https://chatgpt.com/c/<id>?<redacted>")
        #expect(Redactor.describe(URL(string: "https://auth.openai.com/log-in/password")) == "https://auth.openai.com/log-in/…")
        #expect(Redactor.describe(URL(string: "https://chatgpt.com/")) == "https://chatgpt.com/")
    }

    /// 邮件、电话这类链接只写协议名：冒号后面的邮箱、号码不进日志。
    @Test func keepsOnlyTheSchemeOfNonWebLinks() {
        #expect(Redactor.describe(URL(string: "mailto:sample@example.org?subject=Hi")) == "mailto:<…>")
        #expect(Redactor.describe(URL(string: "tel:+15550100123")) == "tel:<…>")
        #expect(Redactor.describe(URL(string: "sms:+15550100123")) == "sms:<…>")
        #expect(Redactor.describe(URL(string: "about:blank")) == "about:<…>")
        #expect(Redactor.describe(URL(string: "blob:https://chatgpt.com/abc")) == "blob:<…>")
        for link in ["mailto:sample@example.org", "tel:+15550100123", "MAILTO:sample@example.org"] {
            let line = Redactor.describe(URL(string: link))
            #expect(!line.contains("sample") && !line.contains("example.org") && !line.contains("5550100123"))
        }
    }

    /// 别的网站的路径不留（第一段可能是用户名）；ChatGPT 和 OpenAI 自己的主机留第一段。
    @Test func dropsPathsOfOtherSites() {
        #expect(Redactor.describe(URL(string: "https://example.org/sample-user/repo?tab=1")) == "https://example.org/<other>?<redacted>")
        #expect(Redactor.describe(URL(string: "https://example.org/")) == "https://example.org/")
        #expect(Redactor.describe(URL(string: "https://notopenai.com/sample-user")) == "https://notopenai.com/<other>")
        #expect(Redactor.describe(URL(string: "https://chatgpt.com/share/abc-123")) == "https://chatgpt.com/share/…")
        #expect(Redactor.describe(URL(string: "https://help.openai.com/en/articles/1")) == "https://help.openai.com/en/…")
    }
}

@Suite struct SegmenterTests {
    @Test func languages() {
        #expect(SpeechSegmenter.detectLanguage("今日はいい天気ですね") == "ja-JP")
        #expect(SpeechSegmenter.detectLanguage("今天天气很好") == "zh-CN")
        #expect(SpeechSegmenter.detectLanguage("The weather is nice today.") == "en-US")
        #expect(SpeechSegmenter.detectLanguage("1234 ---") == nil)
    }

    @Test func noticesKeptAndEmptyDropped() {
        let blocks = [
            AnswerBlock(kind: .text, text: "第一段。"),
            AnswerBlock(kind: .notice, text: "代码块已跳过"),
            AnswerBlock(kind: .text, text: "   "),
            AnswerBlock(kind: .text, text: "English paragraph."),
        ]
        let segs = SpeechSegmenter.segments(from: blocks)
        #expect(segs.count == 3)
        #expect(segs[1].isNotice)
        #expect(segs[2].language == "en-US")
    }

    @Test func longTextIsSplitWithinLimit() {
        let long = String(repeating: "这是一个用于测试的句子。", count: 80)
        let segs = SpeechSegmenter.segments(from: [AnswerBlock(kind: .text, text: long)])
        #expect(segs.count > 1)
        #expect(segs.allSatisfy { $0.text.count <= SpeechSegmenter.maxSegmentLength })
        #expect(segs.map(\.text).joined() == long)
    }

    @Test func hardSplitNoPunctuation() {
        let long = String(repeating: "字", count: 500)
        let segs = SpeechSegmenter.segments(from: [AnswerBlock(kind: .text, text: long)])
        #expect(segs.map(\.text).joined() == long)
        #expect(segs.allSatisfy { $0.text.count <= SpeechSegmenter.maxSegmentLength })
    }
}

@Suite struct PageZoomTests {
    @Test func zoomInMovesToTheNextLevel() {
        #expect(PageZoom.zoomedIn(from: 1) == 1.1)
    }

    @Test func zoomOutMovesToThePreviousLevel() {
        #expect(PageZoom.zoomedOut(from: 1) == 0.9)
    }

    @Test func zoomStopsAtTheEnds() {
        #expect(PageZoom.zoomedIn(from: PageZoom.levels.last!) == PageZoom.levels.last!)
        #expect(PageZoom.zoomedOut(from: PageZoom.levels.first!) == PageZoom.levels.first!)
    }

    @Test func storedValueSnapsToTheNearestLevel() {
        #expect(PageZoom.nearestLevel(to: 1.27) == 1.25)
        #expect(PageZoom.nearestLevel(to: 0) == PageZoom.levels.first!)
        #expect(PageZoom.nearestLevel(to: 9) == PageZoom.levels.last!)
    }

    @Test func levelsIncludeActualSize() {
        #expect(PageZoom.levels.contains(PageZoom.actualSize))
    }
}
