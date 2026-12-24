import AVFoundation
import Foundation

/// Silent-audio keepalive for Muse relay runs.
///
/// Relay decisions take ~20-70s while MuseDive is backgrounded (the user
/// switched to the target app). Without an active audio session iOS suspends
/// the app after the short background-task lease, killing the in-flight
/// decision wait. `UIBackgroundModes: audio` is already declared in
/// Info.plist, so looping inaudible audio keeps the process runnable.
///
/// Must be started while foregrounded (iOS only honours background audio
/// that began before backgrounding) — `armGlide` runs in the foreground.
/// Stopped on run end, user stop, and return to foreground.
@MainActor
final class KeepAlive {
    static let shared = KeepAlive()

    private var player: AVAudioPlayer?
    private var wanted = false
    var isActive: Bool { wanted && player?.isPlaying == true }
    private var interruptionObserver: NSObjectProtocol?

    private init() {}

    func start() {
        wanted = true
        observeInterruptions()
        activateAndPlay()
    }

    func stop() {
        wanted = false
        player?.stop()
        player = nil
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        // Release the session so other apps' audio is not ducked/held.
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func activateAndPlay() {
        guard wanted else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback + .mixWithOthers: silent loop must not interrupt
            // music/podcasts the user is playing in the target app.
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            if player == nil {
                player = try AVAudioPlayer(data: Self.silentWAV())
                player?.numberOfLoops = -1
                player?.volume = 0
                player?.prepareToPlay()
            }
            player?.play()
        } catch {
            // Keepalive is best-effort: if the session cannot activate the
            // run falls back to the background-task lease, as before.
        }
    }

    private func observeInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            Task { @MainActor in
                guard let self, self.wanted else { return }
                if type == .ended {
                    // Restart regardless of .shouldResume: the loop is
                    // silent and mixed, resuming cannot surprise the user.
                    self.player = nil
                    self.activateAndPlay()
                }
            }
        }
    }

    /// 1s of 8kHz 16-bit mono silence as an in-memory WAV.
    private static func silentWAV() -> Data {
        let sampleRate: UInt32 = 8000
        let dataBytes: UInt32 = sampleRate * 2  // 16-bit mono, 1 second
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + dataBytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))          // fmt chunk size
        append(UInt16(1))           // PCM
        append(UInt16(1))           // mono
        append(sampleRate)
        append(sampleRate * 2)      // byte rate
        append(UInt16(2))           // block align
        append(UInt16(16))          // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(dataBytes)
        // Near-silent non-zero samples (amplitude 2/32768): truly silent
        // buffers can be treated as not playing and suspended.
        for _ in 0..<sampleRate { append(Int16(2)); }
        _ = dataBytes
        return data
    }
}
