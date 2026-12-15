import AppKit
import AVFoundation
import NaturalLanguage
import WebKit

/// 应用自己的朗读（用户 12-04）：官方朗读跳过代码块和表格，这里用系统语音读用户点的那一块，或者从用户点的地方起读完整条回答
/// （页面脚本 AdapterScripts.speakBlockUserScript 交来的文字）。全应用同时只读一处；文字只放在内存里，读完或停下就丢，
/// 不写日志、不存盘。语音（用户 12-04：系统里选了 Siri 语音，这里却没用上）：
/// - 文字的主要语言就是系统语言、或者认不出语言：用“系统语音”（NSSpeechSynthesizer 不指定语音），也就是用户在
///   “系统设置 → 辅助功能 → 朗读内容”里选的那个。Siri 语音只有这条路能用上：它们不在应用能列出、能指定的语音里（12-04 实测）。
/// - 别的语言：系统语音读不了（实测英语的系统语音读中文几乎不出声），在应用能指定的已安装语音里挑音质最高的。
///   用户给那种语言选的如果是 Siri 语音，这里用不上。
@MainActor
final class BlockSpeaker: NSObject {
    static let shared = BlockSpeaker()

    /// 语速档位（用户 12-04：系统语音读表格偏慢）。控制条上的按钮按这个顺序轮换，选的档位记在偏好里。
    nonisolated static let rateRange: ClosedRange<Double> = 0.5...3
    private static let rateKey = "speechRate"

    private let synthesizer = AVSpeechSynthesizer()
    /// 系统语音（不指定语音）：只在认不出语言、找不到语音时用。
    private let system = NSSpeechSynthesizer()
    /// 系统语音原本的语速（每分钟词数），档位在它上面乘。
    private let systemBaseRate: Float
    /// 系统语音正在读（或者暂停在）这个应用交给它的一段。
    private var systemSpeaking = false
    /// 系统的“朗读所选内容”服务（TextEdit 右键“语音 → 开始朗读”用的那个，NSTextView.startSpeaking）：只有它按语言自动
    /// 换成用户在系统里选的语音，中文 Siri 的短句也读得出来（用户 12-08 在 TextEdit 和签名的测试程序里听过；
    /// NSSpeechSynthesizer、AVSpeechSynthesizer 两个接口都做不到：前者配中文 Siri 时短句不出声，后者取不到 Siri 语音）。
    /// 它只有开始、停止、在不在读：没有暂停（暂停 = 停下，继续时这一句从头读），不报读到哪个词。
    /// 语速它跟系统设置走：控制条的语速写进系统“朗读内容”里各语言语音的语速（用户 12-09：改系统设置没有关系；
    /// 实测写进去以后下一句就按新语速读）。这是系统的设置，别的应用的朗读也跟着变。
    let selectionView = NSTextView(frame: .zero)
    private var selectionSpeaking = false
    /// 每交一句加一：问“还在不在读”是在后台线程问的（它要等系统服务回话，在主线程问会卡住界面，用户 12-09：一开始很卡），
    /// 回话回来时已经换了句子的就不算。
    private var selectionRound = 0
    private static let selectionQueue = DispatchQueue(label: "classiccompanion.speech.poll", qos: .userInitiated)
    private var selectionStarted = Date.distantPast
    private var selectionHeard = false
    /// 系统“朗读内容”的控制器（桌面上那个带暂停、停止的小窗）也能管这条路上的朗读（用户 12-11：点了暂停或停止，
    /// 马上又接着读）。系统不告诉应用用户点了什么，2026-12-13 实测（签名的测试程序，工具点控制器）只有这些可看：
    /// - 点暂停：变成“没在读”，控制器留着；点继续又变回“在读”。
    /// - 点停止：变成“没在读”，控制器约 0.3 秒后消失。
    /// - 一句自然读完：变成“没在读”，控制器约 0.3 到 0.5 秒后消失——和点停止分不开。
    /// 所以：“没在读”以后控制器一直留着（0.9 秒）就是暂停；控制器消失的，只有这一句明显没读够时间才当作被停下
    /// （两种都算暂停：控制条变成暂停，点继续从这一句开头读）。为了不在每句之间都等，读够了估计时间的直接接下一句。
    private var selectionHeardAt = Date.distantPast
    private var selectionQuietSince: Date?
    /// 这一句中途被控制器暂停又继续过：读了多久就不准了，不拿来估时间。
    private var selectionInterrupted = false
    /// 被系统控制器暂停着（系统那边还留着这一句，点它的继续会接着读）。
    private var controllerPaused = false
    private var selectionCount = 0
    private var selectionKey = ""
    /// 各语言在各语速下每个字符大约读多久（秒），从自然读完的句子里学来。
    private var selectionPace: [String: Double] = [:]
    /// 开始读之前那一层就已经有系统辅助功能的窗口（不是朗读带出来的）：控制器在不在就看不准了，这一轮不看它，照老办法读。
    private var selectionIgnoresController = false
    /// 由系统的控制器来管（用户 12-13：应用的控制条和系统的控制器同时出现会打架——应用这边调语速没反应，
    /// 系统那边再调又叠加得过快；系统语音直接交给系统控制）。暂停、停止、语速都是系统控制器的事：应用不出控制条、不改系统语速。
    /// 文字一句一句交出去（用户 12-15：原来剩下的一次全交，系统不报读到哪里，就没有高亮了）：交哪一句就标哪一句。
    /// 用户在系统设置里关掉了控制器（开始读半秒还没出现）：退回一句一句读，用应用自己的控制条。
    private var handedOver = false
    /// 这一轮朗读里见过系统控制器：句子之间它可能消失一下，不当成用户关掉了控制器。
    private var controllerSeen = false
    /// 上一句交出去以后一直没开始读，或者这一轮还没有读出过声：再有一句这样就当作系统不读了。
    private var selectionMissed = true
    /// 用户最近一次点系统控制器上的暂停（或者认不出是哪个按钮）的时间。系统不告诉应用“没在读”是读完了还是被暂停、停下，
    /// 但控制器在别的进程里，点它的鼠标事件看得到（只看鼠标按下落在哪个窗口的哪个位置，不需要权限）。
    private var controllerClicked = Date.distantPast
    /// 用户点了控制器的停止，或者按了系统的朗读快捷键（⌥Esc）：这一轮不再接下一句，不管这一句读到哪里
    /// （审查 PR #62：原来只按读了多久猜，第一句还没有估计，键盘停了以后照样接着读）。
    private var stopRequested: Date?
    /// 上一下点的是控制器的语速按钮：接着在面板外面点的是语速菜单里的一项。
    private var rateMenuOpen = false
    private var clickMonitor: Any?
    private var keyTimer: DispatchSourceTimer?
    /// 正在看鼠标和快捷键（测试用得到）。
    private(set) var watchingController = false
    /// 测试用：定死走不走系统的朗读服务，不看这台机器的设置。
    var followSystemSpeech: Bool?
    /// 测试用：代替系统的朗读服务（它真的出声）。设了它就不交文字给系统、不让系统停、不写系统语速，
    /// “在不在读、控制器在不在”由它回答（在主线程问）。
    var systemSpeechStub: (() -> (speaking: Bool, controller: Bool))?
    /// 正在读的内容来自哪个网页视图：读到哪一段、读完或停下都告诉它。
    private weak var webView: WKWebView?
    /// 要读的各段，一次只交一段给语音：这样才知道读到哪一段，也才能随时跳到别的段。
    private var segments: [String] = []
    private var index = 0
    /// 当前这一段从第几个字符读起（UTF-16）。平时是 0；换语速时从刚读到的词接着读，不回到这一段开头（用户 12-06）。
    private var offset = 0
    /// 当前这一段里语音最近报出的词的位置（UTF-16，按整段算）。
    private var lastLocation = 0
    /// 读的是整条回答（用户 12-04 选的“路线二”：应用自己读，表格和代码在原位置读出来，读到哪句高亮哪句）；
    /// 否则是单独一块代码或表格。区别只在读完以后：单独一块读完，让路的官方朗读接着读；整条回答读完不接。
    private var reader = false
    private var resumeAtEnd = false
    private var paused = false
    /// 暂停着换了语速：语音已经停下（换语速要重新交给语音），等用户点继续再从 offset 读。
    private var stalled = false
    /// 全部内容的主要语言：太短认不出语言的段跟它走。
    private var overall: NLLanguage?
    /// 交给 AVSpeechSynthesizer、还没读完的那一段。
    private var active: ObjectIdentifier?
    private(set) var rate: Double
    /// 音量（0 到 1）。只有测试改它：静音地走一遍“一段读完接下一段”。
    var volume: Float = 1

    private override init() {
        let saved = UserDefaults.standard.double(forKey: Self.rateKey)
        rate = Self.rateRange.contains(saved) ? (saved * 20).rounded() / 20 : 1
        systemBaseRate = system.rate > 0 ? system.rate : 180
        super.init()
        synthesizer.delegate = self
        system.delegate = self
    }

    /// 读单独一块（代码块或表格）。返回用的语音的名字（写日志用，不含正文）。
    @discardableResult
    func speak(_ text: String, for webView: WKWebView) -> String {
        begin(Self.parts(of: text), at: 0, reader: false, for: webView)
    }

    /// 从第 index 段开始读整条回答。返回用的语音的名字（写日志用，不含正文）。
    @discardableResult
    /// resumeAtEnd：读完以后让路的官方朗读要不要接着读（只读一块代码或表格：接着读；读整条回答：不接）。
    func read(_ segments: [String], from index: Int, for webView: WKWebView, resumeAtEnd: Bool = false) -> String {
        let segments = segments.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        defer { self.resumeAtEnd = resumeAtEnd }
        return begin(segments, at: index, reader: true, for: webView)
    }

    private func begin(_ segments: [String], at index: Int, reader: Bool, for webView: WKWebView) -> String {
        // 正在读别的：停下它。同一个网页视图的话，给它让路的官方朗读接着让路。
        if self.webView === webView { halt() } else { stop(resumeReadAloud: true) }
        guard !segments.isEmpty else {
            if self.webView === webView { stop(resumeReadAloud: true) }
            return "没有可读的文字"
        }
        self.webView = webView
        self.segments = segments
        self.index = min(max(index, 0), segments.count - 1)
        offset = 0
        self.reader = reader
        resumeAtEnd = false
        paused = false
        stalled = false
        overall = Self.language(of: segments.prefix(60).joined(separator: "\n"))
        controllerSeen = false
        selectionMissed = true
        controllerClicked = .distantPast
        stopRequested = nil
        rateMenuOpen = false
        if followSystemSpeech ?? Self.followsSystemSpeech(), !selectionSpeaking {
            if let stub = systemSpeechStub {
                let now = stub()
                if !now.speaking { selectionIgnoresController = now.controller }
            } else if !Self.systemServiceIsSpeaking() {
                selectionIgnoresController = Self.speechControllerIsShown()
            }
        }
        readAloud(webView, "hold")
        return startSegment()
    }

    /// 把当前这一段交给语音；交不出去（空的、语音没有开始）就试下一段，全都不行就算读完。
    private func startSegment() -> String {
        while index < segments.count {
            // 标记符号（##、-、**、`）换成空格再交给语音（用户 12-08：读 Markdown 原文时把符号一个个念出来）；长度不变，读到哪个词的位置照旧。
            let whole = Self.speakable(segments[index])
            if offset >= whole.utf16.count { offset = 0 }
            let text = offset > 0 ? String(whole[String.Index(utf16Offset: offset, in: whole)...]) : whole
            guard !text.isEmpty else { index += 1; offset = 0; continue }
            lastLocation = offset
            let language = Self.speechLanguage(of: whole, overall: overall)
            // 语音（用户 12-08：尽量用 Siri 语音）。先看用户在“朗读内容”里给这个语言选的语音（没选过就找这个语言的 Siri 语音）：
            // - 应用内语音（AVSpeechSynthesizer）认得它：用应用内语音按标识指定。
            // - 认不得（Siri 语音：系统不让第三方应用在这个接口里用，2026-12-08 实测签名后的程序里按标识取是空的）：
            //   交给系统语音（NSSpeechSynthesizer）指定它，英文 Siri 这样读是正常的。
            //   中文除外：系统语音配中文 Siri 时短句只出不到一秒就结束（同一句 0.9 秒对 3.3 秒，`say` 命令也一样），
            //   所以中文用应用内语音里音质最好的。
            // - 认不出语言：交给系统语音，不指定，让系统自己挑。
            if followSystemSpeech ?? Self.followsSystemSpeech() {
                offset = 0
                handedOver = !selectionIgnoresController
                if handedOver {
                    // 语速只归系统管（控制器上的倍数、系统设置里的滑块），这里不写（审查 2026-12-14：原来第一次交出去时把各语言的
                    // 语速改回正常一次，新装的用户自己在系统里调过的语速也被改掉）。
                    watchController()
                    selectionView.string = whole
                    startSelection()
                    selectionSpeaking = true
                    selectionStarted = Date()
                    selectionHeard = false
                    selectionQuietSince = nil
                    selectionInterrupted = false
                    selectionCount = whole.utf16.count
                    selectionKey = "\(language?.rawValue ?? "?")@handed"
                    selectionRound += 1
                    selectionAsk(selectionRound)
                    notify()
                    markWhole(whole)
                    return "系统朗读服务（交给系统控制器）"
                }
                writeSystemRate(rate)
                selectionView.string = whole
                startSelection()
                selectionSpeaking = true
                selectionStarted = Date()
                selectionHeard = false
                selectionQuietSince = nil
                selectionInterrupted = false
                controllerPaused = false
                selectionCount = whole.utf16.count
                selectionKey = "\(language?.rawValue ?? "?")@\(Self.rateLabel(rate))"
                selectionRound += 1
                selectionAsk(selectionRound)
                notify()
                // 这条路不报读到哪个词：把整句当成“读到的词”标出来，不然只剩很淡的整句底色（用户 12-09：没有高亮了）。
                markWhole(whole)
                return "系统朗读服务"
            }
            let chosen = language.flatMap(Self.systemVoiceID(for:))
            var voice = chosen.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            let chinese = language == .simplifiedChinese || language == .traditionalChinese
            let viaSystem = voice == nil && (language == nil || (chosen != nil && !chinese))
            if viaSystem, system.setVoice(chosen.map { NSSpeechSynthesizer.VoiceName(rawValue: $0) }) {
                system.rate = systemBaseRate * Float(rate)
                system.volume = volume
                if system.startSpeaking(text) {
                    systemSpeaking = true
                    notify()
                    return "系统语音（\(language?.rawValue ?? "认不出语言")，\(chosen.map(Self.shortVoiceName) ?? "系统自选")）"
                }
            }
            if voice == nil { voice = language.flatMap(Self.voice(for:)) }
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = voice
            utterance.rate = Self.utteranceRate(rate)
            utterance.volume = volume
            active = ObjectIdentifier(utterance)
            synthesizer.speak(utterance)
            notify()
            return voice.map { "\(Self.shortVoiceName($0.identifier))（\($0.language)）" } ?? "系统默认语音"
        }
        finishAll()
        return "语音没有开始"
    }

    /// 让两个语音都停下，别的状态不动。
    private func halt() {
        active = nil
        stopWatchingController()
        if synthesizer.isSpeaking || synthesizer.isPaused { synthesizer.stopSpeaking(at: .immediate) }
        if systemSpeaking {
            systemSpeaking = false
            system.stopSpeaking()
        }
        if selectionSpeaking {
            selectionSpeaking = false
            controllerPaused = false
            handedOver = false
            selectionRound += 1
            if systemSpeechStub == nil { selectionView.stopSpeaking(nil) }
        }
    }

    /// 把当前这一句整句标成“读到的词”。
    private func markWhole(_ text: String) {
        guard reader, let webView else { return }
        webView.evaluateJavaScript("window.__ccReaderWord?.(\(index),0,\(text.utf16.count))", in: nil, in: .defaultClient) { _ in }
    }

    /// 交给系统控制器期间看着鼠标点没点它、系统的朗读快捷键按没按；退回应用自己读、读完或停下就不看了。
    private func watchController() {
        guard !watchingController else { return }
        watchingController = true
        guard systemSpeechStub == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated {
                let number = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
                guard let self, let window = Self.speechController(window: number), let at = CGEvent(source: nil)?.location else { return }
                self.noteControllerClick(Self.controllerPart(at: CGPoint(x: at.x - window.minX, y: at.y - window.minY), in: window.size))
            }
        }
        guard let hotKey = Self.speechHotKey() else { return }
        keyTimer = Self.watch(key: hotKey.key, flags: hotKey.flags) { [weak self] in self?.noteStopRequest() }
    }

    /// 只问这一个键（连同修饰键）现在按着没有，不看别的键。按一下大约 0.1 秒，20 毫秒问一次。在后台线程问，按着时在主线程回话。
    nonisolated static func watch(key: CGKeyCode, flags: CGEventFlags, pressed: @escaping @MainActor @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.setEventHandler { @Sendable in
            guard CGEventSource.keyState(.combinedSessionState, key: key),
                  CGEventSource.flagsState(.combinedSessionState).isSuperset(of: flags) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { pressed() } }
        }
        timer.resume()
        return timer
    }

    private func stopWatchingController() {
        watchingController = false
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        keyTimer?.cancel()
        keyTimer = nil
    }

    /// 系统“朗读所选内容”的快捷键（系统设置 → 辅助功能 → 朗读内容）：低 8 位是键，上面是修饰键（Carbon 的写法）。默认 ⌥Esc。
    /// 关掉了是 nil。
    nonisolated static func speechHotKey(_ settings: [String: Any]? = UserDefaults(suiteName: "com.apple.speech.synthesis.general.prefs")?
        .dictionaryRepresentation()) -> (key: CGKeyCode, flags: CGEventFlags)? {
        if let on = settings?["SpokenUIUseSpeakingHotKeyFlag"] as? Int, on == 0 { return nil }
        let combo = settings?["SpokenUIUseSpeakingHotKeyCombo"] as? Int ?? 2101
        var flags: CGEventFlags = []
        if combo & 0x100 != 0 { flags.insert(.maskCommand) }
        if combo & 0x200 != 0 { flags.insert(.maskShift) }
        if combo & 0x800 != 0 { flags.insert(.maskAlternate) }
        if combo & 0x1000 != 0 { flags.insert(.maskControl) }
        return (CGKeyCode(combo & 0xFF), flags)
    }

    /// 点在系统控制器的哪里。unknown：认不出来，当作可能是暂停或停止。
    enum ControllerPart: Equatable { case rate, pause, stop, other, outside, unknown }

    /// 按位置认按钮（纯判断，测试用得到；point 从窗口左上角算）。2026-12-13 在 macOS 27.2 上量的：窗口 864×1027，大半是透明的，
    /// 面板在右下，按钮从左到右是语速、后退、暂停、停止、前进、文字。窗口大小对不上，或者界面从右往左排：不猜。
    nonisolated static func controllerPart(at point: CGPoint, in size: CGSize, rightToLeft: Bool = Locale.current.language.characterDirection == .rightToLeft) -> ControllerPart {
        guard !rightToLeft, abs(size.width - 864) <= 2, abs(size.height - 1027) <= 2 else { return .unknown }
        guard CGRect(x: 518, y: 720, width: 338, height: 104).contains(point) else { return .outside }
        guard point.y >= 770 else { return .other }
        switch point.x {
        case ..<582: return .rate
        case ..<631: return .other
        case ..<684: return .pause
        case ..<737: return .stop
        default: return .other
        }
    }

    /// 用户点了系统控制器。
    func noteControllerClick(_ part: ControllerPart) {
        let choosingRate = rateMenuOpen && part == .outside
        rateMenuOpen = part == .rate
        switch part {
        case .stop: noteStopRequest()
        case .pause, .unknown: controllerClicked = Date()
        // 面板外面：刚点过语速按钮的话是在选语速；不然是面板换了地方，认不出来。
        case .outside: if !choosingRate { controllerClicked = Date() }
        case .rate, .other: break
        }
        // 点的可能是语速、后退、前进：学来的“每个字读多久”不能再用，这一句也不拿来学。
        selectionPace = selectionPace.filter { !$0.key.hasSuffix("@handed") }
        selectionInterrupted = true
    }

    /// 用户要停：点了控制器的停止，或者按了系统的朗读快捷键。
    func noteStopRequest() {
        guard handedOver, stopRequested == nil else { return }
        stopRequested = Date()
    }

    /// 这个窗口是系统控制器的话，它的位置和大小（从屏幕左上角算）。
    nonisolated private static func speechController(window number: Int) -> CGRect? {
        guard number > 0, let id = CGWindowID(exactly: number),
              let found = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let window = found.first(where: isSpeechController),
              let bounds = window[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    nonisolated private static func isSpeechController(_ window: [String: Any]) -> Bool {
        guard (window[kCGWindowLayer as String] as? Int) == 3000,
              let pid = window[kCGWindowOwnerPID as String] as? Int32 else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.accessibility.AXVisualSupportAgent"
    }

    private func startSelection() {
        if systemSpeechStub == nil { selectionView.startSpeaking(nil) }
    }

    private func writeSystemRate(_ rate: Double) {
        if systemSpeechStub == nil { Self.writeSystemSpeechRate(rate) }
    }

    /// 系统的朗读服务不回话，隔一会儿问一次还在不在读（不在读时顺便看控制器还在不在）。
    private func selectionAsk(_ round: Int) {
        if systemSpeechStub != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in MainActor.assumeIsolated {
                guard let self, let now = self.systemSpeechStub?() else { return }
                self.selectionPoll(round, speaking: now.speaking, controller: now.controller && !self.selectionIgnoresController)
            } }
            return
        }
        Self.selectionQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            let speaking = Self.systemServiceIsSpeaking()
            let controller = Self.speechControllerIsShown()
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.selectionPoll(round, speaking: speaking, controller: controller && !self.selectionIgnoresController)
            } }
        }
    }

    /// 系统的朗读服务现在在不在读（NSApplication 的 isSpeaking，没有写进文档；问不到当作没在读）。可以在后台线程问。
    nonisolated static func systemServiceIsSpeaking() -> Bool {
        let app: NSObject = NSApplication.shared
        guard app.responds(to: Selector(("isSpeaking"))) else { return false }
        return (app.value(forKey: "isSpeaking") as? Bool) ?? false
    }

    /// 系统“朗读内容”的控制器在不在屏幕上（它是系统辅助功能进程的一个浮在最上层的窗口；只看是谁的窗口、在哪一层，
    /// 不读窗口内容，不需要屏幕录制权限）。用户在系统设置里关掉了控制器的话一直是不在。可以在后台线程问。
    nonisolated static func speechControllerIsShown() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains(where: isSpeechController)
    }

    /// 一句停下来以后怎么办（纯判断，测试用得到）。spoke：这一句读了多久；waited：停下来以后等了多久；
    /// estimate：估计这一句要读多久（没学到过是 nil）。
    enum SelectionVerdict: Equatable { case wait, finished, paused, stopped }
    nonisolated static func selectionVerdict(controller: Bool, spoke: Double, waited: Double, estimate: Double?) -> SelectionVerdict {
        if controller {
            // 读够了时间：自然读完，不等控制器消失，直接接下一句。
            if let estimate, spoke >= estimate * 0.8 { return .finished }
            return waited > 0.9 ? .paused : .wait
        }
        // 一停下来控制器就不在：用户没开控制器，只可能是读完了。
        guard waited > 0 else { return .finished }
        // 控制器是等了一会儿才消失的：自然读完和点停止都这样。只有明显没读够（估计 2 秒以上的句子读了不到一半）才当作被停下。
        if let estimate, estimate >= 2, spoke < estimate * 0.5 { return .stopped }
        return .finished
    }

    /// 交给系统控制器时，一句停下来以后怎么办（纯判断，测试用得到）。clicked：停下来之前不久用户点过控制器。
    /// 点了停止、按了朗读快捷键的不到这里来（stopRequested）。
    /// - 没点过：读完了，马上接下一句，控制器才不会在每句之间消失一下。只有明显没读够（读了不到估计的一半）才先等等看：
    ///   可能是用别的办法（媒体键、Siri）停的。
    /// - 点过：控制器还在就是暂停（或者正要消失），等；消失了就是停止。
    nonisolated static func handedOverVerdict(controller: Bool, clicked: Bool, spoke: Double, estimate: Double?) -> SelectionVerdict {
        if !clicked {
            guard let estimate, spoke < estimate * 0.5 else { return .finished }
            if controller { return .wait }
            return estimate >= 2 && spoke < estimate * 0.35 ? .stopped : .finished
        }
        return controller ? .wait : .stopped
    }

    private func handedOverPoll(_ round: Int, speaking: Bool, controller: Bool) {
        let now = Date()
        if controller { controllerSeen = true }
        if let stopRequested {
            // 用户要停。已经停了：结束。没停（正好落在两句之间，下一句已经交出去了）：等一小会儿，由应用来停。
            if selectionHeard, !speaking { selectionSpeaking = false; finishAll(); return }
            if now.timeIntervalSince(stopRequested) > 0.6 { finishAll(); return }
            selectionAsk(round)
            return
        }
        if speaking {
            if !selectionHeard { selectionHeard = true; selectionHeardAt = now; selectionMissed = false }
            if selectionQuietSince != nil {
                selectionQuietSince = nil
                selectionInterrupted = true
                // 停了又接着读：刚才那一下点的是继续，不能再算到这一句读完的时候（审查 PR #62）。
                controllerClicked = .distantPast
            }
            if !controllerSeen, now.timeIntervalSince(selectionHeardAt) > 0.5 {
                // 没有系统控制器可用：退回应用自己管。
                selectionIgnoresController = true
                halt()
                _ = startSegment()
                return
            }
            selectionAsk(round)
            return
        }
        guard selectionHeard else {
            guard now.timeIntervalSince(selectionStarted) > 1.5 else { selectionAsk(round); return }
            // 一直没开始：刚点过控制器（停止正好落在两句之间），或者接连两句都这样，就结束；不然跳过这一句。
            selectionSpeaking = false
            if selectionMissed || controllerClicked > selectionStarted.addingTimeInterval(-0.6) { finishAll() } else {
                selectionMissed = true
                advance()
            }
            return
        }
        let quiet = selectionQuietSince ?? now
        selectionQuietSince = quiet
        let spoke = quiet.timeIntervalSince(selectionHeardAt)
        let estimate = selectionInterrupted ? nil : selectionPace[selectionKey].map { $0 * Double(selectionCount) }
        let clicked = controllerClicked > quiet.addingTimeInterval(-0.6)
        switch Self.handedOverVerdict(controller: controller, clicked: clicked, spoke: spoke, estimate: estimate) {
        case .wait, .paused:
            selectionAsk(round)
        case .finished:
            // 太短的句子不拿来学：开头结尾的停顿占的比例大，估出来偏长。
            if !selectionInterrupted, selectionCount >= 20 {
                let pace = spoke / Double(selectionCount)
                selectionPace[selectionKey] = selectionPace[selectionKey].map { $0 * 0.6 + pace * 0.4 } ?? pace
            }
            selectionSpeaking = false
            advance()
        case .stopped:
            selectionSpeaking = false
            finishAll()
        }
    }

    private func selectionPoll(_ round: Int, speaking: Bool, controller: Bool) {
        guard selectionSpeaking, round == selectionRound else { return }
        if handedOver { handedOverPoll(round, speaking: speaking, controller: controller); return }
        let now = Date()
        if speaking {
            if !selectionHeard { selectionHeard = true; selectionHeardAt = now }
            if selectionQuietSince != nil { selectionQuietSince = nil; selectionInterrupted = true }
            // 用户在系统控制器上点了继续：系统接着读这一句，控制条跟着回到在读。
            if controllerPaused { controllerPaused = false; paused = false; stalled = false; notify() }
            selectionAsk(round)
            return
        }
        guard selectionHeard else {
            // 一直没开始（1.5 秒）也当读完，接下一句，不卡住。
            if now.timeIntervalSince(selectionStarted) > 1.5 { selectionSpeaking = false; advance() } else { selectionAsk(round) }
            return
        }
        if controllerPaused {
            // 暂停着控制器消失了：用户点了它的停止，系统那边这一句没有了；控制条留在暂停，点继续从这一句开头读。
            if controller { selectionAsk(round) } else { selectionSpeaking = false; controllerPaused = false; selectionRound += 1 }
            return
        }
        let quiet = selectionQuietSince ?? now
        selectionQuietSince = quiet
        let spoke = quiet.timeIntervalSince(selectionHeardAt)
        let estimate = selectionInterrupted ? nil : selectionPace[selectionKey].map { $0 * Double(selectionCount) }
        switch Self.selectionVerdict(controller: controller, spoke: spoke, waited: now.timeIntervalSince(quiet), estimate: estimate) {
        case .wait:
            selectionAsk(round)
        case .finished:
            if !selectionInterrupted, selectionCount >= 8 {
                let pace = spoke / Double(selectionCount)
                selectionPace[selectionKey] = selectionPace[selectionKey].map { $0 * 0.6 + pace * 0.4 } ?? pace
            }
            selectionSpeaking = false
            advance()
        case .paused:
            controllerPaused = true
            paused = true
            stalled = true
            notify()
            selectionAsk(round)
        case .stopped:
            selectionSpeaking = false
            selectionRound += 1
            paused = true
            stalled = true
            notify()
        }
    }

    /// 停下。resumeReadAloud：给它让路的官方朗读要不要从原处继续（用户点停止：继续；用户另开了官方朗读、
    /// 标签页关闭或留着：不继续，只让页面脚本忘掉）。
    func stop(resumeReadAloud: Bool = false) {
        stop(readAloud: resumeReadAloud ? "resume" : "drop")
    }

    private func stop(readAloud what: String) {
        let from = webView
        halt()
        clear()
        if let from {
            notify(from)
            readAloud(from, what)
        }
    }

    private func clear() {
        webView = nil
        segments = []
        // 交给系统朗读服务的那份正文也丢掉（审查 2026-12-14：原来留在这里，直到下一次朗读或退出应用）。
        selectionView.string = ""
        // 系统控制器那边读完、被停下或一直没开始时，halt() 之前 selectionSpeaking 已经是 false，那里不会清它
        // （审查 PR #61：留着 true 的话，告诉页面的还是“交出去了”，下一次用应用自己的语音读也不出控制条）。
        handedOver = false
        stopWatchingController()
        stopRequested = nil
        index = 0
        offset = 0
        lastLocation = 0
        paused = false
        stalled = false
        overall = nil
    }

    /// 全部读完：单独一块读完，让路的官方朗读接着读；整条回答读完不接（用户自己选了由应用来读）。
    private func finishAll() {
        let from = webView, wasReader = reader && !resumeAtEnd
        halt()
        clear()
        if let from {
            notify(from)
            readAloud(from, wasReader ? "drop" : "resume")
        }
    }

    private func advance() {
        index += 1
        offset = 0
        if index < segments.count { _ = startSegment() } else { finishAll() }
    }

    // MARK: 控制条

    func togglePause(for from: WKWebView) {
        guard webView === from else { return }
        if paused {
            paused = false
            // 暂停着换过语速：语音已经停下，从记下的位置用新语速接着读。
            if stalled { stalled = false; _ = startSegment(); return }
            if systemSpeaking { system.continueSpeaking() } else { synthesizer.continueSpeaking() }
        } else {
            paused = true
            // 系统的朗读服务没有暂停：停下，继续时这一句从头读。
            if selectionSpeaking { halt(); stalled = true; notify(); return }
            if systemSpeaking { system.pauseSpeaking(at: .immediateBoundary) } else { synthesizer.pauseSpeaking(at: .immediate) }
        }
        notify()
    }

    /// 跳到第 index 段从头读。
    func jump(to index: Int, for from: WKWebView) {
        guard webView === from else { return }
        jump(to: index)
    }

    private func jump(to index: Int) {
        guard webView != nil, segments.indices.contains(index) else { return }
        halt()
        self.index = index
        offset = 0
        paused = false
        stalled = false
        _ = startSegment()
    }

    func next(for from: WKWebView) {
        guard webView === from else { return }
        if index + 1 < segments.count { jump(to: index + 1) } else { finishAll() }
    }

    func previous(for from: WKWebView) {
        guard webView === from else { return }
        jump(to: max(index - 1, 0))
    }

    /// 换语速（控制条上滚轮或点常用倍数；0.5 到 3 倍，按 0.05 取整）。
    func setRate(_ new: Double, for from: WKWebView) {
        let new = (new * 20).rounded() / 20
        guard Self.rateRange.contains(new), new != rate else { notify(from); return }
        rate = new
        UserDefaults.standard.set(rate, forKey: Self.rateKey)
        guard webView === from else { notify(from); return }
        // 系统的朗读服务不报读到哪里，没法从读到的地方接着读：不打断这一句（用户 12-09：调速度时不要重读这一句），
        // 新语速先写进系统设置，从下一句起生效。
        if selectionSpeaking { if !handedOver { writeSystemRate(rate) }; notify(); return }
        // 正在读的这一段：从刚读到的词起用新语速接着读。
        let at = lastLocation
        halt()
        offset = at
        // 暂停着：不出声，只记下位置，用户点继续时再用新语速读。
        if paused { stalled = true; notify(); return }
        _ = startSegment()
    }

    /// 让官方朗读让路、继续或忘掉（页面自己的环境里的 readAloudReleaseMediaKeyUserScript）。没有在播的朗读时什么都不发生。
    private func readAloud(_ webView: WKWebView, _ what: String) {
        webView.evaluateJavaScript("window[Symbol.for('cc.readAloudHold')]?.('\(what)')", in: nil, in: .page) { _ in }
    }

    /// 用户点了控制条的停止。只读一块代码或表格时，给它让路的官方朗读从原处继续（和读完一样）；读整条回答时不接。
    func userStop(for webView: WKWebView) {
        guard self.webView === webView else { return }
        stop(resumeReadAloud: !reader || resumeAtEnd)
    }

    /// 正在读的是不是这个网页视图的内容。
    func isReading(for webView: WKWebView) -> Bool { self.webView === webView }

    /// 这个网页视图关闭或留着时：正在读的是它的才停。
    func stop(ifFor webView: WKWebView) {
        if self.webView === webView { stop() }
    }

    /// 告诉页面脚本现在的状态（在读什么、第几段、暂停没有、语速），它据此画按钮、控制条和高亮。
    private func notify(_ target: WKWebView? = nil) {
        guard let target = target ?? webView else { return }
        let mode = webView == nil || handedOver ? "null" : (reader ? "'reader'" : "'block'")
        let state = "{mode:\(mode),index:\(index),count:\(segments.count),paused:\(paused),rate:'\(Self.rateLabel(rate))',handedOver:\(handedOver)}"
        target.evaluateJavaScript("window.__ccReaderState?.(\(state))", in: nil, in: .defaultClient) { _ in }
    }

    private func finished(_ utterance: ObjectIdentifier) {
        guard utterance == active else { return }
        active = nil
        advance()
    }

    /// 语音读到当前这一段的哪个词（位置按 UTF-16 算，和页面脚本里字符串的下标一致）：告诉页面标出来。只在读整条回答时。
    private func spoke(location: Int, length: Int) {
        let location = offset + location
        lastLocation = location
        guard reader, !paused, let webView else { return }
        webView.evaluateJavaScript("window.__ccReaderWord?.(\(index),\(location),\(length))", in: nil, in: .defaultClient) { _ in }
    }

    private func word(of utterance: ObjectIdentifier, location: Int, length: Int) {
        if utterance == active { spoke(location: location, length: length) }
    }

    private func systemWord(location: Int, length: Int) {
        if systemSpeaking { spoke(location: location, length: length) }
    }

    private func systemFinished() {
        guard systemSpeaking else { return }
        systemSpeaking = false
        advance()
    }

    /// 控制条上显示的语速："1×"、"1.25×"。
    nonisolated static func rateLabel(_ rate: Double) -> String {
        String(format: "%g×", rate)
    }

    /// 档位对应的 AVSpeechUtterance 语速（它的 0.5 是正常语速，1 是最快，不是倍数；按听感取的近似值）。
    nonisolated static func utteranceRate(_ rate: Double) -> Float {
        let normal = Double(AVSpeechUtteranceDefaultSpeechRate)
        let value = rate <= 1 ? normal * rate : normal + (rate - 1) * 0.13
        return Float(min(max(value, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
    }

    /// 这一段用哪种语言的语音读。夹着汉字或假名的段一律用中文或日文语音（用户 12-06：“Medical Associations（医学协会）：对医疗网站…”
    /// 被认成英语，英语语音把中文整个跳过了；中文、日文语音能读夹在里面的英文，反过来不行）。
    /// 别的段：够长（30 字起）就自己认，认不出或太短跟全文走。
    nonisolated static func speechLanguage(of text: String, overall: NLLanguage?) -> NLLanguage? {
        let scalars = text.unicodeScalars
        if scalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) { return .japanese }
        if scalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }) {
            let east: [NLLanguage] = [.simplifiedChinese, .traditionalChinese, .japanese]
            if let overall, east.contains(overall) { return overall }
            if let own = language(of: text), east.contains(own) { return own }
            return .simplifiedChinese
        }
        return (text.count >= 30 ? language(of: text) : nil) ?? overall
    }

    /// 文字的主要语言；认不出是 nil。
    nonisolated static func language(of text: String) -> NLLanguage? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(2000)))
        return recognizer.dominantLanguage
    }

    /// 这个语言用哪个语音（标识）：先用用户在系统设置“朗读内容”里给这个语言选的语音（Siri 语音就是在那里选的）；
    /// 没选过就找这个语言的 Siri 语音；都没有是 nil——不指定，系统按文字自己挑。
    /// （2026-12-08 实测：应用里列出来的语音不一定有 Siri 语音，所以不能只靠列表。）
    nonisolated static func systemVoiceID(for language: NLLanguage) -> String? {
        let chosen = CFPreferencesCopyAppValue("SpokenContentDefaultVoiceSelectionsByLanguage" as CFString, "com.apple.Accessibility" as CFString)
        if let id = chosenVoiceID(in: chosen as? [Any] ?? [], for: language) { return id }
        let voices = AVSpeechSynthesisVoice.speechVoices().map { (identifier: $0.identifier, language: $0.language) }
        return siriVoiceID(among: voices, prefixes: voicePrefixes(for: language))
    }

    /// 走不走系统的朗读服务：用户在系统设置“朗读内容”里给任何一个语言选过语音就走。跑测试时不走（它会真的出声，音量管不了）。
    nonisolated static func followsSystemSpeech() -> Bool {
        if NSClassFromString("XCTestCase") != nil { return false }
        let chosen = CFPreferencesCopyAppValue("SpokenContentDefaultVoiceSelectionsByLanguage" as CFString, "com.apple.Accessibility" as CFString)
        return !((chosen as? [Any]) ?? []).isEmpty
    }

    /// 把语速档位写进系统“朗读内容”里每个语言的语音设置（和系统设置里那个语速滑块是同一项，0.5 是正常语速）。
    /// 已经是这个值就不写。
    nonisolated static func writeSystemSpeechRate(_ rate: Double) {
        let key = "SpokenContentDefaultVoiceSelectionsByLanguage" as CFString, domain = "com.apple.Accessibility" as CFString
        guard let current = CFPreferencesCopyAppValue(key, domain) as? [Any],
              let changed = selections(current, withRate: Double(utteranceRate(rate))) else { return }
        CFPreferencesSetAppValue(key, changed as CFArray, domain)
        CFPreferencesAppSynchronize(domain)
    }

    /// 各语言的语音设置里的语速都换成 value（两位小数）；本来就都是这个值时是 nil。别的内容原样留着。
    nonisolated static func selections(_ selections: [Any], withRate value: Double) -> [Any]? {
        let value = (value * 100).rounded() / 100
        var changed = false
        let result = selections.map { item -> Any in
            guard var entry = item as? [String: Any], entry["voiceId"] != nil else { return item }
            if let old = entry["rate"] as? Double, abs(old - value) < 0.005 { return item }
            entry["rate"] = value
            changed = true
            return entry
        }
        return changed ? result : nil
    }

    /// 系统存的“各语言选的语音”：一个语言代码、一项设置交替排（cmn 是普通话，yue 是粤语，其余是 ja、en 这样的代码）。
    nonisolated static func chosenVoiceID(in selections: [Any], for language: NLLanguage) -> String? {
        let keys: [String]
        switch language {
        case .simplifiedChinese, .traditionalChinese: keys = ["cmn", "zh"]
        default: keys = [language.rawValue]
        }
        var found: [String: String] = [:]
        var key: String?
        for item in selections {
            if let code = item as? String { key = code; continue }
            if let key, let entry = item as? [String: Any], let id = entry["voiceId"] as? String, !id.isEmpty { found[key] = id }
            key = nil
        }
        return keys.compactMap { found[$0] }.first
    }

    /// 去掉不该念出来的 Markdown 标记：行首的 #、>、列表符号，以及 **、__、~~、`，还有方括号和花括号（用户 12-08：代码里的 [] 不用念）。换成等长的空格，字符位置不变。
    nonisolated static func speakable(_ text: String) -> String {
        let source = text as NSString
        let result = NSMutableString(string: text)
        let patterns = ["(?m)^[ \\t]*#{1,6}(?=[ \\t])", "(?m)^[ \\t]*[-*+>](?=[ \\t])", "\\*\\*|__|~~|`+", "[\\[\\]{}]"]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                result.replaceCharacters(in: match.range, with: String(repeating: " ", count: match.range.length))
            }
        }
        return result as String
    }

    /// 语言前缀按顺序找，第一个有 Siri 语音的前缀里的那个。
    nonisolated static func siriVoiceID(among voices: [(identifier: String, language: String)], prefixes: [String]) -> String? {
        for prefix in prefixes {
            if let hit = voices.first(where: { $0.language.hasPrefix(prefix) && $0.identifier.hasPrefix("com.apple.siri.") }) { return hit.identifier }
        }
        return nil
    }

    /// 写日志用：语音标识的最后一段（不含正文）。
    nonisolated static func shortVoiceName(_ identifier: String) -> String {
        identifier.hasPrefix("com.apple.siri.") ? "Siri " + (identifier.split(separator: ".").last.map(String.init) ?? "") : (identifier.split(separator: ".").last.map(String.init) ?? identifier)
    }

    nonisolated static func voicePrefixes(for language: NLLanguage) -> [String] {
        switch language {
        case .simplifiedChinese: return ["zh-CN", "zh-TW", "zh-HK"]
        case .traditionalChinese: return ["zh-TW", "zh-HK", "zh-CN"]
        case .english: return ["en-US", "en-"]
        case .japanese: return ["ja-"]
        default: return [language.rawValue + "-", language.rawValue]
        }
    }

    /// 按行拆开，凑成不超过 400 字的段：一段太长时开始出声慢。
    nonisolated static func parts(of text: String) -> [String] {
        var parts: [String] = [], current = ""
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if !current.isEmpty, current.count + line.count > 400 {
                parts.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// 这种语言对应的、应用能指定的已安装语音里音质最高的。同音质时优先常用地区（zh-CN、zh-TW、en-US、ja-JP）。
    nonisolated static func voice(for language: NLLanguage) -> AVSpeechSynthesisVoice? {
        let prefixes = voicePrefixes(for: language)
        let voices = AVSpeechSynthesisVoice.speechVoices()
        for prefix in prefixes {
            let matching = voices.filter { $0.language.hasPrefix(prefix) }
            if let best = matching.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
                // 同音质里有系统给这个语言的默认语音就用它（基础版里各语言有好几个新奇语音）。
                if let preferred = AVSpeechSynthesisVoice(language: best.language), preferred.quality.rawValue >= best.quality.rawValue {
                    return preferred
                }
                return best
            }
        }
        return nil
    }
}

extension BlockSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance), location = characterRange.location, length = characterRange.length
        Task { @MainActor in self.word(of: id, location: location, length: length) }
    }
}

extension BlockSpeaker: NSSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        // 被停下（跳段、换语速、停止）不算读完，只有自己读完才接下一段。
        guard finishedSpeaking else { return }
        Task { @MainActor in self.systemFinished() }
    }

    nonisolated func speechSynthesizer(_ sender: NSSpeechSynthesizer, willSpeakWord characterRange: NSRange, of string: String) {
        let location = characterRange.location, length = characterRange.length
        Task { @MainActor in self.systemWord(location: location, length: length) }
    }
}
