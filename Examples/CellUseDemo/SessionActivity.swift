import Foundation

/// Live Activity removed (fork): the single extension slot/App ID now
/// belongs to the MuseBroadcast ReplayKit extension, so there is no
/// Dynamic Island. This stub keeps GlideLive's call sites compiling;
/// reply alerts fall back to local notifications (requestReply = false).
@MainActor final class SessionActivity {
    static func clearPreviousSessions() {}

    static func alertTitle(for kind: SessionNote.Kind, hidden: Bool) -> String {
        if hidden { return "MuseDive replied" }
        switch kind {
        case .reply: return "MuseDive"
        case .done: return "MuseDive · Done"
        case .help: return "MuseDive needs help"
        case .progress: return "MuseDive · Working"
        }
    }

    func setBackgrounded(_ value: Bool) {}
    func start() {}
    func ensureActive() {}
    func update(_ phase: SkydiveAttributes.Phase) {}
    func setIssue(_ issue: ControlIssue?) {}
    func requestReply(_ note: SessionNote, hidden: Bool = false) -> Bool { false }
    func follow(_ audio: SkydiveAudio) {}
    func performedAction() {}
    func end(issue: ControlIssue? = nil) {}
}
