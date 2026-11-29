import Foundation

/// 鼠标滚轮平滑滚动的距离分配：一格滚轮的距离不一步走完，按指数衰减分到后面十几帧。
/// 只算数，不碰事件。一个方向一份（WheelSmoother 里横、纵各一份）。
public struct WheelGlide: Equatable {
    /// 衰减的时间常数（秒）。约 0.09 秒走完九成五：拿掉一步跳几百像素，但不拖尾。
    /// 0.055（约 0.17 秒）试用时嫌太软、有拖影。
    public static let timeConstant = 0.03
    /// 每步按"剩余距离再多这么多像素"算，末尾仍有几像素的速度，干脆停住，
    /// 不在最后一像素一像素地蹭（那段慢尾巴看着像拖影）。
    public static let aimPast = 8.0
    /// WebKit 对不带精确位移的滚轮事件按每行这么多像素滚。
    public static let pixelsPerLine = 40.0

    /// 还没走完的距离（像素）。
    public private(set) var remaining = 0.0
    /// 不足一像素的零头，留到下一步。
    private var carry = 0.0

    public init() {}

    public var isIdle: Bool { remaining == 0 }

    /// 加上一格滚轮的距离。方向反了就丢掉上一段没走完的，手一停、往回拨时立刻跟手。
    public mutating func add(_ pixels: Double) {
        guard pixels != 0, pixels.isFinite else { return }
        if remaining != 0, (remaining > 0) != (pixels > 0) { reset() }
        remaining += pixels
    }

    public mutating func reset() {
        remaining = 0
        carry = 0
    }

    /// 过了 elapsed 秒，这一步走几个像素（整数，方向和剩余距离一致）。走完后 isIdle 为 true。
    public mutating func step(elapsed: Double) -> Int {
        guard remaining != 0 else { return 0 }
        let sign: Double = remaining > 0 ? 1 : -1
        var move = sign * (abs(remaining) + Self.aimPast) * (1 - exp(-max(elapsed, 0) / Self.timeConstant))
        if abs(move) >= abs(remaining) { move = remaining }
        remaining -= move
        if abs(remaining) < 0.5 {
            move += remaining
            remaining = 0
        }
        var whole = (move + carry).rounded(.towardZero)
        carry = move + carry - whole
        if remaining == 0 {
            whole += carry.rounded()
            carry = 0
        }
        return Int(whole)
    }
}
