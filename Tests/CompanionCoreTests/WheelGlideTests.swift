import Foundation
import Testing
@testable import CompanionCore

/// 鼠标滚轮平滑滚动的距离分配。
@Suite struct WheelGlideTests {
    /// 按 120 Hz 走到停，返回每一步。
    private func run(_ glide: inout WheelGlide, limit: Int = 2000) -> [Int] {
        var steps: [Int] = []
        while !glide.isIdle, steps.count < limit { steps.append(glide.step(elapsed: 1.0 / 120)) }
        return steps
    }

    @Test(arguments: [4.0, 83, 417, 640, -576, 2370.7, -0.4, 1])
    func totalDistanceIsKept(pixels: Double) {
        var glide = WheelGlide()
        glide.add(pixels)
        let steps = run(&glide)
        #expect(glide.isIdle)
        #expect(abs(Double(steps.reduce(0, +)) - pixels) <= 1)
        #expect(steps.allSatisfy { pixels > 0 ? $0 >= 0 : $0 <= 0 })
    }

    @Test func oneNotchIsSpreadOverManyFramesAndNoStepIsLarge() {
        var glide = WheelGlide()
        glide.add(640)
        let steps = run(&glide)
        #expect(steps.count > 12)
        #expect(steps.count < 30, "四分之一秒内走完，不拖尾")
        #expect(steps.max()! < 170, "原来是一帧 640 像素")
        // 越走越慢
        #expect(steps.first! >= steps[steps.count / 2])
    }

    @Test func mostOfTheDistanceIsCoveredQuickly() {
        var glide = WheelGlide()
        glide.add(600)
        var covered = 0
        for _ in 0..<12 { covered += glide.step(elapsed: 1.0 / 120) }   // 0.1 秒
        #expect(covered > 560)
    }

    @Test func aSmallNotchSettlesQuicklyWithoutATail() {
        var glide = WheelGlide()
        glide.add(120)   // 一格三行
        let steps = run(&glide)
        #expect(steps.count <= 12, "约 0.1 秒内停")
        #expect(steps.filter { $0 <= 1 }.count <= 1, "末尾不一像素一像素地蹭")
        #expect(steps.last! <= steps[steps.count / 2], "最后一步不突然跳一下")
    }

    @Test func moreNotchesAddUp() {
        var glide = WheelGlide()
        glide.add(400)
        var total = glide.step(elapsed: 1.0 / 120)
        glide.add(400)
        total += run(&glide).reduce(0, +)
        #expect(abs(total - 800) <= 1)
    }

    @Test func reversingDropsWhatWasLeft() {
        var glide = WheelGlide()
        glide.add(600)
        let first = glide.step(elapsed: 1.0 / 120)
        #expect(first > 0)
        glide.add(-80)
        let steps = run(&glide)
        #expect(steps.allSatisfy { $0 <= 0 })
        #expect(abs(steps.reduce(0, +) + 80) <= 1)
    }

    @Test func frameRateDoesNotChangeTheDistance() {
        for hz in [60.0, 120, 144] {
            var glide = WheelGlide()
            glide.add(500)
            var total = 0, count = 0
            while !glide.isIdle, count < 2000 { total += glide.step(elapsed: 1 / hz); count += 1 }
            #expect(abs(total - 500) <= 1)
        }
    }

    @Test func idleAndBadInput() {
        var glide = WheelGlide()
        #expect(glide.step(elapsed: 1) == 0)
        glide.add(0); glide.add(.nan); glide.add(.infinity)
        #expect(glide.isIdle)
        glide.add(300)
        glide.reset()
        #expect(glide.isIdle)
        #expect(glide.step(elapsed: 0.01) == 0)
    }

    @Test func aLongStallStillEndsCleanly() {
        var glide = WheelGlide()
        glide.add(-333)
        #expect(glide.step(elapsed: 5) == -333)
        #expect(glide.isIdle)
    }
}
