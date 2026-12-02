import CoreMedia
import Foundation

enum EngineError: Error {
    case noDisplay
    case captureFailed(String)
}

@main
enum ClockTest {
    static func main() {
        checkContinuousGap()
        checkClockJump()
        checkSharedShift()
        checkSlackBoundary()
        checkReset()
        fputs("ok\n", stderr)
    }
}

private func checkContinuousGap() {
    var timeline = CaptureTimeline()
    timeline.beginStream()
    let first = timeline.place(start: time(100), duration: time(1))
    let second = timeline.place(start: time(101), duration: time(1))
    expect(seconds(first.0), 100)
    expect(seconds(second.0), 101)
    timeline.beginStream()
    let resumed = timeline.place(start: time(103), duration: time(1))
    expect(seconds(resumed.0), 103)
}

private func checkClockJump() {
    var timeline = CaptureTimeline()
    timeline.beginStream()
    _ = timeline.place(start: time(100), duration: time(1))
    timeline.beginStream()
    let resumed = timeline.place(start: time(0), duration: time(1))
    expect(seconds(resumed.0), 101)
}

private func checkSharedShift() {
    var timeline = CaptureTimeline()
    timeline.beginStream()
    _ = timeline.place(start: time(100), duration: time(1))
    timeline.beginStream()
    let first = timeline.place(start: time(0), duration: time(0.5))
    let second = timeline.place(start: time(0.5), duration: time(0.5))
    expect(seconds(first.0), 101)
    expect(seconds(second.0), 101.5)
}

private func checkSlackBoundary() {
    var kept = CaptureTimeline()
    kept.beginStream()
    _ = kept.place(start: time(0), duration: time(10))
    kept.beginStream()
    let inside = kept.place(start: time(15), duration: time(1))
    expect(seconds(inside.0), 15)

    var jumped = CaptureTimeline()
    jumped.beginStream()
    _ = jumped.place(start: time(0), duration: time(10))
    jumped.beginStream()
    let outside = jumped.place(start: time(15.1), duration: time(1))
    expect(seconds(outside.0), 10)
}

private func checkReset() {
    var timeline = CaptureTimeline()
    timeline.beginStream()
    _ = timeline.place(start: time(100), duration: time(1))
    timeline.reset()
    timeline.beginStream()
    let fresh = timeline.place(start: time(0), duration: time(1))
    expect(seconds(fresh.0), 0)
}

private func time(_ seconds: Double) -> CMTime {
    CMTime(seconds: seconds, preferredTimescale: 1_000_000)
}

private func seconds(_ time: CMTime) -> Double {
    time.seconds
}

private func expect(_ actual: Double, _ expected: Double) {
    guard abs(actual - expected) < 0.001 else {
        fputs("expected \(expected)\nactual   \(actual)\n", stderr)
        exit(1)
    }
}
