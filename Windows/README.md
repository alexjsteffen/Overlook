# Overlook for Windows

Overlook for Windows is a Swift desktop client with a native Win32 shell styled around Windows 11 Fluent conventions and an in-process **GStreamer (`webrtcbin`)** WebRTC video and capture engine. The `OverlookWinUI` target name is historical: this build does not use WinUI 3 / XAML or swift-winui. Device and session logic remain in Swift; HWND controls, WinHTTP transport, and rendering live in `Sources/CNativeWin/NativeWin.c`, while WebRTC streaming, decoding, stats, and MP4 recording live in `Sources/CNativeWin/GStreamerWebRTC.c`.

## Install the build tools

Use **64-bit Windows**, preferably Windows 11. The tested toolchain is
**Swift 6.4.2**, Visual Studio C++ tools, **Windows SDK 10.0.26100.0**, and
**GStreamer 1.0 MSVC x86_64 (1.26.11)**.

1. Install **Visual Studio 2022** (or newer / Build Tools for Visual Studio).
   Select **Desktop development with C++**, **MSVC x64/x86 build tools**, and a
   **Windows 10/11 SDK** including `rc.exe`.
2. Install **Swift 6 for Windows**. Follow the official
   [Swift Scoop setup guide](https://www.swift.org/install/windows/scoop/) for
   the Visual Studio prerequisites and toolchain installation. With
   [Scoop](https://scoop.sh/) installed, run `scoop install swift git`.
3. Install **GStreamer 1.0 MSVC x86_64** (both the **runtime** and **development**
   MSIs from [gstreamer.freedesktop.org](https://gstreamer.freedesktop.org/download/)),
   or extract both MSIs locally into `Windows\.deps\gstreamer` (or pass
   `-GStreamerRoot <path>` to the build scripts).
4. Use **PowerShell 5.1 or newer**. Reopen the terminal after installing tools.

No Python, WinUI 3, Windows App SDK, FFmpeg, or external image-generation
service is needed for compilation or runtime WebRTC/MP4 capture.

## Build, test, and package

From the repository root, after closing any running `Overlook.exe`:

```powershell
# Release build and core unit tests.
.\Windows\build.ps1 -Configuration release -Test

# Run all 7 automated Windows UI, cert, sidebar, mini/crop, WebRTC, and capture smoke tests.
.\Windows\build.ps1 -Configuration release -SmokeTest

# Portable executable, Swift runtime DLLs, and bundled GStreamer plugins/DLLs in a ZIP under dist/.
.\Windows\build.ps1 -Configuration release -Test -Package
```

The script locates Scoop's Swift toolchain/runtime, sets `SDKROOT` when needed,
imports the Visual Studio x64 environment, locates GStreamer 1.0 MSVC x86_64,
compiles `packaging/Overlook.rc` (embedding the icon, Per-Monitor V2 DPI manifest,
and version info cleanly without post-link binary mutation), builds `Overlook.exe`
as a Windows GUI-subsystem executable, copies required GStreamer plugins into
`gstreamer-plugins\` alongside the exact transitive Swift, VC++, and GStreamer
runtime DLLs, and copies shared core sources and tests from `Linux/` before
compiling.

- Release executable: `Windows\.build\x86_64-unknown-windows-msvc\release\Overlook.exe`
  relative to the repository root.
- Package: `dist\Overlook-Windows-x64.zip` relative to the repository root.
- Debug build: use `-Configuration debug` instead of `release`.

## Build a Windows installer

Install **NSIS 3** in addition to the build tools above. With Scoop:

```powershell
scoop bucket add extras
scoop install nsis
```

Alternatively install NSIS from its [official site](https://nsis.sourceforge.io/).
The script finds and validates `makensis.exe` in Scoop, on `PATH`, or under
Program Files (skipping broken shims).

From the repository root, use the installer build script:

```powershell
# Report ALL missing tools with installation instructions.
# Exits nonzero if any check fails; does not compile or install dependencies.
.\Windows\build-installer.ps1 -CheckOnly

# Compile app + bundled GStreamer runtime, run core tests, stage ZIP, build Setup.exe.
.\Windows\build-installer.ps1 -Test -Version 1.1.0

# Rebuild only the installer from the existing complete dist payload.
.\Windows\build-installer.ps1 -SkipBuild -Version 1.1.0
```

Output: `dist\Overlook-1.1.0-Windows-x64-Setup.exe`. `-Configuration debug`,
`-GStreamerRoot <path>`, and `-SmokeTest` are forwarded to the application build.
Version accepts three or four numeric components.

Preflight checks 64-bit PowerShell 5.1+, Swift, Visual Studio's C++ x64 tools,
Windows SDK `rc.exe`, GStreamer 1.0 MSVC x86_64 (runtime + devel), NSIS 3, and
whether the app is closed.

The installer is **per-user**, defaults to `%LOCALAPPDATA%\Programs\Overlook`,
and needs no administrator elevation. It installs the app under an `app`
subdirectory (including `Overlook.exe`, transitive Swift/VC++/GStreamer DLLs,
and `gstreamer-plugins\`), cleanly runs any prior uninstaller on upgrade while
preserving user-added files, creates a Start menu shortcut, offers an optional
desktop shortcut, and registers an uninstaller in Windows Installed apps. End
users do not need Swift, GStreamer, Python, or FFmpeg installed.

Uninstall removes only installer-owned payload files and shortcuts. It preserves
saved devices, preferences, trusted certificates, logs, Credential Manager
entries, and files users added to the install directory. Builds are unsigned;
code signing is a separate release step.

## Native GStreamer WebRTC & Recording

Both incoming offers (Janus/PiKVM/Comet) and locally generated client offers (NanoKVM `/api/stream/h264` and GL.iNet Native WebRTC `gl_webrtc` `/lws/ws`) use GStreamer's native `webrtcbin` pipeline directly in-process:

- **Signaling & Auth**: WinHTTP HTTPS/WebSocket with strict TOFU certificate
  pinning (certificates are probed credential-free via `HEAD /` before any
  login credentials or session cookies are sent).
- **Video Decode & Rendering**: `decodebin` (supporting D3D11 hardware decode via
  `d3d11convert` / `d3d11download` with software fallback) -> BGRA `appsink` ->
  bounded UI-thread frame delivery -> Win32 `StretchDIBits` viewport.
- **MP4 Recording**: Native GStreamer `appsrc` -> Media Foundation hardware
  encoders (`mfh264enc` / `mfh265enc`) with software fallback (`openh264enc` /
  `x264enc` / `x265enc`) -> `mp4mux` (`faststart=true`). No external `ffmpeg.exe`
  is required.
- **Local Verification**: `--native-smoke-test` exercises real VP8 and H.264
  encoded RTP/ICE/DTLS loopback end-to-end; `--capture-smoke-test --non-interactive`
  verifies valid PNG screenshot and GStreamer MP4 recording output; `--sidebar-smoke-test`
  checks sidebar collapse/persistence, fullscreen restoration, and `Ctrl+Alt+F` exit;
  `--certificate-response-smoke-test` checks TOFU pin prompts and storage; `--mini-crop-smoke-test` verifies BGRA black-bar auto-cropping, cropped HID coordinate mapping, and Mini Mode resize/maximize/restore; `--gl-webrtc-offer-smoke-test` validates GL.iNet Native WebRTC SDP offers and signaling.

## Current Limits, Settings & Shortcuts on Windows

- **Read-only Summary Dialogs**: Settings and Connection Information are currently
  displayed as non-editable plain-text summary dialogs (`WinUIAdapter.swift` +
  `ol_win_gui_show_dialog`), and clicking **Web Console** opens the KVM's web UI
  in your default browser. Interactive device/preference editing in Windows dialogs
  is not implemented yet (local preferences in `%APPDATA%\Overlook\preferences.json`
  are honored at startup if edited manually).
- **Audio & OCR**: Video-only streaming (no audio playback or USB mic yet). **OCR**
  uses PiKVM Server Tesseract (`GET /api/streamer/snapshot?ocr=true`) rather than
  local Windows OCR.
- **`Media Addresses` on Windows**: Because `HostResolver` and `LocalInterfaceAddress`
  currently use POSIX socket APIs on macOS/Linux, non-IP/non-`.ts.net` hostnames fall
  back to `All addresses` on Windows, and literal LAN IPs drop Tailscale/loopback
  candidates without per-adapter subnet matching.
- **No Discovery, Pointer Lock, Multi-Window, or Auto-Reconnect**: Enter/bookmark
  device URLs directly; absolute mouse mode is recommended; dropped streams require
  manual reconnect.
- **Active Shortcuts**:
  - `Ctrl+Alt+F` (Left Alt, anytime — including while keyboard capture is active;
    preserves `AltGr+F` and releases held keys/capture on exit): Toggle/exit fullscreen.
  - `Left Ctrl + Left Alt` (press and release alone while captured): Release keyboard capture.
  - `F11` (while uncaptured): Toggle fullscreen.
  - `Ctrl+B` (while uncaptured): Collapse or expand the left saved-devices sidebar.
  - `Ctrl+Shift+C` (in session, while viewport uncaptured): Toggle automatic black-bar cropping (persisted as `autoCropBlackBars` in `preferences.json`).
  - `Ctrl+Shift+M` (in session, while viewport uncaptured): Toggle Mini Mode (compact edge-to-edge video window with top **Crop**, **Max/Restore**, and **Normal** buttons and lowered portrait minimum width).
  - `Enter` (in connection fields) / `Tab` / `Shift+Tab`: Connect / move focus.
  - Other session actions (`Snapshot`, `Record`, `Paste`, `OCR`, `Crop`, `Mini`, `Settings`, `Info`,
    `Fullscreen (F11)`) use the wrapping session toolbar; GTK-style menu accelerators
    (`Ctrl+N`, `Ctrl+R`, `Ctrl+,`, `Ctrl+Shift+S/R/V`, etc.) are not wired on Windows.

## Configuration & Data Locations on Windows

- **Saved Devices**: `%APPDATA%\Overlook\devices.json`
- **Trusted TLS Certificates (TOFU)**: `%APPDATA%\Overlook\trusted-certificates.json`
- **Capture & Input Preferences**: `%APPDATA%\Overlook\preferences.json`
- **Connection Audit Log**: `%LOCALAPPDATA%\Overlook\connection.log`
- **GStreamer Plugin Cache**: `%LOCALAPPDATA%\Overlook\gstreamer-registry-1.0.bin`
- **Saved Device Passwords**: Windows Credential Manager (`io.github.overlook.Windows:<url>`)
- **Screenshots**: `%USERPROFILE%\Pictures\Overlook\`
- **Recordings**: `%USERPROFILE%\Videos\Overlook\`

## Windows appearance

The shell follows the Windows app theme, including live theme changes, or the
stored light/dark appearance preference. High Contrast uses Windows system colors.
The connection card, device list, focus outlines, and buttons share one palette.
Fonts, spacing, and device rows scale with each monitor's DPI. Session commands
occupy a separate wrapping toolbar and are hidden on the connection screen.

The left saved-devices sidebar can be collapsed and expanded using the top-left
sidebar toggle button or `Ctrl+B` (when not in fullscreen or capturing keyboard
input for the remote viewport). When collapsed, the connection card and active
session video viewport expand across the full window width. The collapsed state
is saved as `sidebarCollapsed` in `%APPDATA%\Overlook\preferences.json`,
restored on launch, and preserved across fullscreen toggling.

Tab / Shift+Tab navigate native controls; Enter in a connection field connects.
**`Ctrl+Alt+F`** toggles and exits fullscreen at any time, including while
remote keyboard capture is active (using Left Alt, so `AltGr+F` still reaches the
remote host, and releasing held modifiers and keyboard capture when exiting).
**`F11`** also toggles fullscreen when remote keyboard capture is inactive. An
on-screen banner (`Fullscreen — Press Ctrl+Alt+F (or F11) to exit`) appears
briefly on entering fullscreen, and the toolbar button tooltip states both
shortcuts. The existing remote input path is preserved while the viewport has
focus.

### Visual verification

Build with `.\Windows\build.ps1 -Configuration release -Test`, then launch
`Overlook.exe`. Check light/dark and High Contrast, sidebar collapse/expand on
both the connection screen and an active session, keyboard focus,
100% / 150% / 200% scaling, minimum window size, and fullscreen restoration.
Local `--sidebar-smoke-test` checks sidebar toggling, persistence, fullscreen
restoration, and `Ctrl+Alt+F` fullscreen exit while keyboard capture is active;
`--native-smoke-test` exercises the GStreamer WebRTC pipeline and video surface
without connecting to a device.

The Windows build embeds `packaging/Overlook.ico`, `packaging/Overlook.exe.manifest`,
and version info using the Windows SDK resource compiler (`Overlook.rc`). Icon
generation provenance is recorded in `packaging/ICON.md`.

## Further Documentation

- [Architecture — How Overlook Works](../docs/ARCHITECTURE.md)
- [PiKVM, GLKVM & NanoKVM API Guide](../docs/PIKVM_GLKVM_API_GUIDE.md)
- [Platforms, Parity & Shortcuts](../docs/PLATFORMS.md)
- [Security, Privacy & Storage Paths](../docs/SECURITY_AND_STORAGE.md)
- [Building, Packaging & Testing](../docs/BUILD_AND_TESTING.md)
