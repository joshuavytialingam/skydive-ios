import Combine
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if canImport(ScreenCaptureKit)
@preconcurrency import ScreenCaptureKit
#endif

/// Host-process live screen share (iOS 27 ScreenCaptureKit).
///
/// This is the primary path: SCContentSharingPicker + SCStream run in
/// the MuseDive process itself, so frames upload with the relay URL /
/// token the host already has — no broadcast extension, no app group,
/// no discovery, no 50 MB extension jetsam limit. Pattern follows
/// Apple's "Capturing screen content on iOS" sample: a separate
/// nonisolated delegate object receives picker/stream callbacks and
/// forwards to the @MainActor manager. The ReplayKit broadcast
/// extension remains as fallback if ScreenCaptureKit is unavailable
/// or its entitlement is stripped by the signer (error is surfaced in
/// `status`, never silent).
@MainActor
final class ScreenShareHost: ObservableObject {
    @Published private(set) var status = "Live screen share off"
    @Published private(set) var isLive = false

    private let uploader = FrameUploader()
    #if canImport(ScreenCaptureKit)
    private var stream: SCStream?
    private lazy var delegate = ScreenShareDelegate(host: self, uploader: uploader)
    #endif

    func configure(relayURL: URL?, token: String) {
        uploader.configure(relayURL: relayURL, token: token)
    }

    func presentPicker() {
        #if canImport(ScreenCaptureKit)
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            status = "ScreenCaptureKit unavailable on this device — use broadcast fallback below"
            return
        }
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        config.showsCameraControl = false
        picker.defaultConfiguration = config
        picker.add(delegate)
        picker.isActive = true
        status = "Choose Entire Screen in the system picker…"
        picker.present()
        #else
        status = "ScreenCaptureKit not in this SDK — use broadcast fallback below"
        #endif
    }

    func stop() {
        #if canImport(ScreenCaptureKit)
        let current = stream
        stream = nil
        isLive = false
        status = "Live screen share off"
        releasePicker()
        if let current {
            Task { try? await current.stopCapture() }
        }
        #endif
    }

    #if canImport(ScreenCaptureKit)
    fileprivate func pickerUpdated(filter: SCContentFilter) {
        Task { await start(filter: filter) }
    }

    fileprivate func pickerCancelled() {
        status = "Screen share cancelled"
        releasePicker()
    }

    fileprivate func pickerFailed(_ error: Error) {
        status = "Screen share picker failed: \(error.localizedDescription)"
        releasePicker()
    }

    fileprivate func streamStopped(error: Error?) {
        stream = nil
        isLive = false
        status = error.map { "Screen share stopped: \($0.localizedDescription)" }
            ?? "Live screen share off"
        releasePicker()
    }

    private func releasePicker() {
        let picker = SCContentSharingPicker.shared
        picker.remove(delegate)
        picker.isActive = false
    }

    private func start(filter: SCContentFilter) async {
        if let old = stream {
            stream = nil
            try? await old.stopCapture()
        }
        let config = SCStreamConfiguration()
        config.width = 540
        config.height = 1170
        config.capturesAudio = false
        let newStream = SCStream(filter: filter, configuration: config,
                                 delegate: delegate)
        do {
            try newStream.addStreamOutput(
                delegate, type: .screen,
                sampleHandlerQueue: DispatchQueue(label: "musedive.screenshare"))
            stream = newStream
            try await newStream.startCapture()
            isLive = true
            status = "Live screen share on — switch apps, frames stream to Muse"
            uploader.diag("sck_started")
        } catch {
            stream = nil
            isLive = false
            // missingEntitlements (-3803) here means the signer stripped
            // com.apple.developer.screen-recording: use the broadcast
            // fallback below instead of retrying this path.
            status = "Screen share failed: \(error.localizedDescription) — try broadcast fallback"
            uploader.diag("sck_failed")
            releasePicker()
        }
    }
    #endif
}

#if canImport(ScreenCaptureKit)
/// Picker/stream callbacks arrive on background queues; keep them out
/// of the @MainActor manager (Apple sample pattern).
private final class ScreenShareDelegate: NSObject,
    SCContentSharingPickerObserver, SCStreamDelegate, SCStreamOutput,
    @unchecked Sendable {
    private weak var host: ScreenShareHost?
    private let uploader: FrameUploader

    init(host: ScreenShareHost, uploader: FrameUploader) {
        self.host = host
        self.uploader = uploader
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker,
                              didUpdateWith filter: SCContentFilter,
                              for stream: SCStream?) {
        Task { @MainActor [weak host] in host?.pickerUpdated(filter: filter) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker,
                              didCancelFor stream: SCStream?) {
        Task { @MainActor [weak host] in host?.pickerCancelled() }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak host] in host?.pickerFailed(error) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak host] in host?.streamStopped(error: error) }
    }

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, Self.isCompleteFrame(sampleBuffer) else { return }
        uploader.offer(sampleBuffer)
    }

    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int
        else { return false }
        return SCFrameStatus(rawValue: raw) == .complete
    }
}
#endif

/// Throttled latest-frame-wins JPEG upload to relay POST /live/frame.
/// Lock-guarded; called from the stream queue.
final class FrameUploader: @unchecked Sendable {
    private let lock = NSLock()
    private var relayURL: URL?
    private var token = ""
    private var uploading = false
    private var pendingJPEG: Data?
    private var lastFrameAt = 0.0
    private var diagSent: Set<String> = []

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.httpMaximumConnectionsPerHost = 1
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    func configure(relayURL: URL?, token: String) {
        lock.lock(); self.relayURL = relayURL; self.token = token; lock.unlock()
    }

    func offer(_ sampleBuffer: CMSampleBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if now - lastFrameAt < 0.1 { lock.unlock(); return } // 10 fps cap
        lastFrameAt = now
        lock.unlock()
        autoreleasepool {
            guard let jpeg = Self.jpegFrame(from: sampleBuffer) else { return }
            lock.lock()
            if uploading {
                pendingJPEG = jpeg
                lock.unlock()
                return
            }
            uploading = true
            lock.unlock()
            upload(jpeg)
        }
    }

    /// One-shot diagnostic beacon so a silent capture failure is
    /// visible server-side (relay queue/diag.jsonl).
    func diag(_ event: String) {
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
            withJSONObject: ["event": event, "source": "host-sck"])
        session.dataTask(with: request).resume()
    }

    private func upload(_ jpeg: Data) {
        lock.lock()
        let base = relayURL, bearer = token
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
        session.dataTask(with: request) { [weak self] _, response, error in
            guard let self else { return }
            if error != nil || (response as? HTTPURLResponse)?.statusCode != 200 {
                self.diag("sck_frame_failed")
            } else {
                self.diag("sck_frame_ok")
            }
            self.lock.lock()
            let next = self.pendingJPEG
            self.pendingJPEG = nil
            if next == nil { self.uploading = false }
            self.lock.unlock()
            if let next { self.upload(next) }
        }.resume()
    }

    /// BGRA pixel buffer -> 540px-wide JPEG (same encoder as the
    /// broadcast extension; host process has no 50 MB cap).
    private static func jpegFrame(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return nil }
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
        let scale = min(1, 540 / CGFloat(width))
        let outWidth = max(2, Int((CGFloat(width) * scale).rounded()))
        let outHeight = max(2, Int((CGFloat(height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: outWidth, height: outHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(source, in: CGRect(x: 0, y: 0,
                                        width: outWidth, height: outHeight))
        guard let scaled = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, scaled, [
            kCGImageDestinationLossyCompressionQuality: 0.45,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
