import Foundation
import QuartzCore
import CoreVideo
#if canImport(WebRTC)
@preconcurrency import WebRTC
#endif

/// When a connection's frames arrive: the last one's time (what freeze detection reads), the frame
/// rate the stats panel shows, and when a frame was last kept for OCR.
///
/// Frames are counted on libwebrtc's decoder thread and the counts are read and reset on the main
/// actor, hence the lock. The counts belong to one connection, named by its generation: a frame
/// from any other connection's track, such as one still in flight from a track a teardown has
/// let go of, is not counted, so it can neither refresh the next connection's last-frame time
/// (hiding a freeze) nor feed its frame rate.
final class VideoFrameMeter: @unchecked Sendable {
    /// What one counted frame calls for.
    struct Tick: Equatable {
        /// A frame rate to publish, about every half second.
        var fps: Int?
        /// Whether to keep this frame for OCR (at most 12 a second, and only while asked for).
        var keepsFrame: Bool
    }

    static let fpsPublishInterval: CFTimeInterval = 0.5
    static let keptFrameInterval: CFTimeInterval = 1.0 / 12.0

    private let lock = NSLock()
    private var generation = 0
    private var lastFrame: CFTimeInterval?
    private var fpsWindowStart: CFTimeInterval = 0
    private var fpsFrameCount = 0
    private var lastFpsPublish: CFTimeInterval = 0
    private var keepsFrames = false
    private var lastKeptFrame: CFTimeInterval = 0

    /// When the current connection's last frame arrived, or nil before its first.
    var lastFrameTime: CFTimeInterval? {
        lock.withLock { lastFrame }
    }

    /// Counts from nothing for `generation`'s frames; frames from every other generation are
    /// ignored from now on.
    func reset(generation: Int) {
        lock.withLock {
            self.generation = generation
            lastFrame = nil
            fpsWindowStart = 0
            fpsFrameCount = 0
            lastFpsPublish = 0
            lastKeptFrame = 0
        }
    }

    /// Whether frames are kept for OCR. Left alone by `reset`: the setting outlives a reconnect.
    func setKeepsFrames(_ keeps: Bool) {
        lock.withLock { keepsFrames = keeps }
    }

    /// Counts a frame from `generation`'s track that arrived at `now`; nil, and nothing counted,
    /// when that connection is no longer the current one.
    func record(at now: CFTimeInterval, generation: Int) -> Tick? {
        lock.withLock {
            guard generation == self.generation else { return nil }
            lastFrame = now
            if fpsWindowStart == 0 {
                fpsWindowStart = now
                lastFpsPublish = now
            }
            fpsFrameCount += 1

            var tick = Tick(fps: nil, keepsFrame: false)
            if now - lastFpsPublish >= Self.fpsPublishInterval {
                let elapsed = now - fpsWindowStart
                if elapsed > 0 {
                    tick.fps = Int((Double(fpsFrameCount) / elapsed).rounded())
                }
                fpsWindowStart = now
                fpsFrameCount = 0
                lastFpsPublish = now
            }
            if keepsFrames, now - lastKeptFrame >= Self.keptFrameInterval {
                lastKeptFrame = now
                tick.keepsFrame = true
            }
            return tick
        }
    }
}

#if canImport(WebRTC)
/// What the manager hangs renderers on: an `RTCVideoTrack` in the app, and in tests a stand-in
/// that records them (a real track can only be made by a peer connection factory, and does not
/// say which renderers it has).
protocol VideoRendererHost: AnyObject {
    func add(_ renderer: RTCVideoRenderer)
    func remove(_ renderer: RTCVideoRenderer)
}

extension RTCVideoTrack: VideoRendererHost {}

/// The manager's renderer on one connection's video track, in place of the manager itself, so
/// the track can be let go of cleanly.
///
/// The manager used to add itself to each track and never take itself off, so an old track kept
/// delivering frames into it after a teardown. Each track now gets a relay of its own, made for
/// the connection the track belongs to. `retire()` stops it: it waits for a frame being handed on
/// at that moment, so once it returns nothing from this track reaches the manager.
final class VideoFrameRelay: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var isRetired = false
    private let onFrame: @Sendable (RTCVideoFrame) -> Void
    private let onSize: @Sendable (CGSize) -> Void

    /// `onFrame` and `onSize` are called on libwebrtc's decoder thread.
    init(onFrame: @escaping @Sendable (RTCVideoFrame) -> Void, onSize: @escaping @Sendable (CGSize) -> Void) {
        self.onFrame = onFrame
        self.onSize = onSize
        super.init()
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !isRetired else { return }
        onFrame(frame)
    }

    func setSize(_ size: CGSize) {
        lock.lock()
        defer { lock.unlock() }
        guard !isRetired else { return }
        onSize(size)
    }

    func retire() {
        lock.withLock { isRetired = true }
    }
}
#endif

/// Normalized top-left crop rectangle `[0, 1]` inside a decoded remote video frame.
struct VideoCropRect: Equatable, Sendable {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat

    static let full = VideoCropRect(x: 0, y: 0, width: 1, height: 1)

    var isCropped: Bool {
        width > 0.01 && height > 0.01 &&
            (x > 0.004 || y > 0.004 || width < 0.996 || height < 0.996)
    }

    func effectiveSize(for videoSize: CGSize) -> CGSize {
        guard isCropped, videoSize.width > 0, videoSize.height > 0 else { return videoSize }
        return CGSize(
            width: max(1, videoSize.width * width),
            height: max(1, videoSize.height * height)
        )
    }
}

/// Detects dark side pillarbox resolution bars on decoded WebRTC frames using an expand-only
/// monotonic high-water mark so dark-mode UI surfaces inside the active screen never shrink it.
final class VideoBlackBarDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var scanCounter = 0
    private var lockedResolution: (fw: Int, fh: Int)?
    private var lockedSideBar: Int?
    private var currentPixels: (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)?

    func reset() {
        lock.withLock {
            scanCounter = 0
            lockedResolution = nil
            lockedSideBar = nil
            currentPixels = nil
        }
    }

    func forceNextScan() {
        lock.withLock {
            scanCounter = 0
        }
    }

    #if canImport(WebRTC)
    func considerFrame(_ frame: RTCVideoFrame) -> VideoCropRect? {
        let shouldScan = lock.withLock { () -> Bool in
            let force = (scanCounter == 0 || lockedSideBar == nil)
            scanCounter += 1
            return force || (scanCounter % 8 == 1)
        }
        guard shouldScan else { return nil }

        var detected: (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)?
        if let cv = frame.buffer as? RTCCVPixelBuffer {
            detected = detect(inPixelBuffer: cv.pixelBuffer)
        } else {
            let i420 = frame.buffer.toI420()
            detected = Self.detectLumaPlane(
                baseAddress: i420.dataY,
                width: Int(i420.width),
                height: Int(i420.height),
                bytesPerRow: Int(i420.strideY),
                threshold: 22
            )
        }

        return lock.withLock {
            let fw = detected?.fw ?? Int(frame.width)
            let fh = detected?.fh ?? Int(frame.height)
            guard fw > 0, fh > 0 else { return nil }

            if let res = lockedResolution, res.fw != fw || res.fh != fh {
                lockedResolution = nil
                lockedSideBar = nil
                currentPixels = nil
            }

            guard let candidate = detected else {
                // Keep previous crop during temporary black/sleep screens.
                if let cur = currentPixels {
                    return Self.toNormalized(cur)
                }
                return nil
            }

            guard let locked = lockedSideBar, let cur = currentPixels else {
                lockedResolution = (fw, fh)
                lockedSideBar = candidate.x
                currentPixels = candidate
                return Self.toNormalized(candidate)
            }

            // Expand-only monotonic high-water mark: expand immediately if active content widens,
            // never shrink inward during dark-mode screens.
            if candidate.x < locked {
                lockedSideBar = candidate.x
                currentPixels = candidate
                return Self.toNormalized(candidate)
            }

            _ = cur
            return nil
        }
    }
    #endif

    private func detect(inPixelBuffer pb: CVPixelBuffer) -> (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        if CVPixelBufferIsPlanar(pb) {
            let w = CVPixelBufferGetWidthOfPlane(pb, 0)
            let h = CVPixelBufferGetHeightOfPlane(pb, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            guard let ptr = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            let isFullRange = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                               fmt == kCVPixelFormatType_420YpCbCr8PlanarFullRange)
            return Self.detectLumaPlane(baseAddress: ptr, width: w, height: h, bytesPerRow: stride, threshold: isFullRange ? 14 : 22)
        } else {
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            guard let ptr = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            let skipAlphaLeading = (fmt == kCVPixelFormatType_32ARGB)
            return Self.detectRGB32(baseAddress: ptr, width: w, height: h, bytesPerRow: stride, skipAlphaLeading: skipAlphaLeading, threshold: 14)
        }
    }

    static func detectLumaPlane(
        baseAddress: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        threshold: Int
    ) -> (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)? {
        guard width >= 64, height >= 64, bytesPerRow >= width else { return nil }
        return scanEdges(width: width, height: height) { x, y in
            Int(baseAddress[y * bytesPerRow + x]) > threshold
        }
    }

    static func detectRGB32(
        baseAddress: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        skipAlphaLeading: Bool,
        threshold: Int
    ) -> (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)? {
        guard width >= 64, height >= 64, bytesPerRow >= width * 4 else { return nil }
        let cOff = skipAlphaLeading ? 1 : 0
        return scanEdges(width: width, height: height) { x, y in
            let p = baseAddress + y * bytesPerRow + x * 4 + cOff
            return Int(p[0]) > threshold || Int(p[1]) > threshold || Int(p[2]) > threshold
        }
    }

    private static func scanEdges(
        width: Int,
        height: Int,
        isActive: (Int, Int) -> Bool
    ) -> (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)? {
        let yStep = max(1, height / 180)
        let minSamples = 2

        func colActive(_ x: Int) -> Bool {
            var count = 0
            var y = 0
            while y < height {
                if isActive(x, y) {
                    count += 1
                    if count >= minSamples { return true }
                }
                y += yStep
            }
            return false
        }

        var left = -1
        var x = 0
        while x < width {
            if colActive(x) { left = x; break }
            x += 1
        }
        guard left >= 0 else { return nil }

        var right = -1
        x = width - 1
        while x >= left {
            if colActive(x) { right = x; break }
            x -= 1
        }
        guard right > left else { return nil }

        let rawBar = min(left, width - 1 - right)
        var sideBar = max(0, rawBar - 2) & ~1
        let minBarX = max(16, (width * 5) / 100)
        if sideBar < minBarX { sideBar = 0 }

        let cw = width - sideBar * 2
        guard cw >= max(64, width / 5) else { return nil }
        return (sideBar, 0, cw, height, width, height)
    }

    private static func toNormalized(_ p: (x: Int, y: Int, w: Int, h: Int, fw: Int, fh: Int)) -> VideoCropRect {
        VideoCropRect(
            x: CGFloat(p.x) / CGFloat(p.fw),
            y: CGFloat(p.y) / CGFloat(p.fh),
            width: CGFloat(p.w) / CGFloat(p.fw),
            height: CGFloat(p.h) / CGFloat(p.fh)
        )
    }
}
