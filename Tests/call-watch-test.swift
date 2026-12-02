import Foundation

@main
enum CallWatchTest {
    static func main() {
        ignoresShorterThanFourSeconds()
        asksOnceAtFourSeconds()
        shortGapKeepsTheSameCall()
        dismissesPromptAfterThirtySeconds()
        leavesManualRecordingAlone()
        doesNotAskAgainForTheSameCall()
        asksAgainOnTheNextCall()
        hidesPromptWhileRecording()
        asksToStopWhenRecordingStartsDuringTheCall()
        recordingDuringTheHoldOwnsTheCall()
        shortGapDoesNotAskToStop()
        meetStaysUntilTheBrowserReleasesTheMic()
        matchesMeetWindows()
        matchesCallApps()
        fputs("ok\n", stderr)
    }
}

private func ignoresShorterThanFourSeconds() {
    var watch = CallWatch()
    expect(watch.tick(sample(at: 0, teams: true)), [])
    expect(watch.tick(sample(at: 3.9, teams: true)), [])
}

private func asksOnceAtFourSeconds() {
    var watch = CallWatch()
    expect(watch.tick(sample(at: 0, teams: true)), [])
    expect(watch.tick(sample(at: 4, teams: true)), [.showPrompt(.teams)])
    expect(watch.tick(sample(at: 6, teams: true)), [])
}

private func shortGapKeepsTheSameCall() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, teams: true))
    _ = watch.tick(sample(at: 4, teams: true))
    expect(watch.tick(sample(at: 6, teams: false)), [])
    expect(watch.tick(sample(at: 16, teams: false)), [])
    expect(watch.tick(sample(at: 17, teams: true)), [])
}

private func dismissesPromptAfterThirtySeconds() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, teams: true))
    _ = watch.tick(sample(at: 4, teams: true))
    expect(watch.tick(sample(at: 6, teams: false)), [])
    expect(watch.tick(sample(at: 36, teams: false)), [.dismissPrompt])
}

private func leavesManualRecordingAlone() {
    var watch = CallWatch()
    expect(watch.tick(sample(at: 0, teams: true, recording: true)), [])
    expect(watch.tick(sample(at: 4, teams: true, recording: true)), [])
    expect(watch.tick(sample(at: 5, teams: false, recording: true)), [])
    expect(watch.tick(sample(at: 35, teams: false, recording: true)), [])
}

private func doesNotAskAgainForTheSameCall() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, meet: true))
    expect(watch.tick(sample(at: 4, meet: true)), [.showPrompt(.meet)])
    watch.decline()
    expect(watch.tick(sample(at: 8, meet: true)), [])
}

private func asksAgainOnTheNextCall() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, teams: true))
    _ = watch.tick(sample(at: 4, teams: true))
    expect(watch.tick(sample(at: 6, teams: false)), [])
    expect(watch.tick(sample(at: 36, teams: false)), [.dismissPrompt])
    expect(watch.tick(sample(at: 40, teams: true)), [])
    expect(watch.tick(sample(at: 44, teams: true)), [.showPrompt(.teams)])
}

private func hidesPromptWhileRecording() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, teams: true))
    expect(watch.tick(sample(at: 4, teams: true)), [.showPrompt(.teams)])
    expect(watch.tick(sample(at: 6, teams: true, recording: true)), [.dismissPrompt])
}

private func asksToStopWhenRecordingStartsDuringTheCall() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, teams: true))
    expect(watch.tick(sample(at: 4, teams: true)), [.showPrompt(.teams)])
    expect(watch.tick(sample(at: 6, teams: true, recording: true)), [.dismissPrompt])
    expect(watch.tick(sample(at: 8, teams: false, recording: true)), [])
    expect(watch.tick(sample(at: 38, teams: false, recording: true)), [.showStopPrompt(.teams)])
    expect(watch.tick(sample(at: 40, teams: false, recording: true)), [])
}

private func recordingDuringTheHoldOwnsTheCall() {
    var watch = CallWatch()
    expect(watch.tick(sample(at: 0, teams: true)), [])
    expect(watch.tick(sample(at: 2, teams: true, recording: true)), [])
    expect(watch.tick(sample(at: 4, teams: true, recording: true)), [])
    expect(watch.tick(sample(at: 6, teams: false, recording: true)), [])
    expect(watch.tick(sample(at: 36, teams: false, recording: true)), [.showStopPrompt(.teams)])
}

private func shortGapDoesNotAskToStop() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, teams: true))
    _ = watch.tick(sample(at: 4, teams: true))
    expect(watch.tick(sample(at: 6, teams: true, recording: true)), [.dismissPrompt])
    expect(watch.tick(sample(at: 8, teams: false, recording: true)), [])
    expect(watch.tick(sample(at: 20, teams: true, recording: true)), [])
    expect(watch.tick(sample(at: 24, teams: false, recording: true)), [])
    expect(watch.tick(sample(at: 50, teams: false, recording: true)), [])
    expect(watch.tick(sample(at: 54, teams: false, recording: true)), [.showStopPrompt(.teams)])
}

private func meetStaysUntilTheBrowserReleasesTheMic() {
    var watch = CallWatch()
    _ = watch.tick(sample(at: 0, meet: true, meetMic: true))
    expect(watch.tick(sample(at: 4, meet: true, meetMic: true)), [.showPrompt(.meet)])
    expect(watch.tick(sample(at: 6, meet: false, meetMic: true, recording: true)), [.dismissPrompt])
    expect(watch.tick(sample(at: 20, meet: false, meetMic: true, recording: true)), [])
    expect(watch.tick(sample(at: 22, meet: false, meetMic: false, recording: true)), [])
    expect(watch.tick(sample(at: 50, meet: false, meetMic: false, recording: true)), [])
    expect(watch.tick(sample(at: 52, meet: false, meetMic: false, recording: true)), [.showStopPrompt(.meet)])
}

private func matchesMeetWindows() {
    expect(MeetWindow.isLiveCall(title: "Meet – 定例"), true)
    expect(MeetWindow.isLiveCall(title: "Meet - weekly"), true)
    expect(MeetWindow.isLiveCall(title: "abc-defg-hij"), true)
    expect(MeetWindow.isLiveCall(title: "会議 abc-defg-hij です"), true)
    expect(MeetWindow.isLiveCall(title: "xabc-defg-hij"), false)
    expect(MeetWindow.isLiveCall(title: "Google Meet"), false)
    expect(MeetWindow.isLiveCall(title: "Meet"), false)
    expect(MeetWindow.isLiveCall(document: "https://meet.google.com/abc-defg-hij"), true)
    expect(MeetWindow.isLiveCall(document: "https://meet.google.com/abc-defg-hij?authuser=0"), true)
    expect(MeetWindow.isLiveCall(document: "https://meet.google.com/landing"), false)
    expect(MeetWindow.isLiveCall(document: "https://meet.google.com/"), false)
    expect(MeetWindow.isLiveCall(document: "https://meet.google.com/new"), false)
}

private func matchesCallApps() {
    expect(CallApps.isTeams("com.microsoft.teams2"), true)
    expect(CallApps.isTeams("com.microsoft.teams2.helper"), true)
    expect(CallApps.isTeams("com.microsoft.teams2.modulehost"), true)
    expect(CallApps.isTeams("com.microsoft.teams"), true)
    expect(CallApps.isTeams("com.microsoft.teams.helper"), true)
    expect(CallApps.isTeams("com.microsoft.teams2.notificationcenter"), false)
    expect(CallApps.isMeetBrowser("com.google.Chrome.helper"), true)
    expect(CallApps.isMeetBrowser("com.apple.Safari"), true)
    expect(CallApps.isMeetBrowser("com.microsoft.edgemac"), true)
    expect(CallApps.isMeetBrowser("company.thebrowser.Browser"), true)
    expect(CallApps.isMeetBrowser("com.apple.WebKit.GPU"), false)
    expect(CallApps.isWebKitAudio("com.apple.WebKit.GPU"), true)
}

private func sample(
    at seconds: TimeInterval,
    teams: Bool = false,
    meet: Bool = false,
    meetMic: Bool = false,
    recording: Bool = false
) -> CallWatchInput {
    CallWatchInput(
        now: Date(timeIntervalSince1970: seconds),
        teams: teams,
        meet: meet,
        meetMic: meetMic,
        recording: recording
    )
}

private func expect<T: Equatable>(_ actual: T, _ expected: T) {
    guard actual == expected else {
        fputs("expected \(expected)\nactual   \(actual)\n", stderr)
        exit(1)
    }
}
