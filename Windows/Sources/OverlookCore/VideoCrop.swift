import Foundation

/// Active video region inside a full guest frame, in pixel coordinates.
public struct VideoCropRect: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var frameWidth: Int
    public var frameHeight: Int

    public init(x: Int, y: Int, width: Int, height: Int, frameWidth: Int, frameHeight: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
    }

    public static func full(width: Int, height: Int) -> VideoCropRect {
        VideoCropRect(
            x: 0,
            y: 0,
            width: max(0, width),
            height: max(0, height),
            frameWidth: max(0, width),
            frameHeight: max(0, height)
        )
    }

    public var isValid: Bool {
        frameWidth > 0 && frameHeight > 0 &&
            width > 0 && height > 0 &&
            x >= 0 && y >= 0 &&
            x + width <= frameWidth &&
            y + height <= frameHeight
    }

    public var isCropped: Bool {
        isValid && (x > 0 || y > 0 || width < frameWidth || height < frameHeight)
    }

    public var normalizedX: Double {
        frameWidth > 0 ? Double(x) / Double(frameWidth) : 0
    }

    public var normalizedY: Double {
        frameHeight > 0 ? Double(y) / Double(frameHeight) : 0
    }

    public var normalizedWidth: Double {
        frameWidth > 0 ? Double(width) / Double(frameWidth) : 1
    }

    public var normalizedHeight: Double {
        frameHeight > 0 ? Double(height) / Double(frameHeight) : 1
    }

    public func clamped() -> VideoCropRect {
        guard frameWidth > 0, frameHeight > 0 else {
            return .full(width: 0, height: 0)
        }
        let cx = max(0, min(x, frameWidth - 1))
        let cy = max(0, min(y, frameHeight - 1))
        let cw = max(1, min(width, frameWidth - cx))
        let ch = max(1, min(height, frameHeight - cy))
        return VideoCropRect(
            x: cx,
            y: cy,
            width: cw,
            height: ch,
            frameWidth: frameWidth,
            frameHeight: frameHeight
        )
    }
}

/// Detects solid/near-black pillarbox and letterbox bars around active video content.
public enum VideoBlackBarDetector {
    public static let defaultLumaThreshold = 22

    /// Scans an RGBA8 or BGRA8 pixel buffer and returns the cropped active region,
    /// or `nil` if the entire frame appears black (e.g. guest screen asleep).
    public static func detect(
        pixels: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        stride: Int,
        isBGRA: Bool,
        lumaThreshold: Int = defaultLumaThreshold
    ) -> VideoCropRect? {
        guard width >= 64, height >= 64, stride >= width * 4 else { return nil }

        let ySampleStep = max(2, height / 120)
        let xSampleStep = max(2, width / 120)
        let minActiveSamples = 2

        @inline(__always)
        func isPixelActive(_ x: Int, _ y: Int) -> Bool {
            let offset = y * stride + x * 4
            if isBGRA {
                return Int(pixels[offset]) > lumaThreshold
                    || Int(pixels[offset + 1]) > lumaThreshold
                    || Int(pixels[offset + 2]) > lumaThreshold
            } else {
                return Int(pixels[offset]) > lumaThreshold
                    || Int(pixels[offset + 1]) > lumaThreshold
                    || Int(pixels[offset + 2]) > lumaThreshold
            }
        }

        func isColumnActive(_ x: Int) -> Bool {
            var count = 0
            var y = 0
            while y < height {
                if isPixelActive(x, y) {
                    count += 1
                    if count >= minActiveSamples { return true }
                }
                y += ySampleStep
            }
            return false
        }

        func isRowActive(_ y: Int, xStart: Int, xEnd: Int) -> Bool {
            var count = 0
            var x = xStart
            while x <= xEnd {
                if isPixelActive(x, y) {
                    count += 1
                    if count >= minActiveSamples { return true }
                }
                x += xSampleStep
            }
            return false
        }

        var left = -1
        var x = 0
        while x < width {
            if isColumnActive(x) {
                left = x
                break
            }
            x += 2
        }
        guard left >= 0 else { return nil }

        var right = -1
        x = width - 1
        while x >= left {
            if isColumnActive(x) {
                right = x
                break
            }
            x -= 2
        }
        guard right > left else { return nil }

        var top = -1
        var y = 0
        while y < height {
            if isRowActive(y, xStart: left, xEnd: right) {
                top = y
                break
            }
            y += 2
        }
        guard top >= 0 else { return nil }

        var bottom = -1
        y = height - 1
        while y >= top {
            if isRowActive(y, xStart: left, xEnd: right) {
                bottom = y
                break
            }
            y -= 2
        }
        guard bottom > top else { return nil }

        // Apply a small outward pad so anti-aliased UI edges aren't clipped.
        left = max(0, left - 2)
        top = max(0, top - 2)
        right = min(width - 1, right + 2)
        bottom = min(height - 1, bottom + 2)

        // Snap negligible borders (<3% or <8px) back to the frame edge.
        let minBarX = max(8, (width * 3) / 100)
        let minBarY = max(8, (height * 3) / 100)
        if left < minBarX { left = 0 }
        if (width - 1 - right) < minBarX { right = width - 1 }
        if top < minBarY { top = 0 }
        if (height - 1 - bottom) < minBarY { bottom = height - 1 }

        // Align to even pixel boundaries.
        left = left & ~1
        top = top & ~1
        var rightExclusive = min(width, (right + 2) & ~1)
        var bottomExclusive = min(height, (bottom + 2) & ~1)
        if rightExclusive <= left { rightExclusive = width }
        if bottomExclusive <= top { bottomExclusive = height }

        let cropW = rightExclusive - left
        let cropH = bottomExclusive - top
        let minActiveW = max(64, width / 5)
        let minActiveH = max(64, height / 5)
        guard cropW >= minActiveW, cropH >= minActiveH else { return nil }

        return VideoCropRect(
            x: left,
            y: top,
            width: cropW,
            height: cropH,
            frameWidth: width,
            frameHeight: height
        ).clamped()
    }
}

/// Smooths detected crop rectangles across frames with asymmetric hysteresis so UI transitions
/// don't jitter while opening quickly if the guest reveals more content.
public struct VideoCropStabilizer: Equatable, Sendable {
    public let tolerancePixels: Int
    public let requiredExpandSamples: Int
    public let requiredShrinkSamples: Int

    public private(set) var current: VideoCropRect?
    private var pending: VideoCropRect?
    private var pendingCount = 0

    public init(tolerancePixels: Int = 8, requiredExpandSamples: Int = 2, requiredShrinkSamples: Int = 4) {
        self.tolerancePixels = max(0, tolerancePixels)
        self.requiredExpandSamples = max(1, requiredExpandSamples)
        self.requiredShrinkSamples = max(1, requiredShrinkSamples)
    }

    public mutating func reset() {
        current = nil
        pending = nil
        pendingCount = 0
    }

    @discardableResult
    public mutating func update(
        candidate rawCandidate: VideoCropRect?,
        frameWidth: Int,
        frameHeight: Int
    ) -> (rect: VideoCropRect, changed: Bool) {
        guard frameWidth > 0, frameHeight > 0 else {
            let empty = VideoCropRect.full(width: 0, height: 0)
            let changed = current != empty
            current = empty
            return (empty, changed)
        }

        if let cur = current, cur.frameWidth != frameWidth || cur.frameHeight != frameHeight {
            current = nil
            pending = nil
            pendingCount = 0
        }

        guard let candidate = rawCandidate?.clamped(),
              candidate.frameWidth == frameWidth,
              candidate.frameHeight == frameHeight else {
            // Transient black/sleep frame: keep the existing crop if one is established.
            if let cur = current {
                return (cur, false)
            }
            let full = VideoCropRect.full(width: frameWidth, height: frameHeight)
            current = full
            return (full, true)
        }

        guard let cur = current else {
            current = candidate
            pending = nil
            pendingCount = 0
            return (candidate, true)
        }

        if isWithinTolerance(candidate, cur) {
            pending = nil
            pendingCount = 0
            return (cur, false)
        }

        let isExpanding = candidate.x < cur.x ||
            candidate.y < cur.y ||
            (candidate.x + candidate.width) > (cur.x + cur.width) ||
            (candidate.y + candidate.height) > (cur.y + cur.height)

        let needed = isExpanding ? requiredExpandSamples : requiredShrinkSamples

        if let p = pending, isWithinTolerance(candidate, p) {
            pendingCount += 1
        } else {
            pending = candidate
            pendingCount = 1
        }

        if pendingCount >= needed {
            current = candidate
            pending = nil
            pendingCount = 0
            return (candidate, true)
        }

        return (cur, false)
    }

    private func isWithinTolerance(_ a: VideoCropRect, _ b: VideoCropRect) -> Bool {
        abs(a.x - b.x) <= tolerancePixels &&
            abs(a.y - b.y) <= tolerancePixels &&
            abs(a.width - b.width) <= tolerancePixels &&
            abs(a.height - b.height) <= tolerancePixels
    }
}

/// Computes compact, aspect-matched window sizes for Mini Mode.
public enum MiniWindowSizing {
    public static func targetSize(
        contentWidth: Int,
        contentHeight: Int,
        chromeHeight: Int = 34,
        minWidth: Int = 200,
        minHeight: Int = 220,
        maxWidth: Int = 560,
        maxHeight: Int = 680
    ) -> (width: Int, height: Int) {
        let safeChrome = max(0, chromeHeight)
        guard contentWidth > 0, contentHeight > 0 else {
            return (max(minWidth, 420), max(minHeight, 320 + safeChrome))
        }

        let aspect = Double(contentWidth) / Double(contentHeight)
        let videoW: Double
        let videoH: Double

        if contentHeight > contentWidth {
            // Portrait (e.g. phone screen): anchor height cleanly and narrow the width.
            let targetH = Double(min(540, max(160, maxHeight - safeChrome)))
            videoH = targetH
            videoW = targetH * aspect
        } else {
            // Landscape / square: anchor width cleanly.
            let targetW = Double(min(480, max(240, maxWidth)))
            videoW = targetW
            videoH = targetW / aspect
        }

        var finalW = Int(videoW.rounded())
        var finalVideoH = Int(videoH.rounded())

        if finalW > maxWidth {
            finalW = maxWidth
            finalVideoH = Int((Double(finalW) / aspect).rounded())
        }
        if finalVideoH + safeChrome > maxHeight {
            finalVideoH = max(120, maxHeight - safeChrome)
            finalW = Int((Double(finalVideoH) * aspect).rounded())
        }

        finalW = max(minWidth, min(maxWidth, finalW))
        let finalH = max(minHeight, min(maxHeight, finalVideoH + safeChrome))
        return (finalW, finalH)
    }
}
