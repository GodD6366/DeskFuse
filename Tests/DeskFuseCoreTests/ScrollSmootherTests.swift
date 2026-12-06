@testable import DeskFuseCore
import Testing

struct ScrollSmootherTests {
    private func drain(_ smoother: inout ScrollSmoother, elapsed: Double = 1.0 / 120) -> (y: Double, frames: Int) {
        var total = 0.0, frames = 0
        while let delta = smoother.frame(elapsed: elapsed) {
            total += delta.y
            frames += 1
            precondition(frames < 10_000)
        }
        return (total, frames)
    }

    @Test func oneTickGlidesTheAmplifiedStepOverSeveralFramesAndStops() {
        var smoother = ScrollSmoother()
        smoother.add(y: 1, x: 0)  // a stepped tick is lifted to the minimum step
        let (total, frames) = drain(&smoother)
        #expect(abs(total - ScrollSmoother.step * ScrollSmoother.speed) <= ScrollSmoother.deadZone)
        #expect(frames > 10)
        #expect(smoother.isIdle)
        #expect(smoother.frame(elapsed: 1.0 / 120).map { _ in true } == nil)
    }

    @Test func distanceIsIndependentOfTheFrameRate() {
        var at60 = ScrollSmoother(), at120 = ScrollSmoother()
        at60.add(y: -40, x: 0)
        at120.add(y: -40, x: 0)
        let first60 = at60.frame(elapsed: 1.0 / 60)!.y
        let first120 = at120.frame(elapsed: 1.0 / 120)!.y + at120.frame(elapsed: 1.0 / 120)!.y
        #expect(abs(first60 - first120) < 0.001)
        #expect(abs(drain(&at60, elapsed: 1.0 / 60).y + first60 + 120) <= ScrollSmoother.deadZone)
    }

    @Test func turningTheWheelAroundDropsTheOldGlide() {
        var smoother = ScrollSmoother()
        smoother.add(y: 30, x: 0)
        _ = smoother.frame(elapsed: 1.0 / 60)
        smoother.add(y: -30, x: 0)
        let next = smoother.frame(elapsed: 1.0 / 60)!
        #expect(next.y < 0)
        #expect(abs(drain(&smoother).y + next.y + 90) <= ScrollSmoother.deadZone)
    }
}
