import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import Speech

enum PermissionTarget: Sendable {
    case microphone
    case screen
}

final class UIHooks: @unchecked Sendable {
    var status: @Sendable (String) -> Void = { _ in }
    var line: @Sendable (String) -> Void = { _ in }
    var volatile: @Sendable (Speaker, String) -> Void = { _, _ in }
    var path: @Sendable (String?) -> Void = { _ in }
    var permission: @Sendable (PermissionTarget?) -> Void = { _ in }
    var notice: @Sendable (String) -> Void = { _ in }
    var running: @Sendable (Bool) -> Void = { _ in }
    var preparing: @Sendable (Bool) -> Void = { _ in }
    var finish: @Sendable (URL, @escaping @Sendable () -> Void) -> Void = { _, done in done() }
    var sessionLines: @Sendable ([String]) -> Void = { _ in }
    var reveal: @Sendable () -> Void = {}
    var holdDisplay: @Sendable () -> Void = {}
    var releaseDisplay: @Sendable () -> Void = {}
    var cancelDisplay: @Sendable () -> Void = {}
}

final class Router: @unchecked Sendable {
    private let lock = NSLock()
    private var store: SessionStore?
    private var system: LiveChannel?
    private var microphone: LiveChannel?

    func set(store: SessionStore, system: LiveChannel, microphone: LiveChannel) {
        lock.lock()
        self.store = store
        self.system = system
        self.microphone = microphone
        lock.unlock()
    }

    func clear() {
        lock.lock()
        store = nil
        system = nil
        microphone = nil
        lock.unlock()
    }

    func ingest(_ speaker: Speaker, _ buffer: AVAudioPCMBuffer?, at time: CMTime, duration: CMTime) {
        lock.lock()
        let store = store
        let channel = speaker == .system ? system : microphone
        lock.unlock()
        if let buffer {
            store?.write(speaker, buffer: buffer)
            channel?.append(buffer)
        }
        store?.mix(speaker, buffer: buffer, at: time, duration: duration)
    }

    func appendTranscript(_ speaker: Speaker, text: String, at date: Date, start: Double, end: Double) -> String? {
        lock.lock()
        let store = store
        lock.unlock()
        return store?.append(speaker: speaker, text: text, at: date, start: start, end: end)
    }

    func systemAudioTime() -> Double {
        lock.lock()
        let channel = system
        lock.unlock()
        return channel?.audioTime() ?? 0
    }
}

actor Engine {
    private let hooks: UIHooks
    private let words: FrequentWordsStore
    private let router = Router()
    private let capture = SystemCapture()
    private let maxSeconds: TimeInterval
    private var system: LiveChannel?
    private var microphone: LiveChannel?
    private var store: SessionStore?
    private var sessionLocale: Locale?
    private var sessionFormat: AVAudioFormat?
    private var active = false
    private var busy = false
    private var rotating = false
    private var awaitingTitle = false
    private var generation = 0
    private var limitTask: Task<Void, Never>?
    private var captions: CaptionWatch?
    private var askedAccessibility = false
    private var recoveringCapture = false
    private var captureInterruptedAgain = false
    private var captureInterruptions: [ContinuousClock.Instant] = []

    init(hooks: UIHooks, words: FrequentWordsStore) {
        self.hooks = hooks
        self.words = words
        if let raw = ProcessInfo.processInfo.environment["SESSION_MAX_SECONDS"],
           let value = TimeInterval(raw), value >= 1 {
            maxSeconds = value
        } else {
            maxSeconds = 7_200
        }
    }

    func start() async -> Bool {
        guard !active, !busy, !rotating, !awaitingTitle else { return false }
        busy = true
        let token = generation
        hooks.holdDisplay()
        hooks.preparing(true)
        hooks.permission(nil)
        defer {
            busy = false
            hooks.preparing(false)
            hooks.cancelDisplay()
        }
        var started = false
        do {
            _ = try SessionStore.sessionsRoot(create: true)
            try await ensurePermissions()
            hooks.status("日本語の認識モデルを確認しています")
            guard let locale = await SpeechSetup.japaneseLocale() else {
                throw EngineError.japaneseUnavailable
            }
            let probe = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange]
            )
            try await SpeechSetup.installModel(for: [probe]) { [hooks] message in
                hooks.status(message)
            }
            guard let format = await SpeechSetup.chooseFormat(for: probe) else {
                throw EngineError.formatUnavailable
            }
            fputs("認識の形式: \(format)\n", stderr)
            if try await startSession(locale: locale, format: format, token: token) {
                hooks.releaseDisplay()
                started = true
            }
        } catch {
            hooks.running(false)
            hooks.status(error.localizedDescription)
            if let engineError = error as? EngineError {
                switch engineError {
                case .microphoneDenied:
                    hooks.permission(.microphone)
                case .screenDenied:
                    hooks.permission(.screen)
                default:
                    hooks.permission(nil)
                }
            }
            hooks.reveal()
        }
        return started
    }

    func stop() async {
        generation += 1
        limitTask?.cancel()
        guard active else { return }
        let directory = await teardown()
        await deliver(directory, status: "保存しました")
    }

    func reset(save: Bool) async -> Bool {
        guard active, !busy, !rotating, !awaitingTitle else { return false }
        busy = true
        defer { busy = false }
        generation += 1
        limitTask?.cancel()
        _ = await teardown(discard: !save)
        if !save {
            hooks.path(nil)
        }
        return true
    }

    private func startSession(locale: Locale, format: AVAudioFormat, token: Int) async throws -> Bool {
        let store = try SessionStore.create(format: format)
        let system = LiveChannel(speaker: .system, locale: locale, format: format)
        let microphone = LiveChannel(speaker: .microphone, locale: locale, format: format)
        wire(system)
        wire(microphone)
        do {
            try await system.prepare()
            try await microphone.prepare()
        } catch {
            await system.finish()
            await microphone.finish()
            store.discard()
            throw error
        }

        self.store = store
        self.system = system
        self.microphone = microphone
        self.sessionLocale = locale
        self.sessionFormat = format
        router.set(store: store, system: system, microphone: microphone)
        installHandlers()

        do {
            try await beginCapture(format)
        } catch {
            await capture.stop()
            await system.finish()
            await microphone.finish()
            router.clear()
            store.discard()
            self.store = nil
            self.system = nil
            self.microphone = nil
            hooks.path(nil)
            throw error
        }

        guard generation == token else {
            await capture.stop()
            await system.finish()
            await microphone.finish()
            router.clear()
            store.close()
            let directory = store.directory
            self.store = nil
            self.system = nil
            self.microphone = nil
            hooks.path(directory.path)
            hooks.running(false)
            await deliver(directory, status: "保存しました")
            return false
        }

        active = true
        captureInterruptions.removeAll()
        hooks.path(store.directory.path)
        hooks.running(true)
        startCaptions()
        hooks.status(runningStatus())
        armLimit()
        return true
    }

    private func beginCapture(_ format: AVAudioFormat) async throws {
        do {
            try await capture.start(
                captureRate: Int(format.sampleRate),
                channels: Int(format.channelCount),
                output: format
            )
        } catch {
            let alreadyFallback = Int(format.sampleRate) == 48_000 && format.channelCount == 1
            if alreadyFallback { throw error }
            fputs("指定した形式で開始できなかったため、48 kHz・モノラルで再試行します: \(error)\n", stderr)
            try await capture.start(captureRate: 48_000, channels: 1, output: format)
        }
    }

    private func wire(_ channel: LiveChannel) {
        let speaker = channel.speaker
        channel.onFinal = { [router, hooks, words] text, start, end in
            let text = words.apply(text)
            guard let line = router.appendTranscript(speaker, text: text, at: Date(), start: start, end: end) else { return }
            hooks.line(line)
        }
        channel.onVolatile = { [hooks] text in
            hooks.volatile(speaker, text)
        }
        channel.onFailure = { [hooks] message in
            hooks.status(message)
        }
        if speaker == .microphone {
            channel.onLag = { [capture, hooks] in
                capture.preferDecimation()
                hooks.status("自分の字幕が2秒以上遅れたため、マイクの変換を切り替えました")
            }
        }
    }

    nonisolated func installHandlers() {
        capture.onBuffer = { [router] speaker, buffer, time, duration in
            router.ingest(speaker, buffer, at: time, duration: duration)
        }
        capture.onStopped = { message in
            Task { await self.recoverCapture(message) }
        }
    }

    private func recoverCapture(_ message: String) async {
        guard active else { return }
        if recoveringCapture {
            captureInterruptedAgain = true
            return
        }
        recoveringCapture = true
        defer { recoveringCapture = false }

        let token = generation
        let now = ContinuousClock().now
        captureInterruptions.removeAll { $0.duration(to: now) > .seconds(30) }
        captureInterruptions.append(now)
        if captureInterruptions.count > 3 {
            fputs("\(message)。再開を打ち切ります\n", stderr)
            await unexpectedStop(message)
            return
        }

        fputs("\(message)。取り込みを再開します\n", stderr)
        hooks.status("マイクが切り替わったため、取り込みを再開しています")
        guard let format = sessionFormat else {
            await unexpectedStop(message)
            return
        }

        var failure = message
        for attempt in 0..<3 {
            guard active, generation == token, !rotating else { return }
            let pause: Duration = attempt == 0 ? .milliseconds(300) : .milliseconds(400)
            try? await Task.sleep(for: pause)
            guard active, generation == token, !rotating else { return }
            captureInterruptedAgain = false
            do {
                try await beginCapture(format)
            } catch {
                guard active, generation == token, !rotating else { return }
                failure = "音の取り込みが止まりました。\(error.localizedDescription)"
                fputs("音の取り込みの再開に失敗しました: \(error)\n", stderr)
                continue
            }
            guard active, generation == token, !rotating else {
                if !active, !rotating {
                    await capture.stop()
                }
                return
            }
            if captureInterruptedAgain {
                failure = message
                fputs("再開直後に取り込みが止まりました\n", stderr)
                continue
            }
            fputs("音の取り込みを再開しました\n", stderr)
            hooks.status(runningStatus())
            return
        }
        guard active, generation == token, !rotating else { return }
        await unexpectedStop(failure)
    }

    private func unexpectedStop(_ message: String) async {
        guard active else { return }
        generation += 1
        let directory = await teardown()
        await deliver(directory, status: message)
    }

    private func armLimit() {
        generation += 1
        let token = generation
        let maxSeconds = maxSeconds
        limitTask?.cancel()
        limitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(maxSeconds))
            guard !Task.isCancelled else { return }
            await self?.rotate(token: token)
        }
    }

    private func rotate(token: Int) async {
        guard token == generation, active, let locale = sessionLocale, let format = sessionFormat else { return }
        rotating = true
        defer { rotating = false }
        hooks.notice("—— ここまでを保存し、新しいファイルを開始しました ——")
        await teardown(updateUI: false)
        guard token == generation else {
            hooks.running(false)
            hooks.status("停止中")
            return
        }
        do {
            _ = try await startSession(locale: locale, format: format, token: token)
        } catch {
            hooks.running(false)
            hooks.status(error.localizedDescription)
        }
    }

    @discardableResult
    private func teardown(updateUI: Bool = true, discard: Bool = false) async -> URL? {
        let directory = store?.directory
        active = false
        captureInterruptions.removeAll()
        captureInterruptedAgain = false
        limitTask?.cancel()
        await capture.stop()
        await system?.finish()
        await microphone?.finish()
        let log = captions?.stop() ?? SpeakerLog(marks: [], localNames: [])
        captions = nil
        if discard {
            store?.discard()
        } else if let store {
            let until = system?.audioTime() ?? 0
            var labels: [Int: String] = [:]
            for (index, segment) in store.snapshot().enumerated() where segment.speaker == .system {
                if let name = SpeakerAssign.remoteLabel(
                    start: segment.start,
                    end: segment.end,
                    marks: log.marks,
                    localNames: log.localNames,
                    until: until
                ) {
                    labels[index] = name
                }
            }
            let lines = store.replaceRemoteLabels(labels)
            if updateUI {
                hooks.sessionLines(lines)
            }
            store.close()
        }
        router.clear()
        store = nil
        system = nil
        microphone = nil
        if updateUI {
            hooks.running(false)
        }
        return discard ? nil : directory
    }

    private func deliver(_ directory: URL?, status: String) async {
        guard let directory else { return }
        awaitingTitle = true
        defer { awaitingTitle = false }
        hooks.status(status)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            hooks.finish(directory) {
                continuation.resume()
            }
        }
    }

    private func runningStatus() -> String {
        let base = maxSeconds == 7_200 ? "録音中" : "録音中（\(Int(maxSeconds))秒で区切ります）"
        if AXIsProcessTrusted() { return base }
        return base + "。話者名にはアクセシビリティの許可が必要です"
    }

    private func startCaptions() {
        if !AXIsProcessTrusted(), !askedAccessibility {
            askedAccessibility = true
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        let watch = CaptionWatch()
        watch.start { [router] in
            router.systemAudioTime()
        }
        captions = watch
    }

    private func ensurePermissions() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
            }
            if !granted { throw EngineError.microphoneDenied }
        default:
            throw EngineError.microphoneDenied
        }
        // CGPreflight / CGRequest は最近の macOS で偽陰性・ダイアログ不出になりやすい。
        // ScreenCaptureKit 本体と同じ SCShareableContent で確かめる。
        if CGPreflightScreenCaptureAccess() { return }
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            let detail = (error as NSError).localizedDescription
            throw EngineError.screenDenied(detail)
        }
    }
}

@main
struct Entry {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let hooks = UIHooks()
    private let words: FrequentWordsStore
    private let engine: Engine
    private var window: NSWindow?
    private var statusLabel = FittingTextField(labelWithString: "停止中")
    private var opponentLine = FittingTextField(labelWithString: "相手　…")
    private var selfLine = FittingTextField(labelWithString: "自分　…")
    private let latestButton = StampButton()
    private let hotKey = RecordingHotKey()
    private var closingAfterStop = false
    private var pathLabel = NSTextField(labelWithString: "")
    private var textView = NSTextView()
    private var scrollView = NSScrollView()
    private let startButton = StampButton()
    private let sideButton = StampButton()
    private let recordsButton = StampButton()
    private let seal = SealDot()
    private var sessionPath: String?
    private var permissionTarget: PermissionTarget?
    private let resetButton = StampButton()
    private let displayGate = DisplayGate()
    private var running = false
    private var preparing = false
    private var naming = false
    private var resetting = false
    private var askingReset = false
    private var recordings: RecordingsController?
    private var frequentWords: FrequentWordsController?
    private var saveLocation: SaveLocationController?
    private var titleQueue = TitlePromptQueue()
    private var presentingTitle = false
    private var closeAfterTitle = false
    private let deferredTitleStatus = "保存しました。名前は戻ってから付けます"
    private var statusItem: NSStatusItem?
    private var statusToggle: NSMenuItem?
    private var callSettings = CallWatchSettings.off
    private var callWatch = CallWatch()
    private var callDetect: CallDetect?
    private var autoStartedRecording = false
    private var autoStartPending = false
    private var callStatusText: String?
    private var loggedCallDetail = ""
    private var autoStartItem: NSMenuItem?
    private var autoStopItem: NSMenuItem?
    private var callPanel: NSPanel?
    private var callPromptMessage: NSTextField?
    private var callPromptDetail: NSTextField?
    private var callPromptVisible = false

    override init() {
        let words = FrequentWordsStore()
        self.words = words
        engine = Engine(hooks: hooks, words: words)
        super.init()
        wire()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        hotKey.onPress = { [weak self] in
            self?.toggleRecording(nil)
        }
        hotKey.install()
        let window = makeWindow()
        self.window = window
        window.delegate = self
        installStatusItem()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        startCallDetect()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await presentPendingTitles() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow(nil)
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await engine.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func wire() {
        hooks.status = { [weak self] text in
            Task { @MainActor in self?.setStatus(text) }
        }
        hooks.reveal = { [weak self] in
            Task { @MainActor in
                guard let self, self.window?.isVisible != true else { return }
                self.showMainWindow(nil)
            }
        }
        let present: @Sendable (DisplayGate.Piece) -> Void = { [weak self, displayGate] piece in
            switch displayGate.intake(piece) {
            case .held:
                return
            case .show(let generation):
                Task { @MainActor in
                    guard let self, displayGate.current() == generation else { return }
                    self.apply(piece)
                }
            }
        }
        hooks.line = { present(.line($0)) }
        hooks.sessionLines = { [weak self, displayGate] lines in
            let generation = displayGate.current()
            Task { @MainActor in
                guard let self, displayGate.current() == generation else { return }
                self.clearTranscript()
                for line in lines {
                    self.appendLine(line)
                }
            }
        }
        hooks.volatile = { speaker, text in
            present(speaker == .system ? .system(text) : .microphone(text))
        }
        hooks.holdDisplay = { [displayGate] in
            displayGate.hold()
        }
        hooks.releaseDisplay = { [weak self, displayGate] in
            guard let release = displayGate.release() else { return }
            Task { @MainActor in
                guard let self, displayGate.current() == release.generation else { return }
                self.clearTranscript()
                for piece in release.pending {
                    self.apply(piece)
                }
            }
        }
        hooks.cancelDisplay = { [displayGate] in
            displayGate.cancel()
        }
        hooks.path = { [weak self] path in
            Task { @MainActor in
                self?.sessionPath = path
                self?.pathLabel.stringValue = path ?? ""
                self?.refreshSideButton()
                self?.recordings?.reload(selecting: nil)
            }
        }
        hooks.permission = { [weak self] target in
            Task { @MainActor in
                self?.permissionTarget = target
                self?.refreshSideButton()
            }
        }
        hooks.notice = { present(.notice($0)) }
        hooks.running = { [weak self] running in
            Task { @MainActor in
                guard let self else { return }
                self.running = running
                self.seal.active = running
                if running, self.autoStartPending {
                    self.autoStartedRecording = true
                    self.autoStartPending = false
                } else if !running {
                    self.autoStartedRecording = false
                    self.autoStartPending = false
                }
                self.refreshStartButton()
                self.recordings?.noteActivityChanged()
                if !running {
                    self.setVolatile(.system, "")
                    self.setVolatile(.microphone, "")
                    await self.presentPendingTitles()
                }
            }
        }
        hooks.preparing = { [weak self] preparing in
            Task { @MainActor in
                self?.preparing = preparing
                self?.refreshStartButton()
            }
        }
        hooks.finish = { [weak self] url, done in
            Task { @MainActor in
                guard let self else {
                    done()
                    return
                }
                self.titleQueue.add(url.path)
                if self.titlePrompt().asksNow {
                    await self.presentPendingTitles()
                } else if !NSApp.isActive {
                    self.noteDeferredTitle()
                }
                done()
            }
        }
    }

    private func recordingControl() -> (title: String, enabled: Bool) {
        let locked = naming || resetting || askingReset
        if locked {
            return (running ? "停止" : "開始", false)
        }
        if preparing && !running {
            return ("準備中", false)
        }
        if running {
            return ("停止", true)
        }
        return ("開始", true)
    }

    private func refreshStartButton() {
        let control = recordingControl()
        let locked = naming || resetting || askingReset
        startButton.title = control.title
        startButton.isEnabled = control.enabled
        startButton.toolTip = "⌘⇧R"
        resetButton.isEnabled = running && !locked && !preparing
        statusToggle?.title = control.title
        statusItem?.button?.image = running ? MenuBarMark.recording : MenuBarMark.idle
        statusItem?.button?.setAccessibilityLabel(running ? "記録音、録音中" : "記録音")
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        statusItem?.button?.toolTip = text
    }

    @objc func toggleRecording(_ sender: Any?) {
        pressStart()
    }

    @objc private func showMainWindow(_ sender: Any?) {
        guard let window else { return }
        let alreadyActive = NSApp.isActive
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if alreadyActive {
            Task { await presentPendingTitles() }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshStartButton()
        refreshCallMenu()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender == callPanel {
            return true
        }
        if closingAfterStop {
            return true
        }
        if !running && presentingTitle {
            closeAfterTitle = true
            return false
        }
        if !running && !titleQueue.paths.isEmpty && titlePrompt().asksNow {
            closeAfterTitle = true
            Task { await presentPendingTitles() }
            return false
        }
        return true
    }

    private func installMenu() {
        let appMenu = NSMenu()
        let toggle = NSMenuItem(title: "録音の開始と停止", action: #selector(toggleRecording(_:)), keyEquivalent: "r")
        toggle.keyEquivalentModifierMask = [.command, .shift]
        toggle.target = self
        appMenu.addItem(toggle)
        let reset = NSMenuItem(title: "録音をリセット", action: #selector(resetRecording(_:)), keyEquivalent: "")
        reset.target = self
        appMenu.addItem(reset)
        let archive = NSMenuItem(title: "これまでの記録", action: #selector(showRecordingsMenu(_:)), keyEquivalent: "")
        archive.target = self
        appMenu.addItem(archive)
        let minutes = NSMenuItem(title: "議事録", action: #selector(showMinutesMenu(_:)), keyEquivalent: "")
        minutes.target = self
        appMenu.addItem(minutes)
        let vocabulary = NSMenuItem(title: "頻出ワード", action: #selector(showFrequentWordsMenu(_:)), keyEquivalent: "")
        vocabulary.target = self
        appMenu.addItem(vocabulary)
        let location = NSMenuItem(title: "保存先", action: #selector(showSaveLocationMenu(_:)), keyEquivalent: "")
        location.target = self
        appMenu.addItem(location)
        appMenu.addItem(.separator())
        let autoStart = NSMenuItem(title: "通話を検知したら録音を始める", action: #selector(toggleCallAutoStart(_:)), keyEquivalent: "")
        autoStart.target = self
        appMenu.addItem(autoStart)
        let autoStop = NSMenuItem(title: "通話が終わったら録音を止める", action: #selector(toggleCallAutoStop(_:)), keyEquivalent: "")
        autoStop.target = self
        appMenu.addItem(autoStop)
        autoStartItem = autoStart
        autoStopItem = autoStop
        refreshCallMenu()
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        let main = NSMenu()
        main.addItem(appItem)
        main.addItem(editMenuItem())
        NSApp.mainMenu = main
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        let toggle = NSMenuItem(title: "開始", action: #selector(toggleRecording(_:)), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        let show = NSMenuItem(title: "記録音を表示", action: #selector(showMainWindow(_:)), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        item.button?.imageScaling = .scaleProportionallyDown
        statusItem = item
        statusToggle = toggle
        refreshStartButton()
        setStatus(statusLabel.stringValue)
    }

    private func editMenuItem() -> NSMenuItem {
        let menu = NSMenu(title: "編集")
        menu.addItem(editItem("カット", #selector(NSText.cut(_:)), "x"))
        menu.addItem(editItem("コピー", #selector(NSText.copy(_:)), "c"))
        menu.addItem(editItem("ペースト", #selector(NSText.paste(_:)), "v"))
        menu.addItem(editItem("すべてを選択", #selector(NSText.selectAll(_:)), "a"))
        let item = NSMenuItem()
        item.title = "編集"
        item.submenu = menu
        return item
    }

    private func editItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = nil
        return item
    }

    private func refreshSideButton() {
        if permissionTarget != nil {
            sideButton.title = "設定"
            sideButton.isEnabled = true
        } else {
            sideButton.title = "フォルダ"
            sideButton.isEnabled = sessionPath != nil
        }
    }

    @objc private func resetRecording(_ sender: Any?) {
        pressReset()
    }

    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(resetRecording(_:)) {
            return running && !naming && !resetting && !askingReset && !preparing
        }
        if menuItem.action == #selector(toggleRecording(_:)) {
            return recordingControl().enabled
        }
        if menuItem.action == #selector(toggleCallAutoStop(_:)) {
            return callSettings.autoStart
        }
        return true
    }

    private func pressStart() {
        guard !naming, !resetting, !askingReset else { return }
        Task {
            if running {
                await engine.stop()
            } else {
                _ = await engine.start()
            }
        }
    }

    private func startCallDetect() {
        if let support = try? SessionsRoot.supportDirectory(create: true) {
            callSettings = CallWatchSettings.load(from: CallWatchSettings.fileURL(in: support))
        }
        refreshCallMenu()
        let detect = CallDetect()
        detect.onObservation = { [weak self] observation in
            Task { @MainActor in
                self?.handleCall(observation)
            }
        }
        detect.start()
        callDetect = detect
    }

    private func handleCall(_ observation: CallObservation) {
        let input = CallWatchInput(
            now: Date(),
            teams: observation.teams,
            meet: observation.meet,
            recording: running,
            preparing: preparing,
            naming: naming || presentingTitle,
            resetting: resetting || askingReset,
            autoStarted: autoStartedRecording,
            settings: callSettings
        )
        for effect in callWatch.tick(input) {
            switch effect {
            case .showPrompt(let kind):
                showCallPrompt(kind: kind, detail: observation.detail)
            case .dismissPrompt:
                hideCallPrompt()
            case .startRecording:
                autoStartPending = true
                Task {
                    let started = await engine.start()
                    if !started {
                        autoStartPending = false
                    }
                }
            case .stopRecording:
                autoStartedRecording = false
                autoStartPending = false
                Task { await engine.stop() }
            }
        }
        noteCallDetail(observation.detail)
    }

    private func noteCallDetail(_ detail: String) {
        if detail != loggedCallDetail {
            loggedCallDetail = detail
            if !detail.isEmpty {
                fputs("通話の検知: \(detail)\n", stderr)
            }
        }
        guard !running, !preparing else { return }
        if !detail.isEmpty {
            if statusLabel.stringValue == "停止中" || statusLabel.stringValue == callStatusText {
                setStatus(detail.replacingOccurrences(of: "\n", with: " / "))
                callStatusText = statusLabel.stringValue
            }
            return
        }
        if let callStatusText, statusLabel.stringValue == callStatusText {
            setStatus("停止中")
            self.callStatusText = nil
        }
    }

    private func refreshCallMenu() {
        autoStartItem?.state = callSettings.autoStart ? .on : .off
        autoStopItem?.state = callSettings.autoStop ? .on : .off
    }

    private func saveCallSettings(_ settings: CallWatchSettings) -> Bool {
        do {
            let support = try SessionsRoot.supportDirectory(create: true)
            try settings.save(to: CallWatchSettings.fileURL(in: support))
            return true
        } catch {
            setStatus("通話の設定を置けません")
            return false
        }
    }

    @objc private func toggleCallAutoStart(_ sender: Any?) {
        let next = callSettings.settingAutoStart(!callSettings.autoStart)
        guard saveCallSettings(next) else { return }
        callSettings = next
        refreshCallMenu()
    }

    @objc private func toggleCallAutoStop(_ sender: Any?) {
        guard callSettings.autoStart else { return }
        let next = callSettings.settingAutoStop(!callSettings.autoStop)
        guard saveCallSettings(next) else { return }
        callSettings = next
        refreshCallMenu()
    }

    private func showCallPrompt(kind: CallKind, detail: String) {
        let panel = callPanel ?? makeCallPanel()
        callPromptMessage?.stringValue = kind == .teams ? "Teams の通話を検知しました" : "Meet の通話を検知しました"
        callPromptDetail?.stringValue = detail
        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 24, y: visible.maxY - size.height - 24))
        }
        callPromptVisible = true
        panel.orderFrontRegardless()
    }

    private func hideCallPrompt() {
        callPromptVisible = false
        callPanel?.orderOut(nil)
    }

    private func makeCallPanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 150),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "記録音"
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let message = NSTextField(labelWithString: "通話を検知しました")
        message.frame = NSRect(x: 20, y: 98, width: 340, height: 22)
        message.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: "")
        detail.frame = NSRect(x: 20, y: 52, width: 340, height: 42)
        detail.font = NSFont.systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 2
        let record = NSButton(title: "録音する", target: self, action: #selector(acceptCallPrompt(_:)))
        record.frame = NSRect(x: 20, y: 16, width: 110, height: 28)
        record.bezelStyle = .rounded
        let skip = NSButton(title: "今はしない", target: self, action: #selector(declineCallPrompt(_:)))
        skip.frame = NSRect(x: 140, y: 16, width: 110, height: 28)
        skip.bezelStyle = .rounded
        panel.contentView?.addSubview(message)
        panel.contentView?.addSubview(detail)
        panel.contentView?.addSubview(record)
        panel.contentView?.addSubview(skip)
        callPromptMessage = message
        callPromptDetail = detail
        callPanel = panel
        return panel
    }

    @objc private func acceptCallPrompt(_ sender: Any?) {
        guard !naming, !resetting, !askingReset, !preparing, !running else { return }
        hideCallPrompt()
        callWatch.notePromptClosed()
        pressStart()
    }

    @objc private func declineCallPrompt(_ sender: Any?) {
        hideCallPrompt()
        callWatch.decline()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == callPanel, callPromptVisible else { return }
        callPromptVisible = false
        callWatch.decline()
    }

    private func pressReset() {
        guard running, !naming, !resetting, !askingReset, !preparing, let window else { return }
        askingReset = true
        refreshStartButton()
        let alert = NSAlert()
        alert.messageText = "ここまでの録音をリセットしますか"
        alert.informativeText = "保存すると文字と音声を残します。保存しないと消します。どちらも録音は止まり、画面は空になります。"
        alert.addButton(withTitle: "保存してリセット")
        alert.addButton(withTitle: "保存せずリセット")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons[2].keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn, .alertSecondButtonReturn:
                self.resetting = true
                self.askingReset = false
                self.refreshStartButton()
                let save = response == .alertFirstButtonReturn
                Task { @MainActor in
                    await self.performReset(save: save)
                }
            default:
                self.askingReset = false
                self.refreshStartButton()
            }
        }
    }

    private func performReset(save: Bool) async {
        resetting = true
        refreshStartButton()
        let did = await engine.reset(save: save)
        if did {
            displayGate.bump()
            running = false
            seal.active = false
            clearTranscript()
            if save {
                setStatus("ここまでを保存しました")
                let kept = sessionPath.map { URL(fileURLWithPath: $0) }
                recordings?.reload(selecting: kept)
            } else {
                sessionPath = nil
                pathLabel.stringValue = ""
                refreshSideButton()
                recordings?.reload(selecting: nil)
                setStatus("保存せずにリセットしました")
            }
        }
        resetting = false
        refreshStartButton()
    }

    private func titlePrompt() -> TitlePrompt {
        TitlePrompt(
            appActive: NSApp.isActive,
            recording: running,
            preparing: preparing,
            resetting: resetting,
            askingReset: askingReset
        )
    }

    private func noteDeferredTitle() {
        guard !running, !preparing else { return }
        setStatus(deferredTitleStatus)
    }

    private func presentPendingTitles() async {
        guard !presentingTitle else { return }
        guard titlePrompt().asksNow, window != nil else {
            closeAfterTitle = false
            return
        }
        guard !titleQueue.paths.isEmpty else { return }
        presentingTitle = true
        naming = true
        refreshStartButton()
        defer {
            presentingTitle = false
            naming = false
            refreshStartButton()
            if closeAfterTitle, titleQueue.paths.isEmpty {
                closeAfterTitle = false
                closingAfterStop = true
                window?.close()
            }
        }
        window?.makeKeyAndOrderFront(nil)
        while window != nil, let path = titleQueue.next(when: titlePrompt()) {
            await resolveTitle(for: URL(fileURLWithPath: path))
        }
        if !running, !preparing, statusLabel.stringValue == deferredTitleStatus {
            setStatus("保存しました")
        }
    }

    private func resolveTitle(for directory: URL) async {
        guard case .name(let entered) = await askTitle(existing: SessionCatalog.title(in: directory)) else { return }
        do {
            let renamed = try SessionCatalog.apply(title: entered, to: directory)
            if samePath(sessionPath, directory.path) {
                sessionPath = renamed.path
                pathLabel.stringValue = renamed.path
                refreshSideButton()
            }
            recordings?.reload(selecting: renamed)
        } catch {
            setStatus("名前を付けられませんでした")
        }
    }

    private func askTitle(existing: String) async -> TitleChoice? {
        let alert = NSAlert()
        alert.messageText = "この録音の名前"
        alert.informativeText = "保存してあります。閉じても残ります。名前は空欄でも、あとから付けられます。"
        alert.addButton(withTitle: "付ける")
        alert.addButton(withTitle: "閉じる")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = existing
        field.placeholderString = "企画定例"
        field.font = Face.sans(14)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard let window else { return nil }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn {
                    continuation.resume(returning: .name(field.stringValue))
                } else {
                    continuation.resume(returning: .close)
                }
            }
        }
    }

    private func showRecordings() {
        if recordings == nil {
            let controller = RecordingsController()
            controller.onRename = { [weak self] oldPath, newPath in
                guard let self, self.samePath(self.sessionPath, oldPath) else { return }
                self.sessionPath = newPath
                self.pathLabel.stringValue = newPath
                self.refreshSideButton()
            }
            controller.isActive = { [weak self] path in
                guard let self else { return false }
                return self.running && self.samePath(self.sessionPath, path)
            }
            recordings = controller
        }
        recordings?.show()
    }

    @objc private func showRecordingsMenu(_ sender: Any?) {
        showRecordings()
    }

    @objc private func showMinutesMenu(_ sender: Any?) {
        showRecordings()
        recordings?.openMinutes()
    }

    private func showFrequentWords() {
        if frequentWords == nil {
            frequentWords = FrequentWordsController(store: words)
        }
        frequentWords?.show()
    }

    @objc private func showFrequentWordsMenu(_ sender: Any?) {
        showFrequentWords()
    }

    private func showSaveLocation() {
        if saveLocation == nil {
            let controller = SaveLocationController()
            controller.onChange = { [weak self] in
                self?.recordings?.reload(selecting: nil)
            }
            saveLocation = controller
        }
        saveLocation?.show()
    }

    @objc private func showSaveLocationMenu(_ sender: Any?) {
        showSaveLocation()
    }

    private func samePath(_ stored: String?, _ other: String) -> Bool {
        guard let stored else { return false }
        return URL(fileURLWithPath: stored).standardizedFileURL.path == URL(fileURLWithPath: other).standardizedFileURL.path
    }

    private func pressSide() {
        if let permissionTarget {
            let key = permissionTarget == .microphone ? "Privacy_Microphone" : "Privacy_ScreenCapture"
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(key)") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        guard let sessionPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: sessionPath))
    }

    private func setVolatile(_ speaker: Speaker, _ text: String) {
        let field = speaker == .system ? opponentLine : selfLine
        let spoken = text.isEmpty ? Ink.faint : (speaker == .microphone ? Ink.ink : Ink.other)
        let body = text.isEmpty ? "…" : text
        let line = NSMutableAttributedString(string: "\(speaker.label)　", attributes: [
            .font: Face.sans(13),
            .foregroundColor: spoken
        ])
        line.append(NSAttributedString(string: body, attributes: [
            .font: Face.mincho(16),
            .foregroundColor: spoken
        ]))
        field.attributedStringValue = line
    }

    private func apply(_ piece: DisplayGate.Piece) {
        switch piece {
        case .line(let line):
            appendLine(line)
        case .system(let text):
            setVolatile(.system, text)
        case .microphone(let text):
            setVolatile(.microphone, text)
        case .notice(let text):
            appendNotice(text)
        }
    }

    private func clearTranscript() {
        textView.string = ""
        setVolatile(.system, "")
        setVolatile(.microphone, "")
        updateLatestButton()
    }

    private func appendLine(_ line: String) {
        let parsed = TranscriptLine(line) ?? TranscriptLine(time: "", label: "", text: line)
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 8
        paragraph.lineBreakMode = .byWordWrapping
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: parsed.time + "  ", attributes: [
            .font: Face.sans(12),
            .foregroundColor: Ink.faint,
            .paragraphStyle: paragraph
        ]))
        result.append(NSAttributedString(string: parsed.label + "  ", attributes: [
            .font: Face.sans(13),
            .foregroundColor: parsed.label == "自分" ? Ink.ink : Ink.other,
            .paragraphStyle: paragraph
        ]))
        result.append(NSAttributedString(string: parsed.text + "\n", attributes: [
            .font: Face.mincho(17),
            .foregroundColor: Ink.ink,
            .paragraphStyle: paragraph
        ]))
        prepend(result)
    }

    private func appendNotice(_ text: String) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 10
        paragraph.alignment = .center
        prepend(NSAttributedString(string: text + "\n", attributes: [
            .font: Face.sans(12),
            .foregroundColor: Ink.faint,
            .paragraphStyle: paragraph
        ]))
    }

    private func prepend(_ string: NSAttributedString) {
        guard let storage = textView.textStorage else { return }
        let clip = scrollView.contentView
        let oldOrigin = clip.bounds.origin
        let atTop = storage.length == 0 || oldOrigin.y <= 8
        let oldHeight = usedTextHeight()
        storage.insert(string, at: 0)
        if let layout = textView.layoutManager, let container = textView.textContainer {
            layout.ensureLayout(for: container)
        }
        if atTop {
            clip.scroll(to: NSPoint(x: oldOrigin.x, y: 0))
        } else {
            let delta = usedTextHeight() - oldHeight
            clip.scroll(to: NSPoint(x: oldOrigin.x, y: oldOrigin.y + delta))
        }
        scrollView.reflectScrolledClipView(clip)
        updateLatestButton()
    }

    private func scrollToLatest() {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
        scrollView.reflectScrolledClipView(clip)
        latestButton.isHidden = true
    }

    @objc private func clipViewBoundsChanged(_ notification: Notification) {
        updateLatestButton()
    }

    private func updateLatestButton() {
        let atTop = textView.string.isEmpty || scrollView.contentView.bounds.origin.y <= 8
        latestButton.isHidden = atTop
    }

    private func usedTextHeight() -> CGFloat {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return 0 }
        return layout.usedRect(for: container).height
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "記録音"
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.paper
        window.minSize = NSSize(width: 640, height: 480)
        window.center()

        guard let content = window.contentView else { return window }
        content.wantsLayer = true
        content.layer?.backgroundColor = Ink.paper.cgColor

        let title = NSTextField(labelWithString: "記録音")
        title.font = Face.mincho(28)
        title.textColor = Ink.ink
        styleField(title)

        styleField(statusLabel, maxLines: 2)
        statusLabel.font = Face.sans(13)
        statusLabel.textColor = Ink.ink

        styleField(opponentLine, maxLines: 3)
        styleField(selfLine, maxLines: 3)

        let hint = NSTextField(labelWithString: "ヘッドホンを付けて使ってください。スピーカーだと、相手の声が「自分」にも入ります。")
        styleField(hint, maxLines: 2)
        hint.font = Face.sans(12)
        hint.textColor = Ink.faint
        hint.preferredMaxLayoutWidth = 480

        let captionHint = NSTextField(labelWithString: "Meet の字幕、または Teams のライブキャプションをオンにすると、停止後に相手の名前が付きます。")
        styleField(captionHint, maxLines: 2)
        captionHint.font = Face.sans(12)
        captionHint.textColor = Ink.faint
        captionHint.preferredMaxLayoutWidth = 584

        styleField(pathLabel)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.font = Face.sans(11)
        pathLabel.textColor = Ink.faint
        pathLabel.isSelectable = true

        startButton.title = "開始"
        startButton.toolTip = "⌘⇧R"
        sideButton.title = "フォルダ"
        sideButton.isEnabled = false
        recordsButton.title = "記録"
        recordsButton.filled = false
        recordsButton.toolTip = "これまでの記録"
        resetButton.title = "リセット"
        resetButton.filled = false
        resetButton.isEnabled = false
        resetButton.toolTip = "途中までの録音を空にする"
        startButton.onPress = { [weak self] in self?.pressStart() }
        sideButton.onPress = { [weak self] in self?.pressSide() }
        recordsButton.onPress = { [weak self] in self?.showRecordings() }
        resetButton.onPress = { [weak self] in self?.pressReset() }
        latestButton.title = "最新へ"
        latestButton.filled = false
        latestButton.isHidden = true
        latestButton.toolTip = "一番新しい行へ戻る"
        latestButton.onPress = { [weak self] in self?.scrollToLatest() }

        let sheet = NSView()
        sheet.wantsLayer = true
        sheet.layer?.backgroundColor = Ink.sheet.cgColor
        let margin = MarginLine()

        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as? NSTextView ?? NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = Ink.sheet
        textView.textContainerInset = NSSize(width: 18, height: 14)
        textView.font = Face.mincho(17)
        textView.textColor = Ink.ink
        textView.selectedTextAttributes = [
            .backgroundColor: Ink.ink.withAlphaComponent(0.16),
            .foregroundColor: Ink.ink
        ]
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        stayWithinWindow(textView)
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Ink.sheet
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        stayWithinWindow(scrollView)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        let views = [title, seal, statusLabel, resetButton, recordsButton, sideButton, startButton, sheet, margin, opponentLine, selfLine, scrollView, latestButton, hint, captionHint, pathLabel]
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            if view === margin || view === opponentLine || view === selfLine || view === scrollView || view === latestButton {
                sheet.addSubview(view)
            } else if view !== sheet {
                content.addSubview(view)
            }
        }
        content.addSubview(sheet)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 36),

            seal.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 10),
            seal.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            seal.widthAnchor.constraint(equalToConstant: 12),
            seal.heightAnchor.constraint(equalToConstant: 12),

            startButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            startButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            startButton.widthAnchor.constraint(equalToConstant: 92),
            startButton.heightAnchor.constraint(equalToConstant: 34),

            sideButton.trailingAnchor.constraint(equalTo: startButton.leadingAnchor, constant: -8),
            sideButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            sideButton.widthAnchor.constraint(equalToConstant: 92),
            sideButton.heightAnchor.constraint(equalToConstant: 34),

            recordsButton.trailingAnchor.constraint(equalTo: sideButton.leadingAnchor, constant: -8),
            recordsButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            recordsButton.widthAnchor.constraint(equalToConstant: 72),
            recordsButton.heightAnchor.constraint(equalToConstant: 34),

            resetButton.trailingAnchor.constraint(equalTo: recordsButton.leadingAnchor, constant: -8),
            resetButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            resetButton.widthAnchor.constraint(equalToConstant: 96),
            resetButton.heightAnchor.constraint(equalToConstant: 34),

            statusLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            statusLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            statusLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),

            sheet.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            sheet.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            sheet.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 14),
            sheet.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -14),

            margin.leadingAnchor.constraint(equalTo: sheet.leadingAnchor, constant: 16),
            margin.topAnchor.constraint(equalTo: sheet.topAnchor, constant: 10),
            margin.bottomAnchor.constraint(equalTo: sheet.bottomAnchor, constant: -10),
            margin.widthAnchor.constraint(equalToConstant: 8),

            opponentLine.leadingAnchor.constraint(equalTo: margin.trailingAnchor, constant: 12),
            opponentLine.trailingAnchor.constraint(equalTo: sheet.trailingAnchor, constant: -16),
            opponentLine.topAnchor.constraint(equalTo: sheet.topAnchor, constant: 12),

            selfLine.leadingAnchor.constraint(equalTo: opponentLine.leadingAnchor),
            selfLine.trailingAnchor.constraint(equalTo: opponentLine.trailingAnchor),
            selfLine.topAnchor.constraint(equalTo: opponentLine.bottomAnchor, constant: 4),

            scrollView.leadingAnchor.constraint(equalTo: margin.trailingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: sheet.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: selfLine.bottomAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: sheet.bottomAnchor),

            latestButton.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -16),
            latestButton.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -12),
            latestButton.widthAnchor.constraint(equalToConstant: 72),
            latestButton.heightAnchor.constraint(equalToConstant: 26),

            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            hint.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            hint.bottomAnchor.constraint(equalTo: captionHint.topAnchor, constant: -4),

            captionHint.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            captionHint.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            captionHint.bottomAnchor.constraint(equalTo: pathLabel.topAnchor, constant: -4),

            pathLabel.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            pathLabel.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            pathLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            pathLabel.heightAnchor.constraint(equalToConstant: 16)
        ])
        setVolatile(.system, "")
        setVolatile(.microphone, "")
        return window
    }

    private func styleField(_ field: NSTextField, maxLines: Int = 1) {
        field.isBezeled = false
        field.drawsBackground = false
        field.isEditable = false
        field.backgroundColor = .clear
        field.maximumNumberOfLines = maxLines
        field.lineBreakMode = maxLines > 1 ? .byWordWrapping : .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        if maxLines > 1 {
            field.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        }
        stayWithinWindow(field)
    }

    private func stayWithinWindow(_ view: NSView) {
        let priority = NSLayoutConstraint.Priority.defaultLow
        view.setContentCompressionResistancePriority(priority, for: .horizontal)
        view.setContentHuggingPriority(priority, for: .horizontal)
    }
}

private enum TitleChoice {
    case name(String)
    case close
}

@MainActor
final class RecordingsController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var onRename: (String, String) -> Void = { _, _ in }
    var isActive: (String) -> Bool = { _ in false }

    private var window: NSWindow?
    private var table = NSTableView()
    private var records: [Recording] = []
    private var minutes: MinutesController?
    private let nameField = NSTextField(string: "")
    private let message = NSTextField(labelWithString: "")
    private let applyButton = StampButton()
    private let minutesButton = StampButton()
    private let openButton = StampButton()

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        reload(selecting: nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func reload(selecting directory: URL?) {
        let kept = directory ?? selectedDirectory()
        records = SessionCatalog.recordings()
        table.reloadData()
        if let kept, let row = records.firstIndex(where: { SessionsRoot.same($0.directory, kept) }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        syncEditor()
    }

    func noteActivityChanged() {
        syncEditor()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        records.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, records.indices.contains(row) else { return nil }
        let record = records[row]
        let cell = reuseCell(tableView, column: tableColumn)
        let value: String
        let color: NSColor
        switch tableColumn.identifier.rawValue {
        case "when":
            value = record.when
            color = Ink.faint
        case "title":
            value = record.title.isEmpty ? "名前なし" : record.title
            color = record.title.isEmpty ? Ink.faint : Ink.ink
        default:
            value = record.excerpt.isEmpty ? "—" : record.excerpt
            color = record.excerpt.isEmpty ? Ink.faint : Ink.other
        }
        cell.textField?.stringValue = value
        cell.textField?.textColor = color
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        syncEditor()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "これまでの記録"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.paper
        window.minSize = NSSize(width: 560, height: 320)
        window.isReleasedWhenClosed = false

        guard let content = window.contentView else { return window }
        content.wantsLayer = true
        content.layer?.backgroundColor = Ink.paper.cgColor

        table = NSTableView()
        table.headerView = NSTableHeaderView()
        table.backgroundColor = Ink.sheet
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 8, height: 6)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelected(_:))
        table.addTableColumn(column("when", "日時", 156))
        table.addTableColumn(column("title", "名前", 160))
        let excerpt = column("excerpt", "最初の相手", 280)
        excerpt.resizingMask = .autoresizingMask
        table.addTableColumn(excerpt)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Ink.sheet
        scroll.borderType = .noBorder

        nameField.font = Face.sans(13)
        nameField.textColor = Ink.ink
        nameField.placeholderString = "この録音の名前"
        nameField.focusRingType = .none
        nameField.target = self
        nameField.action = #selector(applyName(_:))

        message.font = Face.sans(12)
        message.textColor = Ink.faint
        message.lineBreakMode = .byTruncatingTail

        applyButton.title = "付ける"
        applyButton.onPress = { [weak self] in self?.applyName(nil) }
        minutesButton.title = "議事録"
        minutesButton.filled = false
        minutesButton.toolTip = "選んだ記録から議事録を作る"
        minutesButton.onPress = { [weak self] in self?.openMinutes() }
        openButton.title = "フォルダ"
        openButton.filled = false
        openButton.onPress = { [weak self] in self?.openSelected(nil) }

        let views = [scroll, nameField, message, applyButton, minutesButton, openButton]
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            scroll.bottomAnchor.constraint(equalTo: nameField.topAnchor, constant: -16),

            nameField.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            nameField.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -8),
            nameField.heightAnchor.constraint(equalToConstant: 26),

            applyButton.leadingAnchor.constraint(equalTo: nameField.trailingAnchor, constant: 8),
            applyButton.centerYAnchor.constraint(equalTo: nameField.centerYAnchor),
            applyButton.widthAnchor.constraint(equalToConstant: 72),
            applyButton.heightAnchor.constraint(equalToConstant: 28),

            minutesButton.leadingAnchor.constraint(equalTo: applyButton.trailingAnchor, constant: 8),
            minutesButton.centerYAnchor.constraint(equalTo: nameField.centerYAnchor),
            minutesButton.widthAnchor.constraint(equalToConstant: 84),
            minutesButton.heightAnchor.constraint(equalToConstant: 28),

            openButton.leadingAnchor.constraint(equalTo: minutesButton.trailingAnchor, constant: 8),
            openButton.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            openButton.centerYAnchor.constraint(equalTo: nameField.centerYAnchor),
            openButton.widthAnchor.constraint(equalToConstant: 92),
            openButton.heightAnchor.constraint(equalToConstant: 28),

            message.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            message.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            message.heightAnchor.constraint(equalToConstant: 16)
        ])
        return window
    }

    private func column(_ identifier: String, _ title: String, _ width: CGFloat) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.title = title
        column.width = width
        column.minWidth = 80
        return column
    }

    private func reuseCell(_ tableView: NSTableView, column: NSTableColumn) -> NSTableCellView {
        if let cell = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView {
            return cell
        }
        let cell = NSTableCellView()
        cell.identifier = column.identifier
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.font = Face.sans(13)
        text.lineBreakMode = .byTruncatingTail
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func selectedDirectory() -> URL? {
        let row = table.selectedRow
        guard records.indices.contains(row) else { return nil }
        return records[row].directory
    }

    private func syncEditor() {
        let row = table.selectedRow
        guard records.indices.contains(row) else {
            nameField.stringValue = ""
            nameField.isEnabled = false
            applyButton.isEnabled = false
            minutesButton.isEnabled = false
            openButton.isEnabled = false
            message.stringValue = records.isEmpty ? "まだ記録はありません" : "記録を選んでください"
            return
        }
        let record = records[row]
        let active = isActive(record.directory.path)
        nameField.stringValue = record.title
        nameField.isEnabled = !active
        applyButton.isEnabled = !active
        minutesButton.isEnabled = true
        openButton.isEnabled = true
        message.stringValue = active ? "録音中です。停止したときに名前を付けられます" : ""
    }

    @objc private func applyName(_ sender: Any?) {
        let row = table.selectedRow
        guard records.indices.contains(row) else { return }
        let record = records[row]
        if isActive(record.directory.path) {
            message.stringValue = "録音中です。停止したときに名前を付けられます"
            return
        }
        do {
            let renamed = try SessionCatalog.apply(title: nameField.stringValue, to: record.directory)
            onRename(record.directory.path, renamed.path)
            reload(selecting: renamed)
        } catch {
            message.stringValue = "名前を付けられませんでした"
        }
    }

    @objc private func openSelected(_ sender: Any?) {
        let row = table.selectedRow
        guard records.indices.contains(row) else { return }
        NSWorkspace.shared.open(records[row].directory)
    }

    func openMinutes() {
        guard let directory = selectedDirectory() else {
            message.stringValue = "記録を選んでください"
            return
        }
        if minutes == nil {
            minutes = MinutesController()
        }
        minutes?.show(directory: directory)
    }
}

final class FrequentWordsController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let store: FrequentWordsStore
    private var rows: [FrequentWord] = []
    private var unreadable = false
    private var failedSave = false
    private var window: NSWindow?
    private var table = NSTableView()
    private let message = NSTextField(labelWithString: "")
    private let addButton = StampButton()
    private let deleteButton = StampButton()

    init(store: FrequentWordsStore) {
        self.store = store
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        reloadFromStore()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, rows.indices.contains(row) else { return nil }
        let field = reuseField(tableView, column: tableColumn)
        field.tag = row
        field.isEditable = !unreadable
        switch tableColumn.identifier.rawValue {
        case "word":
            field.stringValue = rows[row].word
            field.placeholderString = "Notion"
        default:
            field.stringValue = FrequentWords.formatSimilars(rows[row].similars)
            field.placeholderString = "ノーション、ノーシオン"
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshChrome()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, rows.indices.contains(field.tag) else { return }
        table.selectRowIndexes(IndexSet(integer: field.tag), byExtendingSelection: false)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, rows.indices.contains(field.tag) else { return }
        let row = field.tag
        if field.identifier?.rawValue == "word" {
            rows[row].word = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            field.stringValue = rows[row].word
        } else {
            rows[row].similars = FrequentWords.parseSimilars(field.stringValue)
            field.stringValue = FrequentWords.formatSimilars(rows[row].similars)
        }
        persist()
    }

    private func reloadFromStore() {
        let current = store.current()
        rows = current.words
        unreadable = current.unreadable
        failedSave = false
        table.reloadData()
        refreshChrome()
    }

    private func persist() {
        guard !unreadable else { return }
        let stored = FrequentWords.storedForm(rows)
        failedSave = !store.update(stored)
        refreshChrome()
    }

    private func refreshChrome() {
        addButton.isEnabled = !unreadable
        deleteButton.isEnabled = !unreadable && table.selectedRow >= 0
        if unreadable {
            message.stringValue = "設定ファイルを読めないため、変換していません。ファイルはそのままにしています"
        } else if failedSave {
            message.stringValue = "保存できませんでした。変換は直前の内容のままです"
        } else {
            message.stringValue = "確定した文だけを変えます。誤って出る表記は、読点・カンマ・改行で区切ります"
        }
    }

    @objc private func addRow() {
        guard !unreadable else { return }
        endEditing()
        rows.append(FrequentWord(word: "", similars: []))
        let row = rows.count - 1
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
        refreshChrome()
        table.editColumn(0, row: row, with: nil, select: true)
    }

    @objc private func deleteRow() {
        let row = table.selectedRow
        endEditing()
        guard !unreadable, rows.indices.contains(row) else { return }
        rows.remove(at: row)
        table.reloadData()
        persist()
    }

    private func endEditing() {
        window?.makeFirstResponder(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "頻出ワード"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.paper
        window.minSize = NSSize(width: 520, height: 280)
        window.isReleasedWhenClosed = false

        guard let content = window.contentView else { return window }
        content.wantsLayer = true
        content.layer?.backgroundColor = Ink.paper.cgColor

        table.headerView = NSTableHeaderView()
        table.backgroundColor = Ink.sheet
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.rowHeight = 30
        table.intercellSpacing = NSSize(width: 8, height: 6)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.addTableColumn(column("word", "言葉", 180))
        let similars = column("similars", "誤って出る表記", 280)
        similars.resizingMask = .autoresizingMask
        table.addTableColumn(similars)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Ink.sheet
        scroll.borderType = .noBorder

        message.font = Face.sans(12)
        message.textColor = Ink.faint
        message.maximumNumberOfLines = 2
        message.lineBreakMode = .byWordWrapping
        message.cell?.wraps = true

        addButton.title = "追加"
        addButton.onPress = { [weak self] in self?.addRow() }
        deleteButton.title = "削除"
        deleteButton.filled = false
        deleteButton.onPress = { [weak self] in self?.deleteRow() }

        let views = [scroll, addButton, deleteButton, message]
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            scroll.bottomAnchor.constraint(equalTo: addButton.topAnchor, constant: -16),

            addButton.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            addButton.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -8),
            addButton.widthAnchor.constraint(equalToConstant: 72),
            addButton.heightAnchor.constraint(equalToConstant: 28),

            deleteButton.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 8),
            deleteButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            deleteButton.widthAnchor.constraint(equalToConstant: 72),
            deleteButton.heightAnchor.constraint(equalToConstant: 28),

            message.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            message.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            message.heightAnchor.constraint(equalToConstant: 36)
        ])
        return window
    }

    private func column(_ identifier: String, _ title: String, _ width: CGFloat) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.title = title
        column.width = width
        column.minWidth = 80
        return column
    }

    private func reuseField(_ tableView: NSTableView, column: NSTableColumn) -> NSTextField {
        if let field = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTextField {
            return field
        }
        let field = NSTextField(string: "")
        field.identifier = column.identifier
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Face.sans(13)
        field.textColor = Ink.ink
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
        field.cell?.sendsActionOnEndEditing = true
        return field
    }
}

@MainActor
final class SaveLocationController {
    var onChange: () -> Void = {}

    private var window: NSWindow?
    private var support: URL?
    private var snapshot = SessionsRoot.Snapshot(path: "", standard: true, unreadable: false)
    private let pathField = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    private let changeButton = StampButton()
    private let resetButton = StampButton()

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        reload()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func reload() {
        do {
            let support = try SessionsRoot.supportDirectory(create: true)
            self.support = support
            snapshot = SessionsRoot.snapshot(in: support)
        } catch {
            support = nil
            snapshot = SessionsRoot.Snapshot(path: "", standard: true, unreadable: false)
            pathField.stringValue = ""
            pathField.toolTip = nil
            message.stringValue = "保存先の設定を置けません"
            changeButton.isEnabled = false
            resetButton.isEnabled = false
            return
        }
        showSnapshot()
    }

    private func showSnapshot() {
        pathField.stringValue = snapshot.path
        pathField.toolTip = snapshot.path
        changeButton.isEnabled = support != nil
        resetButton.isEnabled = support != nil && !snapshot.standard
        if snapshot.unreadable {
            message.stringValue = "保存先の設定を読めないため、録音を始めていません。ファイルはそのままにしています"
        } else {
            message.stringValue = "新しい録音はこのフォルダに入ります。録音中のファイルはそのままです。これまでの記録には、標準のフォルダも出ます"
        }
    }

    private func chooseFolder() {
        guard let support, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "選ぶ"
        panel.message = "このフォルダの中に、録音ごとのフォルダを作ります"
        if !snapshot.unreadable {
            let current = URL(fileURLWithPath: snapshot.path, isDirectory: true)
            if FileManager.default.fileExists(atPath: current.path) {
                panel.directoryURL = current
            }
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor in
                guard response == .OK, let url = panel.url, let self else { return }
                self.adopt(url, in: support)
            }
        }
    }

    private func adopt(_ folder: URL, in support: URL) {
        do {
            try SessionsRoot.use(folder, in: support)
            snapshot = SessionsRoot.snapshot(in: support)
            showSnapshot()
            onChange()
        } catch is SessionsRootError {
            message.stringValue = "そのフォルダを作れないため、保存先は変えていません"
        } catch {
            message.stringValue = "保存先を変えられませんでした"
        }
    }

    private func reset() {
        guard let support else { return }
        do {
            try SessionsRoot.clear(in: support)
            snapshot = SessionsRoot.snapshot(in: support)
            showSnapshot()
            onChange()
        } catch {
            message.stringValue = "保存先を標準に戻せませんでした"
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 168),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "保存先"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.paper
        window.isReleasedWhenClosed = false

        guard let content = window.contentView else { return window }
        content.wantsLayer = true
        content.layer?.backgroundColor = Ink.paper.cgColor

        let pathBox = NSView()
        pathBox.wantsLayer = true
        pathBox.layer?.backgroundColor = Ink.sheet.cgColor

        pathField.font = Face.sans(13)
        pathField.textColor = Ink.ink
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.isSelectable = true
        pathField.maximumNumberOfLines = 1
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        message.font = Face.sans(12)
        message.textColor = Ink.faint
        message.maximumNumberOfLines = 2
        message.lineBreakMode = .byWordWrapping
        message.cell?.wraps = true
        message.preferredMaxLayoutWidth = 520
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        changeButton.title = "変更"
        changeButton.onPress = { [weak self] in self?.chooseFolder() }
        resetButton.title = "標準に戻す"
        resetButton.filled = false
        resetButton.onPress = { [weak self] in self?.reset() }

        let views = [pathBox, pathField, message, changeButton, resetButton]
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            if view !== pathField {
                content.addSubview(view)
            }
        }
        pathBox.addSubview(pathField)
        NSLayoutConstraint.activate([
            pathBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            pathBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            pathBox.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            pathBox.heightAnchor.constraint(equalToConstant: 40),

            pathField.leadingAnchor.constraint(equalTo: pathBox.leadingAnchor, constant: 12),
            pathField.trailingAnchor.constraint(equalTo: pathBox.trailingAnchor, constant: -12),
            pathField.centerYAnchor.constraint(equalTo: pathBox.centerYAnchor),

            message.leadingAnchor.constraint(equalTo: pathBox.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: pathBox.trailingAnchor),
            message.topAnchor.constraint(equalTo: pathBox.bottomAnchor, constant: 12),
            message.heightAnchor.constraint(equalToConstant: 40),

            changeButton.leadingAnchor.constraint(equalTo: pathBox.leadingAnchor),
            changeButton.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 12),
            changeButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            changeButton.widthAnchor.constraint(equalToConstant: 72),
            changeButton.heightAnchor.constraint(equalToConstant: 28),

            resetButton.leadingAnchor.constraint(equalTo: changeButton.trailingAnchor, constant: 8),
            resetButton.centerYAnchor.constraint(equalTo: changeButton.centerYAnchor),
            resetButton.widthAnchor.constraint(equalToConstant: 112),
            resetButton.heightAnchor.constraint(equalToConstant: 28)
        ])
        return window
    }
}

enum Ink {
    static let paper = NSColor(calibratedRed: 0.102, green: 0.102, blue: 0.110, alpha: 1)
    static let sheet = NSColor(calibratedRed: 0.165, green: 0.165, blue: 0.176, alpha: 1)
    static let lift = NSColor(calibratedRed: 0.280, green: 0.280, blue: 0.300, alpha: 1)
    static let ink = NSColor(calibratedRed: 0.910, green: 0.905, blue: 0.890, alpha: 1)
    static let other = NSColor(calibratedRed: 0.730, green: 0.750, blue: 0.780, alpha: 1)
    static let faint = NSColor(calibratedRed: 0.620, green: 0.615, blue: 0.590, alpha: 1)
    static let seal = NSColor(calibratedRed: 0.890, green: 0.230, blue: 0.200, alpha: 1)
}

enum Face {
    static func mincho(_ size: CGFloat) -> NSFont {
        NSFont(name: "HiraginoMincho-ProN-W3", size: size)
            ?? NSFont(name: "Hiragino Mincho ProN W3", size: size)
            ?? NSFont.systemFont(ofSize: size)
    }

    static func sans(_ size: CGFloat) -> NSFont {
        NSFont(name: "HiraginoSans-W3", size: size)
            ?? NSFont(name: "Hiragino Sans W3", size: size)
            ?? NSFont.systemFont(ofSize: size)
    }
}

final class FittingTextField: NSTextField {
    override func layout() {
        super.layout()
        let width = bounds.width
        guard width > 1, abs(preferredMaxLayoutWidth - width) > 0.5 else { return }
        preferredMaxLayoutWidth = width
        invalidateIntrinsicContentSize()
    }
}

final class StampButton: NSView {
    var title = "" { didSet { needsDisplay = true } }
    var isEnabled = true { didSet { needsDisplay = true } }
    var filled = true { didSet { needsDisplay = true } }
    var onPress: () -> Void = {}
    private var pressed = false

    override var intrinsicContentSize: NSSize {
        filled ? NSSize(width: 92, height: 34) : NSSize(width: 72, height: 26)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let fire = pressed && bounds.contains(point) && isEnabled
        pressed = false
        needsDisplay = true
        if fire { onPress() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = pressed ? bounds.offsetBy(dx: 1, dy: -1) : bounds
        let fill = filled ? (isEnabled ? Ink.ink : Ink.lift) : Ink.lift
        let foreground = isEnabled ? (filled ? Ink.paper : Ink.ink) : Ink.faint
        fill.setFill()
        rect.fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let text = NSAttributedString(string: title, attributes: [
            .font: Face.sans(filled ? 13 : 12),
            .foregroundColor: foreground,
            .paragraphStyle: paragraph
        ])
        let size = text.size()
        text.draw(in: NSRect(x: rect.minX, y: rect.midY - size.height / 2, width: rect.width, height: size.height))
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress()
        return true
    }
}

enum MenuBarMark {
    static let idle = image(template: true) { rect in
        let path = NSBezierPath(ovalIn: rect.insetBy(dx: 3.3, dy: 3.3))
        path.lineWidth = 1.6
        NSColor.black.setStroke()
        path.stroke()
    }

    static let recording = image(template: false) { rect in
        Ink.seal.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 2.5, dy: 2.5)).fill()
    }

    private static func image(template: Bool, _ draw: @escaping (NSRect) -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            draw(rect)
            return true
        }
        image.isTemplate = template
        return image
    }
}

final class SealDot: NSView {
    var active = false {
        didSet {
            if active {
                start()
            } else {
                timer?.invalidate()
                timer = nil
                bright = true
                needsDisplay = true
            }
        }
    }

    private var timer: Timer?
    private var bright = true

    override func draw(_ dirtyRect: NSRect) {
        let color = active ? Ink.seal.withAlphaComponent(bright ? 1 : 0.35) : Ink.faint.withAlphaComponent(0.35)
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
    }

    private func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bright.toggle()
                self.needsDisplay = true
            }
        }
    }
}

final class RecordingHotKey {
    var onPress: (@MainActor () -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func install() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<RecordingHotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    hotKey.onPress?()
                }
            }
            return noErr
        }, 1, &spec, pointer, &handler)
        let signature = OSType(UInt32(0x4C) << 24 | UInt32(0x54) << 16 | UInt32(0x53) << 8 | UInt32(0x52))
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            UInt32(cmdKey | shiftKey),
            EventHotKeyID(signature: signature, id: 1),
            GetApplicationEventTarget(),
            0,
            &hotKey
        )
        if status != noErr {
            fputs("ショートカットを登録できませんでした: \(status)\n", stderr)
        }
    }
}

final class MarginLine: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Ink.lift.setStroke()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: bounds.midX, y: 0))
        path.line(to: NSPoint(x: bounds.midX, y: bounds.height))
        path.lineWidth = 1.5
        path.stroke()
    }
}
