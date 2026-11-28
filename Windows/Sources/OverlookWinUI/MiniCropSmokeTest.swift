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
