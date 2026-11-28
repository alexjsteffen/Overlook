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

/// Detects solid/near-black side pillarbox resolution bars around active video content.
/// Never crops top/bottom edges so dark status bars or docks inside portrait UI are preserved.
public enum VideoBlackBarDetector {
    public static let defaultLumaThreshold = 14

    /// Scans an RGBA8 or BGRA8 pixel buffer and returns the symmetrically cropped active region,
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
        _ = isBGRA

        let ySampleStep = max(1, height / 180)
        let minActiveSamples = 2

        @inline(__always)
        func isPixelActive(_ x: Int, _ y: Int) -> Bool {
            let offset = y * stride + x * 4
            return Int(pixels[offset]) > lumaThreshold
                || Int(pixels[offset + 1]) > lumaThreshold
                || Int(pixels[offset + 2]) > lumaThreshold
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

        var left = -1
        var x = 0
        while x < width {
            if isColumnActive(x) {
                left = x
                break
            }
            x += 1
        }
        guard left >= 0 else { return nil }

        var right = -1
        x = width - 1
        while x >= left {
            if isColumnActive(x) {
                right = x
                break
            }
            x -= 1
        }
        guard right > left else { return nil }

        // Symmetric outer pillarbox bar width with 2px outward pad, even-aligned.
        let rawBar = min(left, width - 1 - right)
        var sideBar = max(0, rawBar - 2) & ~1

        // Only crop meaningful resolution pillarbox bars (>= 5% of frame width or >= 16 px).
        let minBarX = max(16, (width * 5) / 100)
        if sideBar < minBarX {
            sideBar = 0
        }

        let cropW = width - sideBar * 2
        let minActiveW = max(64, width / 5)
        guard cropW >= minActiveW else { return nil }

        return VideoCropRect(
            x: sideBar,
            y: 0,
            width: cropW,
            height: height,
            frameWidth: width,
            frameHeight: height
        ).clamped()
    }
}

/// Locks onto detected side pillarbox resolution bars using an expand-only monotonic high-water
/// mark so dark-mode UI content inside the active screen never shrinks the viewport.
public struct VideoCropStabilizer: Equatable, Sendable {
    public let tolerancePixels: Int
    public let requiredExpandSamples: Int
    public let requiredShrinkSamples: Int

    public private(set) var current: VideoCropRect?

    public init(tolerancePixels: Int = 8, requiredExpandSamples: Int = 1, requiredShrinkSamples: Int = 4) {
        self.tolerancePixels = max(0, tolerancePixels)
        self.requiredExpandSamples = max(1, requiredExpandSamples)
        self.requiredShrinkSamples = max(1, requiredShrinkSamples)
    }

    public mutating func reset() {
        current = nil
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
        }

        guard let rawCandidate else {
            // Transient black/sleep frame: keep established crop, or stay unlocked until content appears.
            if let cur = current {
                return (cur, false)
            }
            return (.full(width: frameWidth, height: frameHeight), false)
        }

        let clamped = rawCandidate.clamped()
        guard clamped.frameWidth == frameWidth, clamped.frameHeight == frameHeight else {
            if let cur = current {
                return (cur, false)
            }
            return (.full(width: frameWidth, height: frameHeight), false)
        }

        // Normalize to symmetric side-only crop with y = 0 and full height.
        let rightBar = max(0, frameWidth - (clamped.x + clamped.width))
        var candBar = max(0, min(clamped.x, rightBar)) & ~1
        let minBarX = max(16, (frameWidth * 5) / 100)
        if candBar < minBarX {
            candBar = 0
        }
        let normalizedW = frameWidth - candBar * 2
        let minActiveW = max(64, frameWidth / 5)
        guard normalizedW >= minActiveW else {
            if let cur = current {
                return (cur, false)
            }
            return (.full(width: frameWidth, height: frameHeight), false)
        }

        let normalized = VideoCropRect(
            x: candBar,
            y: 0,
            width: normalizedW,
            height: frameHeight,
            frameWidth: frameWidth,
            frameHeight: frameHeight
        )

        guard let cur = current else {
            current = normalized
            return (normalized, true)
        }

        let curBar = cur.x
        if candBar < curBar {
            current = normalized
            return (normalized, true)
        }

        return (cur, false)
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
