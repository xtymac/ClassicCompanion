import CoreAudio
import Foundation

/// 这个应用的 WebKit 媒体（GPU）进程这一刻有没有在输出声音：用 CoreAudio 的进程对象读（macOS 14.2 起有，应用最低 15）。
/// 用途：切换走时在播放、留在下面渲染的那一页什么时候算放完（ChatTabs 的“切换走时还在播放声音的标签页”）。
/// WebKit 的媒体状态（requestMediaPlaybackState）在第一次朗读以后一直报 "playing"，放完、手动停下都一样
/// （11-26 实测 55 分钟以上）；ChatGPT 的播放器也不在网页的文档里，网页里看不到。同一次实测里，这个进程的
/// kAudioProcessPropertyIsRunningOutput 只在朗读出声时为真，放完、停下后 0.25 秒内变回假，所以按它判断。
///
/// 结果：true 在输出；false 没有输出；nil 读不出来（找不到媒体进程、CoreAudio 报错）。
/// 进程对象列表读到了、里面没有这个 pid：算 false。CoreAudio 只给打开过音频的进程建进程对象，没打开过音频就不可能在输出；
/// 只有列表本身读成功时才这样算，列表读不出来是 nil。列表里有、但读它的 IsRunningOutput 出错：nil。
/// 媒体进程是这个应用所有标签页共用的：读到的是整个应用的网页声音，不分标签页。
enum MediaProcessAudio {
    /// 进程对象列表里的一项：pid（读不出来是 nil）和它在不在输出（读不出来是 nil）。
    struct Entry: Equatable {
        var pid: pid_t?
        var runningOutput: Bool?
    }

    /// pid 这个进程在不在输出。objects 是进程对象列表（读不出来是 nil）。规则见上面。
    static func output(of pid: pid_t, in objects: [Entry]?) -> Bool? {
        guard let objects else { return nil }
        guard let entry = objects.first(where: { $0.pid == pid }) else { return false }
        return entry.runningOutput
    }

    /// 读 CoreAudio，pid 这个进程这一刻在不在输出声音。
    static func isRunningOutput(pid: pid_t) -> Bool? {
        output(of: pid, in: processObjects(matching: pid))
    }

    /// 读进程对象列表；只对 pid 对得上的那一项再读它在不在输出（别的不读）。列表读不出来是 nil。
    private static func processObjects(matching pid: pid_t) -> [Entry]? {
        guard let ids = readArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else {
            return nil
        }
        return ids.map { object in
            let objectPID: pid_t? = readScalar(object, kAudioProcessPropertyPID)
            guard objectPID == pid else { return Entry(pid: objectPID, runningOutput: nil) }
            let running: UInt32? = readScalar(object, kAudioProcessPropertyIsRunningOutput)
            return Entry(pid: objectPID, runningOutput: running.map { $0 != 0 })
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func readArray(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID]? {
        var where_ = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &where_, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !ids.isEmpty else { return [] }
        guard AudioObjectGetPropertyData(object, &where_, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func readScalar<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var where_ = address(selector)
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(object, &where_, 0, nil, &size, &value) == noErr,
              size == UInt32(MemoryLayout<T>.size) else { return nil }
        return value
    }
}

extension WebRuntime {
    /// 这个网页视图的媒体进程这一刻有没有在输出声音（MediaProcessAudio）。媒体进程的 pid 用“重启音频”的同一个查法
    /// （mediaProcessID(of:)），查不到是 nil。
    func mediaProcessOutputsAudio() -> Bool? {
        guard let pid = Self.mediaProcessID(of: webView) else { return nil }
        return MediaProcessAudio.isRunningOutput(pid: pid)
    }
}
