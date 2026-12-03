import XCTest
import SwiftUI
import Sparkle
@testable import ClassicCompanion

/// 应用内更新（Sparkle）里不用开窗口、不联网就能检查的部分。升级本身的测试见 docs/updates.md。
@MainActor
final class UpdateTests: XCTestCase {
    override func tearDown() {
        MainActor.assumeIsolated { LanguageController.shared.preference = .system }
        super.tearDown()
    }

    // MARK: - 配置只来自 Info.plist

    private let complete: [String: Any] = [
        "SUFeedURL": "https://example.invalid/appcast.xml",
        "SUPublicEDKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "CCUpdateChannel": "beta",
    ]

    private func info(channel: String, version: String?) -> [String: Any] {
        var info = complete
        info["CCUpdateChannel"] = channel
        info["CFBundleShortVersionString"] = version
        return info
    }

    func testConfigurationIsReadFromInfoPlist() throws {
        let config = try XCTUnwrap(UpdateConfiguration(infoDictionary: info(channel: "beta", version: "0.1.0-beta.2")))
        XCTAssertEqual(config.feedURL.absoluteString, "https://example.invalid/appcast.xml")
        XCTAssertEqual(config.channel, .beta)
        XCTAssertFalse(config.channelMismatch)
    }

    /// 实际会发的版本字符串：beta 版收 beta 和适用的正式版，正式版只收正式版。
    func testRealVersionStringsGetTheRightChannel() throws {
        let cases: [(channel: String, version: String, expected: UpdateConfiguration.Channel)] = [
            ("beta", "0.1.0-beta.1", .beta),
            ("beta", "0.1.0-beta.2", .beta),
            ("beta", "0.2.0-beta.10", .beta),
            ("beta", "1.0.0-rc.1", .beta),
            ("stable", "0.1.0", .stable),
            ("stable", "1.0.0", .stable),
            ("stable", "1.2.3", .stable),
        ]
        for c in cases {
            let config = try XCTUnwrap(UpdateConfiguration(infoDictionary: info(channel: c.channel, version: c.version)))
            XCTAssertEqual(config.channel, c.expected, c.version)
            XCTAssertFalse(config.channelMismatch, c.version)
        }
    }

    /// Info.plist 的渠道和版本号对不上（构建配置出错）时一律按正式版：正式版绝不会因此收到 beta。
    func testMismatchedChannelFallsBackToStable() throws {
        for (channel, version) in [("beta", "1.0.0"), ("beta", "0.1.0"), ("stable", "0.1.0-beta.2")] {
            let config = try XCTUnwrap(UpdateConfiguration(infoDictionary: info(channel: channel, version: version)))
            XCTAssertEqual(config.channel, .stable, "\(channel) / \(version)")
            XCTAssertTrue(config.channelMismatch, "\(channel) / \(version)")
            XCTAssertEqual(config.channel.sparkleChannels, [])
        }
        // 没有版本号也按正式版。
        let noVersion = try XCTUnwrap(UpdateConfiguration(infoDictionary: info(channel: "beta", version: nil)))
        XCTAssertEqual(noVersion.channel, .stable)
    }

    /// 少任何一项都不启动更新器（swift run、单元测试、没有更新配置的构建），而不是用代码里的默认值。
    func testMissingOrBrokenValuesMeanNoUpdater() {
        XCTAssertNil(UpdateConfiguration(infoDictionary: nil))
        for key in complete.keys {
            var info = complete
            info[key] = nil
            XCTAssertNil(UpdateConfiguration(infoDictionary: info), "缺 \(key)")
        }
        for (key, value) in [("SUFeedURL", "appcast.xml"), ("SUPublicEDKey", ""), ("CCUpdateChannel", "nightly")] {
            var info = complete
            info[key] = value
            XCTAssertNil(UpdateConfiguration(infoDictionary: info), "\(key) = \(value)")
        }
    }

    /// 单元测试和 swift run 没有更新配置：不建更新器，菜单项灰掉，退出不受影响。
    func testTestBundleHasNoUpdater() {
        XCTAssertNil(UpdateConfiguration(infoDictionary: Bundle.main.infoDictionary))
        let controller = UpdateController(diagnostics: Diagnostics())
        controller.start()
        XCTAssertNil(controller.configuration)
        XCTAssertFalse(controller.status.isAvailable)
        XCTAssertFalse(controller.status.canCheck)
        XCTAssertEqual(controller.terminationReply(proceed: { XCTFail("不该等待") }), .terminateNow)
    }

    // MARK: - 渠道

    func testPrereleaseVersionsAreBetaAndOthersStable() {
        XCTAssertEqual(UpdateConfiguration.Channel.forVersion("0.1.0-beta.1"), .beta)
        XCTAssertEqual(UpdateConfiguration.Channel.forVersion("0.1.0-beta.2"), .beta)
        XCTAssertEqual(UpdateConfiguration.Channel.forVersion("1.0.0-rc.1"), .beta)
        XCTAssertEqual(UpdateConfiguration.Channel.forVersion("1.0.0"), .stable)
        XCTAssertEqual(UpdateConfiguration.Channel.forVersion("1.2"), .stable)
    }

    /// 构建脚本（scripts/update-config.sh 的 cc_update_channel）写进 Info.plist 和 appcast 的渠道，与应用里的规则一致。
    func testShellAndAppAgreeOnChannels() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let versions = ["0.1.0-beta.1", "0.1.0-beta.2", "1.0.0-rc.1", "0.1.0", "1.0.0"]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", "source scripts/update-config.sh && for v in \"$@\"; do cc_update_channel \"$v\"; done", "zsh"] + versions
        process.currentDirectoryURL = root
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, versions.map { UpdateConfiguration.Channel.forVersion($0).rawValue })
    }

    /// Sparkle 比较的是构建号（CFBundleVersion / sparkle:version），不是 0.1.0-beta.2 这样的显示版本。
    /// 用 Sparkle 自己的比较器确认我们的构建号格式（日期.时分）按时间先后排序。
    func testBuildNumbersOrderTheWaySparkleComparesThem() {
        let comparator = SUStandardVersionComparator.default
        let ordered = ["20261110.0137", "20261112.0905", "20261112.1240", "20261112.1241", "20261201.0001"]
        for (older, newer) in zip(ordered, ordered.dropFirst()) {
            XCTAssertEqual(comparator.compareVersion(older, toVersion: newer), .orderedAscending, "\(older) < \(newer)")
            XCTAssertEqual(comparator.compareVersion(newer, toVersion: older), .orderedDescending, "\(newer) > \(older)")
        }
        XCTAssertEqual(comparator.compareVersion("20261112.1240", toVersion: "20261112.1240"), .orderedSame)
    }

    /// 正式版只收默认渠道（不带 sparkle:channel 的条目）；beta 版另外收 beta 渠道。
    func testStableNeverAllowsTheBetaChannel() {
        XCTAssertEqual(UpdateConfiguration.Channel.stable.sparkleChannels, [])
        XCTAssertEqual(UpdateConfiguration.Channel.beta.sparkleChannels, ["beta"])
    }

    /// 用户决定（2026-11-12）不用 Dock 数字角标：更新代码不碰 Dock，不会覆盖别处设置的 Dock 状态。
    func testUpdatesDoNotTouchTheDock() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let updates = root.appendingPathComponent("Sources/ClassicCompanion/Updates")
        let files = try FileManager.default.contentsOfDirectory(at: updates, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for banned in ["dockTile", "NSDockTile", "badgeLabel"] {
                XCTAssertFalse(text.contains(banned), "\(file.lastPathComponent) 用了 \(banned)")
            }
        }
    }

    // MARK: - 菜单

    @MainActor private func appMenu(_ language: AppLanguage) -> NSMenu {
        AppDelegate.makeMainMenu(modeKey: .modeStandard, language: language).menu.items[0].submenu!
    }

    /// 应用菜单：关于之后就是“检查更新…”，四种语言都有。
    func testAppMenuHasCheckForUpdatesAfterAbout() {
        for language in AppLanguage.allCases {
            let menu = appMenu(language)
            XCTAssertEqual(menu.items[0].action.map(NSStringFromSelector), "showAbout")
            XCTAssertEqual(menu.items[1].action.map(NSStringFromSelector), "checkForUpdates")
            XCTAssertEqual(menu.items[1].title, L10n.string("menu.checkForUpdates", in: language))
            XCTAssertTrue(menu.items[1].title.hasSuffix("…") || menu.items[1].title.hasSuffix("⋯"), "\(language)：打开窗口的菜单项以省略号结尾")
            XCTAssertTrue(menu.items[1].keyEquivalent.isEmpty, "不占用快捷键")
            XCTAssertTrue(menu.items[2].isSeparatorItem)
        }
        XCTAssertEqual(appMenu(.simplifiedChinese).items[1].title, "检查更新…")
        XCTAssertEqual(appMenu(.traditionalChinese).items[1].title, "檢查更新項目⋯")
        XCTAssertEqual(appMenu(.english).items[1].title, "Check for Updates…")
        XCTAssertEqual(appMenu(.japanese).items[1].title, "アップデートを確認…")
    }

    /// 定时检查发现新版本时不弹窗，只在菜单栏菜单最上面多一项（四种语言），点它打开 Sparkle 的更新窗口。
    func testStatusMenuShowsAPendingUpdateOnlyWhenThereIsOne() {
        for language in AppLanguage.allCases {
            let plain = NSMenu()
            AppDelegate.fillStatusMenu(plain, language: language)
            XCTAssertFalse(plain.items.contains { $0.action.map(NSStringFromSelector) == "checkForUpdates" })

            let pending = NSMenu()
            AppDelegate.fillStatusMenu(pending, language: language, pendingUpdate: "0.1.0-beta.2")
            XCTAssertEqual(pending.items[0].action.map(NSStringFromSelector), "checkForUpdates")
            XCTAssertTrue(pending.items[0].title.contains("0.1.0-beta.2"), pending.items[0].title)
            XCTAssertFalse(pending.items[0].title.contains("%@"))
            XCTAssertTrue(pending.items[1].isSeparatorItem)
            XCTAssertEqual(pending.items.dropFirst(2).map(\.title), plain.items.map(\.title), "\(language)：其余菜单项不变")
        }
    }

    // MARK: - 下载之前的授权和安装确认

    private func readyView(_ language: AppLanguage, kind: UpdatePromptKind, version: String? = "0.1.0-beta.2",
                           notes: UpdateNotes? = nil) -> NSHostingView<UpdateReadyView> {
        LanguageController.shared.preference = LanguagePreference(rawValue: language.rawValue)!
        let host = NSHostingView(rootView: UpdateReadyView(kind: kind, version: version, notes: notes, gate: UpdatePromptGate(), onInstall: {}, onLater: {}))
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// 两种确认窗口的文字都跟随应用语言：版本号、提醒和“稍后”的说明都在，没有漏翻的键。
    func testPromptTextFollowsTheAppLanguage() {
        let reminderWords: [AppLanguage: [String]] = [
            .english: ["generated", "Read Aloud", "typing"],
            .simplifiedChinese: ["生成", "朗读", "输入"],
            .traditionalChinese: ["產生", "朗讀", "輸入"],
            .japanese: ["生成", "読み上げ", "入力"],
        ]
        for language in AppLanguage.allCases {
            for key in ["update.ready.windowTitle", "update.ready.later", "update.authorize.notesTitle"] {
                XCTAssertNotEqual(L10n.string(key, in: language), key, "\(language) 缺 \(key)")
            }
            for kind in [UpdatePromptKind.authorize, .install] {
                let prefix = kind.keyPrefix
                XCTAssertTrue(L10n.format("\(prefix).message", in: language, "0.1.0-beta.2").contains("0.1.0-beta.2"))
                for key in ["title", "messageNoVersion", "reminder", "laterNote", "install"].map({ "\(prefix).\($0)" }) {
                    XCTAssertNotEqual(L10n.string(key, in: language), key, "\(language) 缺 \(key)")
                }
                // 提醒里必须提到“生成”“朗读”和“输入”三件事。
                let reminder = L10n.string("\(prefix).reminder", in: language)
                for word in reminderWords[language] ?? [] { XCTAssertTrue(reminder.contains(word), "\(language) \(prefix)：\(word)") }
            }
        }
    }

    /// 授权窗口要说清楚：授权后下载完成会自动退出、安装并重新打开，不再询问；“稍后”或关闭什么都不下载、不安装。
    func testAuthorizationPromptExplainsWhatHappensAfterConfirming() {
        let expectations: [AppLanguage: (message: [String], later: String, button: String)] = [
            .english: (["quits", "installs", "reopens", "without asking again", "cancel"], "downloads and installs nothing", "Download and Install"),
            .simplifiedChinese: (["自动退出", "安装", "重新打开", "不会再询问", "取消"], "不会下载或安装任何东西", "下载并安装"),
            .traditionalChinese: (["自動結束", "安裝", "重新打開", "不會再次詢問", "取消"], "不會下載或安裝任何東西", "下載並安裝"),
            .japanese: (["自動的に終了", "インストール", "再び開きます", "改めて確認することはありません", "キャンセル"], "何もダウンロードもインストールもされません", "ダウンロードしてインストール"),
        ]
        for language in AppLanguage.allCases {
            guard let expected = expectations[language] else { XCTFail("\(language)"); continue }
            for message in [L10n.format("update.authorize.message", in: language, "0.1.0-beta.3"),
                            L10n.string("update.authorize.messageNoVersion", in: language)] {
                for word in expected.message { XCTAssertTrue(message.contains(word), "\(language)：\(word)") }
            }
            XCTAssertTrue(L10n.string("update.authorize.laterNote", in: language).contains(expected.later), "\(language)")
            XCTAssertEqual(L10n.string("update.authorize.install", in: language), expected.button)
        }
    }

    /// 四种语言下两种确认窗口都放得下（宽度固定 480，高度不超过一般屏幕的一半）。
    func testPromptFitsInEveryLanguage() {
        for language in AppLanguage.allCases {
            for kind in [UpdatePromptKind.authorize, .install] {
                for version in ["0.1.0-beta.2", nil] {
                    let size = readyView(language, kind: kind, version: version).fittingSize
                    XCTAssertEqual(size.width, 480, accuracy: 1, "\(language) \(kind)")
                    XCTAssertLessThan(size.height, 420, "\(language) \(kind) 需要 \(size.height)")
                    XCTAssertGreaterThan(size.height, 150, "\(language) \(kind)：文字没有被截掉成一行")
                }
            }
        }
    }

    private func betaThreeNotes() throws -> UpdateNotes {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/release-notes/0.1.0-beta.3.html")
        return UpdateNotes(description: try String(contentsOf: url, encoding: .utf8), format: "html")
    }

    /// 发现新版本时只有这一个确认窗口，所以里面要有更新内容：固定高度的滚动框，长说明不把窗口撑高；
    /// 只在 authorize 里显示，install（已经授权过）不显示。
    func testAuthorizationPromptShowsTheNotesInAFixedBox() throws {
        let notes = try betaThreeNotes()
        for language in AppLanguage.allCases {
            XCTAssertNotNil(notes.text(in: language), "\(language)")
            let plain = readyView(language, kind: .authorize, version: "0.1.0-beta.3").fittingSize
            let withNotes = readyView(language, kind: .authorize, version: "0.1.0-beta.3", notes: notes).fittingSize
            XCTAssertEqual(withNotes.width, 480, accuracy: 1, "\(language)")
            XCTAssertGreaterThan(withNotes.height, plain.height + UpdateReadyView.notesHeight, "\(language)：更新内容框在")
            XCTAssertLessThan(withNotes.height, 600, "\(language) 需要 \(withNotes.height)")
            let install = readyView(language, kind: .install, version: "0.1.0-beta.3", notes: notes).fittingSize
            let installPlain = readyView(language, kind: .install, version: "0.1.0-beta.3").fittingSize
            XCTAssertEqual(install.height, installPlain.height, accuracy: 1, "\(language)：install 不显示更新内容")
        }
        // 很长的说明也不把窗口撑高。
        let long = UpdateNotes(description: "<ul>" + String(repeating: "<li>A long line of release notes text.</li>", count: 80) + "</ul>", format: nil)
        let short = UpdateNotes(description: "<ul><li>One.</li></ul>", format: nil)
        XCTAssertEqual(readyView(.english, kind: .authorize, notes: long).fittingSize.height,
                       readyView(.english, kind: .authorize, notes: short).fittingSize.height, accuracy: 1)
    }

    /// 定时检查发现新版本：不显示任何窗口（也不用 Sparkle 的新版本窗口），只记成等授权，菜单和设置里显示“有新版本”；
    /// 没有回复 Sparkle，所以什么都不下载。会话结束时清掉，也不回复。
    func testScheduledUpdateWaitsForAuthorizationWithoutAWindow() {
        let driver = ConfirmingUserDriver(standard: SPUStandardUserDriver(hostBundle: .main, delegate: nil))
        var logs: [String] = []
        var pendingChanges: [String?] = []
        driver.log = { logs.append($0) }
        driver.onPendingInstallChange = { pendingChanges.append($0) }
        var choices: [SPUUserUpdateChoice] = []
        driver.updateFound(version: "0.1.0-beta.3", build: "20261117.0000", notes: try? betaThreeNotes(),
                           installing: false, userInitiated: false, reply: { choices.append($0) })
        XCTAssertEqual(choices, [], "没有回复：不下载")
        XCTAssertTrue(driver.hasPendingInstallDecision)
        XCTAssertFalse(driver.isHoldingInstall, "还没有安装器，退出不用等")
        XCTAssertEqual(pendingChanges, ["0.1.0-beta.3"])
        XCTAssertTrue(logs.contains { $0.contains("只在菜单和设置里提示") }, logs.joined(separator: "\n"))
        XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.title == L10n.string("update.ready.windowTitle") }, "不弹窗")

        driver.dismissUpdateInstallation()
        XCTAssertEqual(choices, [])
        XCTAssertFalse(driver.hasPendingInstallDecision)
        XCTAssertEqual(pendingChanges, ["0.1.0-beta.3", nil])
    }

    private func promptIsVisible() -> Bool {
        NSApp.windows.contains { $0.isVisible && $0.title == L10n.string("update.ready.windowTitle") }
    }

    /// 用户刚在“是否自动检查更新”的询问里选了自动检查，Sparkle 紧接着检查并发现新版本（Sparkle 把它算成定时检查）：
    /// 确认窗口直接出现，但不抢键盘焦点。否则询问窗口一关就什么都看不到，像是更新没成功（2026-11-21 M4 Pro 上的情况）。
    /// 仍然没有回复 Sparkle：不点“下载并安装”就不下载。
    func testUpdateFoundRightAfterThePermissionAnswerShowsThePrompt() {
        let driver = ConfirmingUserDriver(standard: SPUStandardUserDriver(hostBundle: .main, delegate: nil))
        var logs: [String] = []
        driver.log = { logs.append($0) }
        var now = Date(timeIntervalSinceReferenceDate: 1000)
        driver.now = { now }
        var choices: [SPUUserUpdateChoice] = []

        driver.permissionAnswered(automaticChecks: true)
        now += 2
        driver.updateFound(version: "0.1.0-beta.4", build: "20261119.2352", notes: nil,
                           installing: false, userInitiated: false, reply: { choices.append($0) })
        XCTAssertTrue(promptIsVisible(), "确认窗口出现")
        XCTAssertTrue(logs.contains { $0.contains("不抢焦点") }, logs.joined(separator: "\n"))
        XCTAssertEqual(choices, [], "没有回复：不下载")
        XCTAssertTrue(driver.hasPendingInstallDecision)
        driver.dismissUpdateInstallation()
        XCTAssertFalse(promptIsVisible())

        // 只对回答之后的第一次检查有效：之后的定时检查照旧不弹窗。
        driver.updateFound(version: "0.1.0-beta.4", build: "20261119.2352", notes: nil,
                           installing: false, userInitiated: false, reply: { choices.append($0) })
        XCTAssertFalse(promptIsVisible(), "第二次定时检查不弹窗")
        XCTAssertEqual(choices, [])
        driver.dismissUpdateInstallation()
    }

    /// 回答之后隔了很久才发现新版本（检查很慢、用户早就回去聊天了），或者用户选的是不自动检查：照旧不弹窗。
    func testPermissionAnswerDoesNotShowThePromptLaterOrWhenDeclined() {
        let driver = ConfirmingUserDriver(standard: SPUStandardUserDriver(hostBundle: .main, delegate: nil))
        var now = Date(timeIntervalSinceReferenceDate: 1000)
        driver.now = { now }

        driver.permissionAnswered(automaticChecks: true)
        now += ConfirmingUserDriver.permissionAnswerWindow + 1
        driver.updateFound(version: "0.1.0-beta.4", build: "20261119.2352", notes: nil,
                           installing: false, userInitiated: false, reply: { _ in })
        XCTAssertFalse(promptIsVisible(), "隔得太久不弹窗")
        XCTAssertTrue(driver.hasPendingInstallDecision, "菜单和设置里仍然提示")
        driver.dismissUpdateInstallation()

        driver.permissionAnswered(automaticChecks: false)
        now += 1
        driver.updateFound(version: "0.1.0-beta.4", build: "20261119.2352", notes: nil,
                           installing: false, userInitiated: false, reply: { _ in })
        XCTAssertFalse(promptIsVisible(), "没有选自动检查不弹窗")
        driver.dismissUpdateInstallation()
    }

    /// 版本号是空的（不应发生）：用构建号，菜单和设置里的“有新版本”仍然有东西可显示，等确认的更新不会藏起来。
    func testPendingUpdateWithoutVersionUsesTheBuild() {
        let driver = ConfirmingUserDriver(standard: SPUStandardUserDriver(hostBundle: .main, delegate: nil))
        var pendingChanges: [String?] = []
        driver.onPendingInstallChange = { pendingChanges.append($0) }
        driver.updateFound(version: "", build: "20261117.0000", notes: nil,
                           installing: false, userInitiated: false, reply: { _ in })
        XCTAssertEqual(pendingChanges, ["20261117.0000"])
        driver.dismissUpdateInstallation()
        XCTAssertEqual(pendingChanges, ["20261117.0000", nil])
    }

    /// 计时期间只挡键盘按键，鼠标点击照常；计时结束后都放行。
    func testPromptGateBlocksOnlyKeysWhileHolding() {
        let gate = UpdatePromptGate()
        gate.hold(for: 60)
        XCTAssertFalse(gate.allows(.keyDown), "刚出现时按住或多按的回车不确认")
        XCTAssertFalse(gate.allows(.keyUp), "焦点按钮上的空格不管在按下还是松开时触发都不确认")
        XCTAssertTrue(gate.allows(.leftMouseUp), "鼠标随时能点")
        XCTAssertTrue(gate.allows(.leftMouseDown))
        XCTAssertTrue(gate.allows(nil), "没有当前事件（辅助功能等）照常")
        let open = UpdatePromptGate()
        XCTAssertTrue(open.allows(.keyDown))
        XCTAssertTrue(open.allows(.keyUp))
    }

    /// 窗口出现后主按钮的键盘触发先停 1 秒，然后自动恢复；重新叫回窗口时重新计时。
    func testPromptGateHoldsTheMainButtonBriefly() {
        let gate = UpdatePromptGate()
        XCTAssertTrue(gate.isOpen)
        gate.hold(for: 0.2)
        XCTAssertFalse(gate.isOpen)
        gate.hold(for: 0.4)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(gate.isOpen, "第二次 hold 重新计时，第一次的计时不提前放开")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(gate.isOpen)
    }

    /// 没有用户授权就到了“准备好安装”（不应发生）：取消这次安装（Skip），不安装。
    /// 授权之后正在准备时退出应用：同样取消。
    func testReadyWithoutAuthorizationCancelsTheInstall() {
        let driver = ConfirmingUserDriver(standard: SPUStandardUserDriver(hostBundle: .main, delegate: nil))
        var logs: [String] = []
        driver.log = { logs.append($0) }
        XCTAssertFalse(driver.isHoldingInstall)
        XCTAssertFalse(driver.hasPendingInstallDecision)

        var choices: [SPUUserUpdateChoice] = []
        driver.showReady(toInstallAndRelaunch: { choices.append($0) })
        XCTAssertEqual(choices, [.skip])
        XCTAssertTrue(logs.last?.contains("没有用户授权") == true, logs.joined(separator: "\n"))

        driver.cancelPendingInstall(reason: "退出应用")
        XCTAssertFalse(driver.isHoldingInstall, "没有安装器时退出不需要等")
    }
}
