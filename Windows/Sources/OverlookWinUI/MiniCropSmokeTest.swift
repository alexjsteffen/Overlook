import Foundation
import CNativeWin
import OverlookCore

/// Exercises Windows black-bar auto-cropping (C detector + DIB slicing), cropped HID
/// coordinate mapping, and Mini Mode enter / shrink / maximize / exit transitions.
func runMiniCropSmokeTest() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("overlook-mini-crop-smoke-\(UUID().uuidString)")
    var activeApp: UnsafeMutableRawPointer?
    defer {
        ol_win_gui_close()
        if let activeApp {
            ol_unref(activeApp)
        }
        try? FileManager.default.removeItem(at: tempDir)
    }

    func require(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw NSError(domain: "MiniCropSmokeTest", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    let prefsURL = tempDir.appendingPathComponent("preferences.json")
    let store = PreferencesStore(file: prefsURL)
    let registry = WinUIAdapterRegistry.shared

    let commandHandler: OLWinUICommandCallback = { cmdPtr, idx, _ in
        guard let cmdPtr else { return }
        WinUIAdapterRegistry.shared.handleNativeCommand(String(cString: cmdPtr), index: idx)
    }

    ol_win_gui_init(commandHandler, nil)
    let desktop = Desktop(preferencesStore: store)
    desktop.presentWindow = false
    desktop.preferences = store.load()
    desktop.connectionInfo = ConnectionInfoController(desktop: desktop)
    desktop.settingsDialog = SettingsDialogController(desktop: desktop)
    activeApp = desktop.app
    desktop.activate()

    desktop.startNative(host: "RMQ1 Portrait Phone Test")
    guard let session = desktop.native else {
        throw NSError(domain: "MiniCropSmokeTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing native session"])
    }

    // 1. Construct a 1920x1080 BGRA frame containing a centered 600x1080 portrait phone image.
    let fw = 1920, fh = 1080
    let activeX = 660, activeW = 600
    var bgra = [UInt8](repeating: 0, count: fw * fh * 4)
    for y in 0..<fh {
        for x in 0..<fw {
            let idx = (y * fw + x) * 4
            let inPhone = x >= activeX && x < activeX + activeW
            bgra[idx] = inPhone ? 210 : 8
            bgra[idx + 1] = inPhone ? 225 : 8
            bgra[idx + 2] = inPhone ? 240 : 8
            bgra[idx + 3] = 255
        }
    }
    session.injectTestFrame(bgra: bgra, width: fw, height: fh, stride: fw * 4)

    // Initially uncropped.
    try require(session.activeCropRect?.isCropped == false, "Frame should initially be uncropped")

    // 2. Toggle auto-crop via native command handler.
    registry.handleNativeCommand("toggle-crop", index: 0)
    try require(desktop.preferences.autoCropBlackBars, "preferences.autoCropBlackBars should become true")
    try require(store.load().autoCropBlackBars, "Persisted preferences should store autoCropBlackBars = true")

    guard let crop = session.activeCropRect, crop.isCropped else {
        throw NSError(domain: "MiniCropSmokeTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "C black-bar detector failed to crop portrait pillarbox bars"])
    }
    try require(abs(crop.x - activeX) <= 6, "Detected crop.x=\(crop.x) expected ~\(activeX)")
    try require(abs(crop.width - activeW) <= 10, "Detected crop.width=\(crop.width) expected ~\(activeW)")
    try require(crop.height == fh, "Detected crop.height=\(crop.height) expected \(fh)")

    // 2b. Verify dark-mode UI (black top/bottom bars + pure black left side + #121212 surface)
    // NEVER shrinks the locked side crop or crops vertically.
    var darkBgra = [UInt8](repeating: 0, count: fw * fh * 4)
    for y in 0..<fh {
        for x in 0..<fw {
            let idx = (y * fw + x) * 4
            let inDarkPanel = x >= activeX + 180 && x < activeX + activeW && y >= 90 && y < fh - 90
            let val: UInt8 = inDarkPanel ? 18 : 4
            darkBgra[idx] = val
            darkBgra[idx + 1] = val
            darkBgra[idx + 2] = val
            darkBgra[idx + 3] = 255
        }
    }
    for _ in 0..<8 {
        session.injectTestFrame(bgra: darkBgra, width: fw, height: fh, stride: fw * 4)
    }
    let afterDark = session.activeCropRect
    try require(afterDark == crop, "Dark-mode UI must not shrink or shift crop (before=\(crop), after=\(String(describing: afterDark)))")

    // 2c. Verify wider active content immediately expands crop outward, then reset back to portrait crop for pointer test.
    var widerBgra = [UInt8](repeating: 0, count: fw * fh * 4)
    for y in 0..<fh {
        for x in 0..<fw {
            let idx = (y * fw + x) * 4
            let inWider = x >= 460 && x < 1460
            widerBgra[idx] = inWider ? 200 : 4
            widerBgra[idx + 1] = inWider ? 200 : 4
            widerBgra[idx + 2] = inWider ? 200 : 4
            widerBgra[idx + 3] = 255
        }
    }
    session.injectTestFrame(bgra: widerBgra, width: fw, height: fh, stride: fw * 4)
    guard let expandedCrop = session.activeCropRect, expandedCrop.x < crop.x, expandedCrop.width > crop.width else {
        throw NSError(domain: "MiniCropSmokeTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "Expanding active content should widen crop outward"])
    }
    // Reset lock via toggle off/on on portrait marker frame for GDI pixel accuracy check.
    registry.handleNativeCommand("toggle-crop", index: 0)
    var markerBgra = bgra
    let markers: [(fx: Int, fy: Int, b: UInt8, g: UInt8, r: UInt8)] = [
        (activeX + activeW / 2, fh / 2, 0, 0, 255),
        (activeX + 40, 60, 0, 255, 0),
        (activeX + activeW - 40, 60, 255, 0, 0),
        (activeX + 40, fh - 60, 0, 255, 255),
        (activeX + activeW - 40, fh - 60, 255, 0, 255)
    ]
    for m in markers {
        for dy in -5...5 {
            for dx in -5...5 {
                let px = m.fx + dx, py = m.fy + dy
                if px >= 0, px < fw, py >= 0, py < fh {
                    let idx = (py * fw + px) * 4
                    markerBgra[idx] = m.b
                    markerBgra[idx + 1] = m.g
                    markerBgra[idx + 2] = m.r
                    markerBgra[idx + 3] = 255
                }
            }
        }
    }
    session.injectTestFrame(bgra: markerBgra, width: fw, height: fh, stride: fw * 4)
    registry.handleNativeCommand("toggle-crop", index: 0)
    guard let verifiedCrop = session.activeCropRect, verifiedCrop.isCropped else {
        throw NSError(domain: "MiniCropSmokeTest", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to lock portrait marker crop"])
    }

    // 2d. Verify real GDI StretchDIBits pixel alignment at both 300x540 and 800x600 viewports.
    for (outW, outH) in [(300, 540), (800, 600)] {
        guard let preview = session.renderCroppedPreview(width: outW, height: outH) else {
            throw NSError(domain: "MiniCropSmokeTest", code: 6, userInfo: [NSLocalizedDescriptionKey: "renderCroppedPreview failed for \(outW)x\(outH)"])
        }

        for m in markers {
            var sumX = 0.0, sumY = 0.0, count = 0.0
            for y in 0..<outH {
                for x in 0..<outW {
                    let idx = (y * outW + x) * 4
                    let b = Int(preview[idx]), g = Int(preview[idx + 1]), r = Int(preview[idx + 2])
                    let db = abs(b - Int(m.b)), dg = abs(g - Int(m.g)), dr = abs(r - Int(m.r))
                    if db <= 25 && dg <= 25 && dr <= 25 {
                        sumX += Double(x) + 0.5
                        sumY += Double(y) + 0.5
                        count += 1.0
                    }
                }
            }
            try require(count >= 1.0, "Marker (\(m.fx),\(m.fy)) not found in GDI rendered \(outW)x\(outH) buffer")
            let vx = sumX / count
            let vy = sumY / count
            guard let mapped = VideoGeometry.absolute(
                x: vx, y: vy,
                widgetWidth: Double(outW), widgetHeight: Double(outH),
                videoWidth: Double(fw), videoHeight: Double(fh),
                crop: verifiedCrop
            ) else {
                throw NSError(domain: "MiniCropSmokeTest", code: 6, userInfo: [NSLocalizedDescriptionKey: "VideoGeometry.absolute returned nil for (\(vx),\(vy))"])
            }
            let recoveredX = ((Double(mapped.x) / 32767.0) + 1.0) * 0.5 * Double(fw)
            let recoveredY = ((Double(mapped.y) / 32767.0) + 1.0) * 0.5 * Double(fh)
            try require(abs(recoveredX - Double(m.fx)) <= 3.0 && abs(recoveredY - Double(m.fy)) <= 3.0,
                        "GDI pointer mismatch at \(outW)x\(outH): expected=(\(m.fx),\(m.fy)) got=(\(recoveredX),\(recoveredY)) from viewport (\(vx),\(vy))")
        }
    }

    // 3. Enter Mini Mode and verify window shrinks below normal 800px minimum to portrait width.
    var normalW: Int32 = 0, normalH: Int32 = 0
    ol_win_gui_get_window_size(&normalW, &normalH)
    try require(normalW >= 800, "Normal window width should start >= 800, got \(normalW)")

    registry.handleNativeCommand("toggle-mini", index: 0)
    try require(ol_win_gui_is_mini_mode() == 1, "Window should enter Mini Mode")

    var miniW: Int32 = 0, miniH: Int32 = 0
    ol_win_gui_get_window_size(&miniW, &miniH)
    try require(miniW < 420 && miniW >= 216, "Portrait Mini Mode width should shrink below 420 (got \(miniW))")
    try require(miniH > miniW, "Portrait Mini Mode height (\(miniH)) should exceed width (\(miniW))")

    // 4. Verify cropped HID absolute mapping matches phone center.
    let centerPt = VideoGeometry.absolute(
        x: Double(miniW) / 2.0,
        y: Double(miniH - 74) / 2.0,
        widgetWidth: Double(miniW),
        widgetHeight: Double(miniH - 74),
        videoWidth: Double(fw),
        videoHeight: Double(fh),
        crop: crop
    )
    try require(centerPt != nil && abs(centerPt!.x) <= 64 && abs(centerPt!.y) <= 64,
                "Center of cropped Mini viewport should map near guest center (0,0)")

    // 5. Maximize and restore from Mini Mode control bar.
    registry.handleNativeCommand("toggle-maximize", index: 0)
    try require(ol_win_gui_is_maximized() == 1, "Mini Mode Max button should maximize the window")
    registry.handleNativeCommand("toggle-maximize", index: 0)
    try require(ol_win_gui_is_maximized() == 0, "Second toggle-maximize should restore Mini window")

    // 6. Exit Mini Mode restores normal window bounds.
    registry.handleNativeCommand("toggle-mini", index: 0)
    try require(ol_win_gui_is_mini_mode() == 0, "Second toggle-mini should exit Mini Mode")
    var restoredW: Int32 = 0, restoredH: Int32 = 0
    ol_win_gui_get_window_size(&restoredW, &restoredH)
    try require(restoredW >= 800, "Exiting Mini Mode should restore previous window width >= 800 (got \(restoredW))")

    desktop.disconnect()
    try require(ol_win_gui_is_mini_mode() == 0, "Disconnecting must keep Mini Mode off")

    print("Mini & crop smoke test passed: portrait crop (\(crop.x),\(crop.y) \(crop.width)x\(crop.height)), mini size \(miniW)x\(miniH), maximize/restore, exit restore \(restoredW)x\(restoredH).")
}
