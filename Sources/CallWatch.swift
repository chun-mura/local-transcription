import Foundation

enum CallKind: Equatable {
    case teams
    case meet
}

enum CallWatchEffect: Equatable {
    case showPrompt(CallKind)
    case dismissPrompt
    case showStopPrompt(CallKind)
}

enum CallApps {
    static func isTeams(_ bundleID: String) -> Bool {
        if bundleID.localizedCaseInsensitiveContains("notificationcenter") { return false }
        if isFamily(bundleID, root: "com.microsoft.teams2") { return isCallHelper(bundleID, root: "com.microsoft.teams2") }
        if isFamily(bundleID, root: "com.microsoft.teams") { return isCallHelper(bundleID, root: "com.microsoft.teams") }
        return false
    }

    static func isMeetBrowser(_ bundleID: String) -> Bool {
        for root in ["com.google.Chrome", "com.apple.Safari", "com.microsoft.edgemac", "company.thebrowser.Browser"] {
            if isFamily(bundleID, root: root) { return true }
        }
        return false
    }

    static func isWebKitAudio(_ bundleID: String) -> Bool {
        bundleID == "com.apple.WebKit.GPU" || bundleID == "com.apple.WebKit.WebContent"
    }

    private static func isFamily(_ bundleID: String, root: String) -> Bool {
        bundleID == root || bundleID.hasPrefix(root + ".")
    }

    private static func isCallHelper(_ bundleID: String, root: String) -> Bool {
        if bundleID == root { return true }
        let rest = bundleID.dropFirst(root.count + 1)
        return rest.contains("helper") || rest.contains("modulehost")
    }
}

enum MeetWindow {
    static func isLiveCall(title: String) -> Bool {
        if title.contains("Meet –") || title.contains("Meet -") { return true }
        return containsMeetingCode(title)
    }

    static func isLiveCall(document: String) -> Bool {
        guard let url = URL(string: document), let host = url.host?.lowercased() else { return false }
        guard host == "meet.google.com" || host.hasSuffix(".meet.google.com") else { return false }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.isEmpty || path == "landing" || path == "new" || path == "_meet" { return false }
        return containsMeetingCode(path)
    }

    private static func containsMeetingCode(_ text: String) -> Bool {
        let chars = Array(text.lowercased())
        let width = 12
        guard chars.count >= width else { return false }
        for index in 0...(chars.count - width) {
            guard boundaryBefore(chars, index),
                  letters(chars, from: index, count: 3),
                  chars[index + 3] == "-",
                  letters(chars, from: index + 4, count: 4),
                  chars[index + 8] == "-",
                  letters(chars, from: index + 9, count: 3),
                  boundaryAfter(chars, index + width) else { continue }
            return true
        }
        return false
    }

    private static func letters(_ chars: [Character], from index: Int, count: Int) -> Bool {
        for offset in 0..<count {
            guard isLetter(chars[index + offset]) else { return false }
        }
        return true
    }

    private static func boundaryBefore(_ chars: [Character], _ index: Int) -> Bool {
        if index <= 0 { return true }
        return !isCodeCharacter(chars[index - 1])
    }

    private static func boundaryAfter(_ chars: [Character], _ index: Int) -> Bool {
        if index >= chars.count { return true }
        return !isCodeCharacter(chars[index])
    }

    private static func isLetter(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return value >= 97 && value <= 122
    }

    private static func isCodeCharacter(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        let digit = value >= 48 && value <= 57
        return digit || isLetter(character)
    }
}

struct CallWatchInput: Equatable {
    var now: Date
    var teams: Bool
    var meet: Bool
    var meetMic: Bool
    var recording: Bool
}

struct CallWatch {
    static let hold: TimeInterval = 4
    static let release: TimeInterval = 30

    private enum Phase: Equatable {
        case idle
        case holding(since: Date, kind: CallKind)
        case active(kind: CallKind, offered: Bool, prompt: Bool)
        case ending(since: Date, kind: CallKind, offered: Bool, prompt: Bool)
    }

    private var phase: Phase = .idle
    private var wasRecording = false
    private var ownsRecording = false
    private var stopPrompt = false

    mutating func tick(_ input: CallWatchInput) -> [CallWatchEffect] {
        var effects: [CallWatchEffect] = []
        if stopPrompt, !input.recording {
            stopPrompt = false
            effects.append(.dismissPrompt)
        }
        switch phase {
        case .idle:
            guard let kind = liveKind(previous: nil, input: input) else { return effects }
            phase = .holding(since: input.now, kind: kind)
            wasRecording = input.recording
            ownsRecording = false
            return effects
        case .holding(let since, let kind):
            noteRecording(input.recording)
            guard let current = liveKind(previous: kind, input: input) else {
                phase = .idle
                ownsRecording = false
                return effects
            }
            guard input.now.timeIntervalSince(since) >= Self.hold else {
                phase = .holding(since: since, kind: current)
                return effects
            }
            effects.append(contentsOf: begin(kind: current, input: input))
            return effects
        case .active(let kind, let offered, var prompt):
            noteRecording(input.recording)
            guard let current = liveKind(previous: kind, input: input) else {
                phase = .ending(since: input.now, kind: kind, offered: offered, prompt: prompt)
                return effects
            }
            if prompt, input.recording {
                prompt = false
                effects.append(.dismissPrompt)
            }
            phase = .active(kind: current, offered: offered, prompt: prompt)
            return effects
        case .ending(let since, let kind, let offered, var prompt):
            noteRecording(input.recording)
            if let current = liveKind(previous: kind, input: input) {
                if prompt, input.recording {
                    prompt = false
                    effects.append(.dismissPrompt)
                }
                phase = .active(kind: current, offered: offered, prompt: prompt)
                return effects
            }
            guard input.now.timeIntervalSince(since) >= Self.release else { return effects }
            effects.append(contentsOf: finish(prompt: prompt, kind: kind, recording: input.recording))
            return effects
        }
    }

    mutating func decline() {
        stopPrompt = false
        clearPrompt()
    }

    mutating func notePromptClosed() {
        stopPrompt = false
        clearPrompt()
    }

    private mutating func noteRecording(_ recording: Bool) {
        if recording, !wasRecording {
            ownsRecording = true
        }
        wasRecording = recording
    }

    private mutating func begin(kind: CallKind, input: CallWatchInput) -> [CallWatchEffect] {
        var effects: [CallWatchEffect] = []
        if stopPrompt {
            stopPrompt = false
            effects.append(.dismissPrompt)
        }
        if input.recording {
            phase = .active(kind: kind, offered: true, prompt: false)
            return effects
        }
        phase = .active(kind: kind, offered: true, prompt: true)
        effects.append(.showPrompt(kind))
        return effects
    }

    private mutating func finish(prompt: Bool, kind: CallKind, recording: Bool) -> [CallWatchEffect] {
        let owns = ownsRecording
        phase = .idle
        ownsRecording = false
        var effects: [CallWatchEffect] = []
        if prompt { effects.append(.dismissPrompt) }
        if owns, recording {
            stopPrompt = true
            effects.append(.showStopPrompt(kind))
        }
        return effects
    }

    private mutating func clearPrompt() {
        switch phase {
        case .active(let kind, let offered, _):
            phase = .active(kind: kind, offered: offered, prompt: false)
        case .ending(let since, let kind, let offered, _):
            phase = .ending(since: since, kind: kind, offered: offered, prompt: false)
        default:
            break
        }
    }

    private func liveKind(previous: CallKind?, input: CallWatchInput) -> CallKind? {
        if let previous {
            switch previous {
            case .teams where input.teams:
                return .teams
            case .meet where input.meetMic:
                return .meet
            default:
                break
            }
        }
        if input.teams { return .teams }
        if input.meet { return .meet }
        return nil
    }
}
