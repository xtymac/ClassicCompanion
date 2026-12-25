<img src="assets/marketing/poster-zh-hant.png" alt="Classic Companion：按 ⌥ Space，在 macOS 小視窗裡喚出 ChatGPT" width="960">

# Classic Companion

[English](README.md) · [日本語](README.ja.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md)

<img src="assets/icon/AppIcon-1024.png" alt="Classic Companion 應用程式圖示" width="80">

**按下快速鍵，就能在原生 macOS 視窗中使用 ChatGPT。**

以 SwiftUI、AppKit 和 WKWebView 顯示 ChatGPT 官方網站。預設 `⌥ Space` 喚出小視窗，`⌃⌘F` 切換完整視窗，提供自訂快速鍵、登入狀態保留、頁面縮放、上一頁／下一頁（`⌘[` / `⌘]` 或滑鼠側鍵）、最多 12 個聊天分頁（`⌘T`），以及繁體中文、簡體中文、英文和日文介面。App 還能用系統語音朗讀回答並逐句標示，為 ChatGPT 官方朗讀加上調速和暫停，以及收合長回答。對話由官方網站提供；這是與 OpenAI 無隸屬關係的獨立應用程式。

這是採用 [Apache-2.0](LICENSE) 的**公開原始碼儲存庫**。原始碼、下載及使用者意見統一於本儲存庫。

**[下載 0.1.0-beta.10（DMG）→](https://github.com/xtymac/ClassicCompanion/releases/download/v0.1.0-beta.10/ClassicCompanion-0.1.0-beta.10-20261222.2133-arm64.dmg)** · [版本說明](https://github.com/xtymac/ClassicCompanion/releases/tag/v0.1.0-beta.10) · [回饋](https://github.com/xtymac/ClassicCompanion/issues)

最新試用版：0.1.0-beta.10（建置 20261222.2133），預先發布版本，適用於 macOS 15 或以上版本的 Apple 晶片 Mac。已安裝 0.1.0-beta.2、0.1.0-beta.3、0.1.0-beta.4、0.1.0-beta.5、0.1.0-beta.6、0.1.0-beta.7、0.1.0-beta.8 或 0.1.0-beta.9 的使用者可以在 Classic Companion 選單中選擇「檢查更新項目⋯」。已安裝 0.1.0-beta.1 的使用者需要手動安裝一次本版，之後的版本可以在 App 內更新。

## 分頁

<a href="assets/marketing/tabs-demo.mp4"><img src="assets/marketing/tabs-demo.gif" alt="分頁示範：只有一個對話時不顯示分頁列，⌘T 新增分頁，⌘1 和 ⌘2 在兩個對話之間切換，⌘W 關閉後分頁列消失" width="600"></a>

一個視窗裡最多開 12 個對話。只有一個對話時不顯示分頁列；`⌘T` 新增分頁，`⌘1`–`⌘8` 切換，`⌘W` 關閉目前的分頁。點選動畫可開啟[影片](assets/marketing/tabs-demo.mp4)（示範介面為英文）。

## 審查與驗證

架構、驗證結果與未驗證項目見[審查指南](docs/review.md)。自 0.1.0-beta.2（建置 20261113.1719）起，發布版本包含首次離線載入復原、App 內更新（Sparkle 2，確認之前不會下載，見 [updates.md](docs/updates.md)）、閃電選單列圖示，以及新增對話後剛輸入的內容被清掉的修正；0.1.0-beta.1（20261110.0137）皆不包含。

## 建置與測試

需要 Apple silicon Mac、macOS 15 以上及支援 Swift 6 的完整 Xcode。本次驗證環境為 Xcode 27.2 / Swift 6.4.2 / macOS 27.2；其他工具鏈與最低系統版本尚未驗證。

```sh
git clone https://github.com/xtymac/ClassicCompanion.git
cd ClassicCompanion
xcodebuild -version
swift --version
swift test
CC_SIGNING_MODE=adhoc scripts/build-app.sh debug
open "build/$(cat build/LATEST)/Classic Companion.app"
```

請在已登入的 macOS 桌面工作階段執行 `swift test`。部分測試會建立 AppKit 視窗及載入合成頁面的實際 WKWebView，視窗測試會短暫顯示視窗，執行期間請勿輸入。自動測試不需要 ChatGPT 登入；官方網站的手動驗收需要網路與 ChatGPT 帳號。

debug 使用 ad-hoc 簽署，不需要維護者的發布憑證或公證認證資料，僅供本機審查。啟動前先結束已安裝版本：相同 Bundle ID 會共用設定與 WebKit 登入資料；需要隔離時請使用另一個 macOS 使用者。每次輸出至新的 `build/<時間戳記>/`，同一分鐘重複建置會被拒絕。

## 原始碼結構

| 路徑 | 內容 |
| --- | --- |
| `Sources/ClassicCompanion/` | 啟動、視窗、快速鍵、WKWebView、DOM 適配、語言及診斷 |
| `Sources/CompanionCore/` | 導覽策略、URL 去識別化、縮放及載入復原 |
| `Tests/` | 核心邏輯、語言、原生 UI 與合成網頁測試 |
| `scripts/` | 本機建置、發布封裝、公證、驗證及 App 內更新工具 |
| `assets/` | 應用程式圖示及設計資源 |

## 已知限制

官方網站 DOM 變更可能影響網頁增強；首次離線載入後的復原自 0.1.0-beta.2 起納入發布版本，但系統離線訊號（實際關閉 Wi-Fi）及登入時的實際啟動仍未驗證。圖片預覽、互動元件、朗讀切換、長對話捲動及部分視窗、輸入法行為仍需確認。暫不支援語音對話：App 會拒絕網頁的麥克風請求。尚未驗證 macOS 15/26、全新使用者和單螢幕全螢幕情境；不支援 Intel。完整問題見[試用版說明](docs/trial-notes.zh-Hant.md)及 review 指南。


## 貢獻與授權

請閱讀[貢獻說明](CONTRIBUTING.md)、[品牌說明](BRANDING.md)及[發布設定](docs/release-signing.md)。程式碼、文件及應用程式／選單列圖示採用 Apache-2.0；`assets/marketing/` 中的宣傳圖片不在此授權範圍內，詳見 BRANDING.md。不授予商標權。
