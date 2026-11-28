import XCTest
@testable import OverlookCore

final class VideoCropTests: XCTestCase {
    private func makeFrame(
        width: Int,
        height: Int,
        activeRect: (x: Int, y: Int, w: Int, h: Int)?,
        isBGRA: Bool,
        barValue: UInt8 = 10,
        activeColor: (r: UInt8, g: UInt8, b: UInt8) = (210, 220, 230)
    ) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let inside: Bool
                if let r = activeRect {
                    inside = x >= r.x && x < (r.x + r.w) && y >= r.y && y < (r.y + r.h)
                } else {
                    inside = false
                }
                let r = inside ? activeColor.r : barValue
                let g = inside ? activeColor.g : barValue
                let b = inside ? activeColor.b : barValue
                if isBGRA {
                    buffer[idx] = b
                    buffer[idx + 1] = g
                    buffer[idx + 2] = r
                    buffer[idx + 3] = 255
                } else {
                    buffer[idx] = r
                    buffer[idx + 1] = g
                    buffer[idx + 2] = b
                    buffer[idx + 3] = 255
                }
            }
        }
        return buffer
    }

    func testDetectsPortraitPhoneInside1080pFrameWithNoise() {
        let width = 1920, height = 1080
        var buf = makeFrame(width: width, height: height, activeRect: (660, 0, 600, 1080), isBGRA: true, barValue: 14)
        // Add isolated single-pixel H.264 artifacts in left black bar
        buf[(100 * width + 100) * 4 + 2] = 180
        buf[(500 * width + 220) * 4 + 1] = 150

        let crop = buf.withUnsafeBufferPointer { ptr in
            VideoBlackBarDetector.detect(
                pixels: ptr.baseAddress!,
                width: width,
                height: height,
                stride: width * 4,
                isBGRA: true
            )
        }
        XCTAssertNotNil(crop)
        guard let crop else { return }
        XCTAssertTrue(crop.isCropped)
        XCTAssertLessThanOrEqual(abs(crop.x - 660), 6)
        XCTAssertEqual(crop.y, 0)
        XCTAssertLessThanOrEqual(abs(crop.width - 600), 10)
        XCTAssertEqual(crop.height, 1080)
    }

    func testDetectsLetterboxedBarsTopAndBottom() {
        let width = 1280, height = 720
        let buf = makeFrame(width: width, height: height, activeRect: (0, 120, 1280, 480), isBGRA: false, barValue: 8)
        let crop = buf.withUnsafeBufferPointer { ptr in
            VideoBlackBarDetector.detect(
                pixels: ptr.baseAddress!,
                width: width,
                height: height,
                stride: width * 4,
                isBGRA: false
            )
        }
        XCTAssertNotNil(crop)
        guard let crop else { return }
        XCTAssertEqual(crop.x, 0)
        XCTAssertEqual(crop.width, 1280)
        XCTAssertLessThanOrEqual(abs(crop.y - 120), 6)
        XCTAssertLessThanOrEqual(abs(crop.height - 480), 10)
    }

    func testTinyBorderSnapsToFullFrame() {
        let width = 1280, height = 720
        let buf = makeFrame(width: width, height: height, activeRect: (6, 4, 1268, 712), isBGRA: true, barValue: 0)
        let crop = buf.withUnsafeBufferPointer { ptr in
            VideoBlackBarDetector.detect(
                pixels: ptr.baseAddress!,
                width: width,
                height: height,
                stride: width * 4,
                isBGRA: true
            )
        }
        XCTAssertEqual(crop, VideoCropRect.full(width: width, height: height))
        XCTAssertFalse(crop?.isCropped ?? true)
    }

    func testAllBlackFrameReturnsNilAndStabilizerRetainsCrop() {
        let width = 1920, height = 1080
        let black = makeFrame(width: width, height: height, activeRect: nil, isBGRA: true, barValue: 4)
        let detected = black.withUnsafeBufferPointer { ptr in
            VideoBlackBarDetector.detect(pixels: ptr.baseAddress!, width: width, height: height, stride: width * 4, isBGRA: true)
        }
        XCTAssertNil(detected)

        var stabilizer = VideoCropStabilizer()
        let phone = VideoCropRect(x: 660, y: 0, width: 600, height: 1080, frameWidth: width, frameHeight: height)
        let first = stabilizer.update(candidate: phone, frameWidth: width, frameHeight: height)
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.rect, phone)

        let duringSleep = stabilizer.update(candidate: nil, frameWidth: width, frameHeight: height)
        XCTAssertFalse(duringSleep.changed)
        XCTAssertEqual(duringSleep.rect, phone)

        // Shrinking takes 4 samples
        let smaller = VideoCropRect(x: 760, y: 0, width: 400, height: 1080, frameWidth: width, frameHeight: height)
        XCTAssertEqual(stabilizer.update(candidate: smaller, frameWidth: width, frameHeight: height).rect, phone)
        XCTAssertEqual(stabilizer.update(candidate: smaller, frameWidth: width, frameHeight: height).rect, phone)
        XCTAssertEqual(stabilizer.update(candidate: smaller, frameWidth: width, frameHeight: height).rect, phone)
        let shrunk = stabilizer.update(candidate: smaller, frameWidth: width, frameHeight: height)
        XCTAssertTrue(shrunk.changed)
        XCTAssertEqual(shrunk.rect, smaller)

        // Expanding takes 2 samples
        XCTAssertFalse(stabilizer.update(candidate: phone, frameWidth: width, frameHeight: height).changed)
        let expanded = stabilizer.update(candidate: phone, frameWidth: width, frameHeight: height)
        XCTAssertTrue(expanded.changed)
        XCTAssertEqual(expanded.rect, phone)
    }

    func testAbsoluteCoordinatesMapCroppedViewportToFullGuestFrame() {
        // 600x1080 portrait phone centered inside 1920x1080 (x=660..1260).
        let crop = VideoCropRect(x: 660, y: 0, width: 600, height: 1080, frameWidth: 1920, frameHeight: 1080)
        // Widget is 300x540 (exact aspect fit).
        let center = VideoGeometry.absolute(
            x: 150, y: 270,
            widgetWidth: 300, widgetHeight: 540,
            videoWidth: 1920, videoHeight: 1080,
            crop: crop
        )
        XCTAssertEqual(center?.x, 0)
        XCTAssertEqual(center?.y, 0)

        let topLeft = VideoGeometry.absolute(
            x: 0, y: 0,
            widgetWidth: 300, widgetHeight: 540,
            videoWidth: 1920, videoHeight: 1080,
            crop: crop
        )
        // fullX = 660 / 1920 = 0.34375 -> (0.34375*2 - 1)*32767 = -10240
        XCTAssertNotNil(topLeft)
        XCTAssertLessThanOrEqual(abs((topLeft?.x ?? 0) - (-10240)), 2)
        XCTAssertEqual(topLeft?.y, -32767)

        let bottomRight = VideoGeometry.absolute(
            x: 300, y: 540,
            widgetWidth: 300, widgetHeight: 540,
            videoWidth: 1920, videoHeight: 1080,
            crop: crop
        )
        XCTAssertNotNil(bottomRight)
        XCTAssertLessThanOrEqual(abs((bottomRight?.x ?? 0) - 10240), 2)
        XCTAssertEqual(bottomRight?.y, 32767)
    }

    func testMiniWindowSizingPortraitAndLandscape() {
        let portrait = MiniWindowSizing.targetSize(contentWidth: 600, contentHeight: 1080, chromeHeight: 34)
        XCTAssertLessThan(portrait.width, 360)
        XCTAssertGreaterThanOrEqual(portrait.width, 200)
        XCTAssertGreaterThan(portrait.height, portrait.width)

        let landscape = MiniWindowSizing.targetSize(contentWidth: 1920, contentHeight: 1080, chromeHeight: 34)
        XCTAssertGreaterThan(landscape.width, landscape.height)
        XCTAssertLessThanOrEqual(landscape.width, 560)
    }

    func testPreferencesAutoCropCompatibility() throws {
        let legacyJSON = Data(#"{"relativeSensitivity":1.2,"sidebarCollapsed":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.autoCropBlackBars)
        XCTAssertTrue(decodedLegacy.sidebarCollapsed)

        var prefs = AppPreferences()
        prefs.autoCropBlackBars = true
        let encoded = try JSONEncoder().encode(prefs)
        let roundTripped = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        XCTAssertTrue(roundTripped.autoCropBlackBars)
    }
}
