import CoreGraphics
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
/// Config (relay URL + token) is read from the app-group defaults the
/// host app writes; re-read periodically so a tunnel rotation picked up
/// by the host mid-session reaches the extension without a restart.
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

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.httpMaximumConnectionsPerHost = 1
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        loadConfig()
        lock.lock()
        let configured = relayURL != nil && !token.isEmpty
        lock.unlock()
        if !configured {
            finishBroadcastWithError(NSError(
                domain: "MuseDive", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "Open MuseDive and save the relay URL + token first, then start the broadcast again."]))
        }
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

        guard let jpeg = Self.jpegFrame(from: sampleBuffer) else { return }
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
        let defaults = UserDefaults(suiteName: Self.groupID)
        let urlText = defaults?.string(forKey: "muse.relayURL") ?? ""
        let savedToken = defaults?.string(forKey: "muse.relayToken") ?? ""
        lock.lock()
        relayURL = URL(string: urlText).flatMap { $0.scheme == "https" ? $0 : nil }
        token = savedToken
        lastConfigAt = ProcessInfo.processInfo.systemUptime
        lock.unlock()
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
        let current = session.dataTask(with: request) { [weak self] _, _, _ in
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
