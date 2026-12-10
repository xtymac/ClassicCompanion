import Foundation
import Testing
@testable import CompanionCore

/// Google 登录请求补上 prompt=select_account（NavigationPolicy.googleSignInAskingForAccount）。
@Suite struct GoogleAccountChooserTests {
    private func rewrite(_ string: String) -> String? {
        NavigationPolicy.googleSignInAskingForAccount(URL(string: string))?.absoluteString
    }

    @Test func addsPromptToSignInRequest() {
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=https%3A%2F%2Fauth.openai.com%2Fcb&scope=openid+email&state=x%2By")
            == "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=https%3A%2F%2Fauth.openai.com%2Fcb&scope=openid+email&state=x%2By&prompt=select_account")
        #expect(rewrite("https://accounts.google.com/o/oauth2/auth?client_id=abc")
            == "https://accounts.google.com/o/oauth2/auth?client_id=abc&prompt=select_account")
    }

    @Test func keepsFragment() {
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc#f")
            == "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&prompt=select_account#f")
    }

    @Test func leavesRequestThatAlreadySaysPrompt() {
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&prompt=select_account") == nil)
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&prompt=none") == nil)
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&PROMPT=consent") == nil)
    }

    @Test func leavesOtherAddresses() {
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth") == nil)
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth?scope=openid") == nil)
        #expect(rewrite("https://accounts.google.com/o/oauth2/v2/auth/oauthchooseaccount?client_id=abc") == nil)
        #expect(rewrite("https://accounts.google.com/v3/signin/identifier?client_id=abc") == nil)
        #expect(rewrite("https://accounts.google.co.jp/o/oauth2/v2/auth?client_id=abc") == nil)
        #expect(rewrite("http://accounts.google.com/o/oauth2/v2/auth?client_id=abc") == nil)
        #expect(rewrite("https://auth.openai.com/o/oauth2/v2/auth?client_id=abc") == nil)
        #expect(rewrite("https://chatgpt.com/") == nil)
        #expect(NavigationPolicy.googleSignInAskingForAccount(nil) == nil)
    }
}
