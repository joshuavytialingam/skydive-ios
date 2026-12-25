import CoreGraphics
import CryptoKit
import CoreMedia
import Foundation
import ImageIO
import ReplayKit
import UniformTypeIdentifiers

/// MuseDive ReplayKit broadcast upload extension (fork addition).
///
/// Replaces the SkydiveActivity Live Activity extension, reusing its
/// bundle ID (com.raynan.celluse.activity) so the free-team App ID count
/// stays at 2 (host + one extension). Streams downscaled JPEG frames to
/// the Muse relay's POST /live/frame; the relay live page displays them
/// and browser clicks queue actions that the host app's existing
/// /observe loop executes. This extension never executes input.
///
/// Config resolution, in order: broadcast setupInfo, app-group
/// defaults (only if the signer preserved the group — AltLoad strips
/// it, which is why frames never arrived), then fixed discovery:
/// fetch the HMAC-signed current relay URL from a fixed Telegraph
/// page (build-injected URL, see RelayDiscovery.swift; kvdb bucket
/// stayed 403 pending email verification) and authenticate frames
/// with the separate frame-only key. Tunnel rotation is picked up
/// by re-fetching discovery every 5 s while unconfigured and on
/// upload failure, no reinstall needed.
///
/// Memory: broadcast extensions are jetsammed around ~50 MB. Frames are
/// scaled with a plain CGContext (no CIContext/Metal), one upload in
/// flight, only the newest pending frame kept — effective fps adapts
/// to tunnel throughput instead of queueing stale frames.
// State below is NSLock-guarded; callbacks arrive on ReplayKit and
// URLSession queues.
final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private static let groupID = "group.com.raynan.celluse"
    private static let targetWidth = 540
    private static let jpegQuality = 0.45
    private static let minFrameInterval = 0.1 // 10 fps cap

    private let lock = NSLock()
    private var relayURL: URL?
    private var token = ""
    private var uploading = false
    private var pendingJPEG: Data?
    private var lastFrameAt = 0.0
    private var lastConfigAt = 0.0
    private var task: URLSessionDataTask?
    private var diagSent: Set<String> = []

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.httpMaximumConnectionsPerHost = 1
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // setupInfo wins when present (setup-UI / programmatic start).
        if let urlText = setupInfo?["muse.relayURL"] as? String,
           let url = URL(string: urlText), url.scheme == "https" {
            lock.lock()
            relayURL = url
            token = (setupInfo?["muse.relayToken"] as? String) ?? RelayDiscovery.frameKey
            lock.unlock()
        } else {
            loadConfig()
        }
        // Never finishBroadcastWithError for missing config: keep the
        // broadcast alive and let discovery land within seconds;
        // frames are dropped until configured.
    }

    override func broadcastPaused() {
        lock.lock(); pendingJPEG = nil; lock.unlock()
    }

    override func broadcastResumed() {
        loadConfig()
    }

    override func broadcastFinished() {
        lock.lock()
        pendingJPEG = nil
        let current = task
        task = nil
        uploading = false
        lock.unlock()
        current?.cancel()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if now - lastFrameAt < Self.minFrameInterval {
            lock.unlock()
            return
        }
        lastFrameAt = now
        let configStale = now - lastConfigAt > 5
        lock.unlock()
        if configStale { loadConfig() }

        let jpeg = autoreleasepool { Self.jpegFrame(from: sampleBuffer) }
        guard let jpeg else { return }
        lock.lock()
        if uploading {
            pendingJPEG = jpeg // latest wins; drop stale frame
            lock.unlock()
            return
        }
        uploading = true
        lock.unlock()
        upload(jpeg)
    }

    private func loadConfig() {
        lock.lock()
        lastConfigAt = ProcessInfo.processInfo.systemUptime
        let already = relayURL != nil && !token.isEmpty
        lock.unlock()
        if already { return }
        // Discovery FIRST: a stale app-group URL must never shadow the
        // signed current tunnel (that loop silently killed frames).
        // App group is only a fallback when discovery is unconfigured
        // and the group container actually exists (signer preserved it).
        if !RelayDiscovery.discoveryURL.isEmpty {
            fetchDiscovery()
            return
        }
        guard FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: Self.groupID) != nil,
              let defaults = UserDefaults(suiteName: Self.groupID),
              let urlText = defaults.string(forKey: "muse.relayURL"),
              let url = URL(string: urlText), url.scheme == "https",
              let saved = defaults.string(forKey: "muse.relayToken"),
              !saved.isEmpty
        else { return }
        lock.lock(); relayURL = url; token = saved; lock.unlock()
    }

    /// GET fixed discovery URL (Telegraph getPage) — page text is
    /// signed JSON written by the relay watchdog on tunnel rotation.
    private func fetchDiscovery() {
        guard !RelayDiscovery.discoveryURL.isEmpty,
              !RelayDiscovery.frameKey.isEmpty,
              let url = URL(string: RelayDiscovery.discoveryURL)
        else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        session.dataTask(with: request) { [weak self] data, _, _ in
            guard let self, let data,
                  let payload = Self.parseDiscovery(data),
                  Self.verify(relayText: payload.relayText,
                              ts: payload.ts, sig: payload.sig),
                  let relay = URL(string: payload.relayText),
                  relay.scheme == "https"
            else { return }
            self.lock.lock()
            self.relayURL = relay
            self.token = RelayDiscovery.frameKey
            self.lock.unlock()
            self.diag("ext_config_ok")
        }.resume()
    }

    /// Telegraph: {"result":{"content":[{"children":["<signed JSON>"]}]}}
    /// Also accepts the signed JSON directly (kvdb-style) as fallback.
    private static func parseDiscovery(
        _ data: Data
    ) -> (relayText: String, ts: Int, sig: String)? {
        guard let outer = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        var payload = outer
        if outer["relayURL"] == nil,
           let result = outer["result"] as? [String: Any],
           let content = result["content"] as? [[String: Any]],
           let children = content.first?["children"] as? [Any],
           let text = children.first as? String,
           let inner = try? JSONSerialization.jsonObject(
               with: Data(text.utf8)) as? [String: Any] {
            payload = inner
        }
        guard let relayText = payload["relayURL"] as? String,
              let ts = payload["ts"] as? Int,
              let sig = payload["sig"] as? String
        else { return nil }
        return (relayText, ts, sig)
    }

    private static func verify(relayText: String, ts: Int, sig: String) -> Bool {
        // Reject stale payloads (>2 h): tunnel lives ~1 h, watchdog
        // republishes hourly, so anything older points at a dead URL.
        guard abs(Int(Date().timeIntervalSince1970) - ts) < 7200 else { return false }
        var keyBytes: [UInt8] = []
        var hex = RelayDiscovery.hmacKeyHex
        while hex.count >= 2 {
            guard let byte = UInt8(hex.prefix(2), radix: 16) else { return false }
            keyBytes.append(byte); hex = String(hex.dropFirst(2))
        }
        guard !keyBytes.isEmpty else { return false }
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data("\(relayText)|\(ts)".utf8),
            using: SymmetricKey(data: keyBytes))
        let expected = mac.map { String(format: "%02x", $0) }.joined()
        return expected == sig.lowercased()
    }

    /// One-shot diagnostic beacon (relay queue/diag.jsonl) so a
    /// silent extension failure is visible server-side.
    private func diag(_ event: String) {
        lock.lock()
        let base = relayURL, bearer = token
        let fresh = diagSent.insert(event).inserted
        lock.unlock()
        guard fresh, let base, !bearer.isEmpty else { return }
        var request = URLRequest(url: base.appendingPathComponent("diag"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["event": event, "source": "broadcast-ext"])
        session.dataTask(with: request).resume()
    }

    private func upload(_ jpeg: Data) {
        lock.lock()
        let base = relayURL
        let bearer = token
        lock.unlock()
        guard let base, !bearer.isEmpty else {
            lock.lock(); uploading = false; pendingJPEG = nil; lock.unlock()
            return
        }
        var request = URLRequest(url: base.appendingPathComponent("live/frame"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = jpeg
        let current = session.dataTask(with: request) { [weak self] _, response, error in
            if error != nil || (response as? HTTPURLResponse)?.statusCode != 200 {
                self?.diag("ext_frame_failed")
                // Stale tunnel URL: drop config, discovery refetch
                // (throttled by the 5 s config check) finds the new one.
                self?.lock.lock(); self?.relayURL = nil; self?.token = ""
                self?.lock.unlock()
            }
            if error == nil, (response as? HTTPURLResponse)?.statusCode == 200 {
                self?.diag("ext_frame_ok")
            }
            guard let self else { return }
            self.lock.lock()
            let next = self.pendingJPEG
            self.pendingJPEG = nil
            if next == nil { self.uploading = false }
            self.lock.unlock()
            if let next { self.upload(next) }
        }
        lock.lock(); task = current; lock.unlock()
        current.resume()
    }

    /// BGRA pixel buffer -> 540px-wide JPEG. Returns nil on any failure
    /// (frame dropped; the next one is ~100 ms away).
    private static func jpegFrame(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0,
              let provider = CGDataProvider(dataInfo: nil, data: base,
                                            size: bytesPerRow * height,
                                            releaseData: { _, _, _ in }),
              let source = CGImage(
                width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue:
                    CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }

        // ReplayKit reports the rotation needed to display upright.
        let orientation = (CMGetAttachment(sampleBuffer,
                                           key: RPVideoSampleOrientationKey as CFString,
                                           attachmentModeOut: nil) as? NSNumber)
            .map { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
        let rotated = orientation == .left || orientation == .right
            || orientation == .leftMirrored || orientation == .rightMirrored
        let displayWidth = rotated ? height : width
        let displayHeight = rotated ? width : height
        let scale = min(1, CGFloat(targetWidth) / CGFloat(displayWidth))
        let outWidth = max(2, Int((CGFloat(displayWidth) * scale).rounded()))
        let outHeight = max(2, Int((CGFloat(displayHeight) * scale).rounded()))

        guard let context = CGContext(
            data: nil, width: outWidth, height: outHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        // Map source image into the upright output rect per orientation.
        let w = CGFloat(outWidth), h = CGFloat(outHeight)
        switch orientation {
        case .down, .downMirrored:
            context.translateBy(x: w, y: h); context.rotate(by: .pi)
            context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        case .left, .leftMirrored:
            context.translateBy(x: w, y: 0); context.rotate(by: -.pi / 2)
            context.draw(source, in: CGRect(x: 0, y: 0, width: h, height: w))
        case .right, .rightMirrored:
            context.translateBy(x: 0, y: h); context.rotate(by: .pi / 2)
            context.draw(source, in: CGRect(x: 0, y: 0, width: h, height: w))
        default:
            context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        guard let scaled = context.makeImage() else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, scaled, [
            kCGImageDestinationLossyCompressionQuality: jpegQuality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
