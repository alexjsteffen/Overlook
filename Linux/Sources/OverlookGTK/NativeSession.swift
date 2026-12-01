import Foundation
import CDesktop
import CNative
import OverlookCore

private final class HTTPCompletionBox {
    let run: (Int, Data, String?) -> Void
    init(_ run: @escaping (Int, Data, String?) -> Void) { self.run = run }
}

/// All state is confined to the GLib/GTK thread. The C media adapter marshals
/// streaming-thread callbacks onto that loop before calling into Swift.
final class NativeSession {
    struct Certificate { let key: String; let sha256: String; let reason: String }
    private enum Stage { case idle, login, probing, janus, glWebRTC, nanoStream }

    private var engine: OpaquePointer!
    private var signaling = JanusSignaling()
    private var glSignaling = GLWebRTCSignaling()
    private var nanoSignaling = NanoKVMSignaling()
    private var nanoKeyboard = NanoKVMKeyboardState()
    private var nanoMouse = NanoKVMMouseState()
    private(set) var isNanoKVM = false
    private var canFallbackToHTTP = false
    private var triedJanus = false
    private var triedGLWebRTC = false
    private var detectedOrientation = 0
    private var nanoSocketOpenedAt: Date?
    private var timer: UInt32 = 0
    private(set) var base: URL?
    private var credentials: String?
    private var stage = Stage.idle
    private var started = Date()
    private var lastMessage = Date()
    private var lastKeepalive = Date()
    private var lastPing = Date()
    private var lastPingSentAt: Date?
    private(set) var receivedFrame = false
    private var stopped = false
    private var awaitingTrust = false

    private var hidReady = false
    private(set) var mouseAbsolute = true
    private(set) var captured = false
    var keyboardControlEnabled = true
    var mouseControlEnabled = true
    var relativeSensitivity = 1.0
    var reverseScrolling = "STANDARD"
    var showRemoteCursor = true

    private var buttons: Set<String> = []
    private var lastPoint: (x: Double, y: Double)?
    private var lastAbsolute: (x: Int, y: Int)?
    private var scrollAccumulator = HIDScrollAccumulator()
    private var chordTracker = HIDCaptureChordTracker()
    var mediaAddressesPreference: MediaAddressesPreference = .chosenNetwork
    var wakeDisplayOnConnect: Bool = true
    private(set) var mediaRoute: MediaRoute = .allAddresses()
    private var detectedVideoMode: String?
    private var sentWakeOnConnect = false
    private var pasteGeneration = 0

    private(set) var telemetry = StreamTelemetry()
    var onStatus: (String) -> Void = { _ in }
    var onNotice: (String) -> Void = { _ in }
    var onFrame: () -> Void = {}
    var onFailure: (String) -> Void = { _ in }
    /// Fired once the device accepts the sign-in, before video starts.
    var onAuthenticated: () -> Void = {}
    var onCertificate: (Certificate) -> Void = { _ in }
    var onInputChanged: () -> Void = {}
    var onToggleFullscreen: () -> Void = {}
    var onTelemetryChanged: () -> Void = {}
    var onCropChanged: () -> Void = {}
    var autoCropEnabled: Bool = false {
        didSet {
            guard !stopped, let engine else { return }
            ol_native_set_auto_crop(engine, autoCropEnabled ? 1 : 0)
        }
    }
    var activeCropRect: VideoCropRect? {
        guard !stopped, let engine else { return nil }
        var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0, fw: Int32 = 0, fh: Int32 = 0
        ol_native_crop_rect(engine, &x, &y, &w, &h, &fw, &fh)
        guard fw > 0, fh > 0, w > 0, h > 0 else { return nil }
        return VideoCropRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h), frameWidth: Int(fw), frameHeight: Int(fh)).clamped()
    }
    var effectiveVideoSize: (width: Int, height: Int)? {
        if let crop = activeCropRect, crop.isValid {
            return (crop.width, crop.height)
        }
        if let w = telemetry.videoWidth, let h = telemetry.videoHeight, w > 0, h > 0 {
            return (w, h)
        }
        return nil
    }
    var picture: UnsafeMutableRawPointer { ol_native_picture(engine)! }
    var inputAvailable: Bool { hidReady }
    var isRecording: Bool { engine != nil && ol_native_is_recording(engine) != 0 }

    init(trusted: [String: String]) {
        engine = ol_native_new({ event, text, number, context in
            let owner = Unmanaged<NativeSession>.fromOpaque(context!).takeUnretainedValue()
            owner.event(String(cString: event!), text: String(cString: text!), number: Int(number))
        }, Unmanaged.passUnretained(self).toOpaque())
        for (key, sha256) in trusted { ol_native_allow(engine, key, sha256) }
        ol_native_input(engine, { kind, code, x, y, context in
            Unmanaged<NativeSession>.fromOpaque(context!).takeUnretainedValue().input(Int(kind), Int(code), x, y)
        }, Unmanaged.passUnretained(self).toOpaque())
        timer = g_timeout_add_seconds(1, { context in
            Unmanaged<NativeSession>.fromOpaque(context!).takeUnretainedValue().tick()
            return 1
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    deinit { stop() }

    func connect(base: URL, username: String, password: String, otp: String) {
        self.base = base
        self.canFallbackToHTTP = (base.scheme == "https" && base.port == nil)
        let host = base.host ?? ""
        let resolved = MediaNetwork.needsResolution(host: host) ? HostResolver.addresses(of: host) : []
        mediaRoute = MediaRoute.decide(preference: mediaAddressesPreference, host: host, resolved: resolved)
        detectedVideoMode = nil
        detectedOrientation = 0
        triedJanus = false
        triedGLWebRTC = false
        sentWakeOnConnect = false
        scrollAccumulator.reset()
        pasteGeneration += 1
        ConnectionLog.shared.info(.lifecycle, "Connecting to \(base.host ?? base.absoluteString)")
        ConnectionLog.shared.info(.ice, mediaRoute.connectDescription)
        credentials = NanoKVMCrypto.loginForm(username: username, password: password, otp: otp)
        login()
    }
    private func login() {
        guard let base, let credentials else { return }
        stage = .login
        started = Date()
        onStatus("Signing in…")
        ol_native_http(engine, "POST", KVMRequest.endpoint(base, path: "api/auth/login").absoluteString, credentials)
    }
    private var origin: String {
        var origin = URLComponents(url: base!, resolvingAgainstBaseURL: false)!
        origin.path = ""; origin.query = nil; origin.fragment = nil
        return origin.url!.absoluteString
    }
    private func openJanus() {
        guard let base else { return }
        triedJanus = true
        signaling = JanusSignaling()
        stage = .janus
        started = Date()
        onStatus("Opening video signaling…")
        ConnectionLog.shared.info(.signaling, "Opening Janus WebSocket")
        ol_native_socket(engine, KVMRequest.endpoint(base, path: "janus/ws", websocket: true).absoluteString, origin)
    }
    private func openGLWebRTC() {
        guard let base else { return }
        triedGLWebRTC = true
        stage = .glWebRTC
        started = Date()
        glSignaling.reset(orientation: detectedOrientation)
        onStatus("Opening WebRTC (Native) signaling…")
        ConnectionLog.shared.info(.signaling, "Opening GL.iNet Native WebRTC WebSocket (/lws/ws)")
        ol_native_socket(engine, glSignaling.websocketURL(base: base).absoluteString, origin)
    }
    private func openNanoStream() {
        guard let base else { return }
        stage = .nanoStream
        started = Date()
        nanoSignaling.reset()
        nanoSocketOpenedAt = nil
        onStatus("Opening NanoKVM video stream…")
        ConnectionLog.shared.info(.signaling, "Opening NanoKVM H.264 WebRTC WebSocket (/api/stream/h264)")
        let screenPayload = Data("{\"type\":\"type\",\"value\":1}".utf8)
        requestEmpty(path: "api/vm/screen", contentType: "application/json", body: screenPayload) { _ in }
        ol_native_socket(engine, KVMRequest.endpoint(base, path: "api/stream/h264", websocket: true).absoluteString, origin)
    }
    private func openHID() {
        guard let base else { return }
        telemetry.hidLink = .connecting
        onTelemetryChanged()
        ConnectionLog.shared.info(.hid, "Opening HID WebSocket")
        ol_native_hid_socket(engine, KVMRequest.endpoint(base, path: "api/ws", websocket: true).absoluteString, origin)
    }

    /// Approve the presented certificate for this session and resume where it failed.
    func trust(_ certificate: Certificate) {
        guard !stopped else { return }
        awaitingTrust = false
        ol_native_allow(engine, certificate.key, certificate.sha256)
        switch stage {
        case .janus: openJanus()
        case .glWebRTC: openGLWebRTC()
        case .nanoStream: openNanoStream()
        default: login()
        }
    }
    func rejectCertificate() { fail("The device certificate was not trusted.") }

    func test(h264: Bool = false) { onStatus("Testing \(h264 ? "H.264" : "VP8") locally…"); ol_native_test(engine, h264 ? 1 : 0) }
    func stop() {
        guard !stopped else { return }
        stopped = true
        pasteGeneration += 1
        scrollAccumulator.reset()
        credentials = nil
        releaseInputs()
        if timer != 0 { g_source_remove(timer); timer = 0 }
        if signaling.sessionID != nil { perform([signaling.destroy()]) }
        if let engine { ol_native_close(engine) }
        engine = nil
    }
    private func fail(_ text: String) {
        guard !stopped else { return }
        ConnectionLog.shared.error(.lifecycle, text)
        stop()
        onFailure(text)
    }
    private func tick() {
        guard !stopped, !awaitingTrust else { return }
        if !receivedFrame && Date().timeIntervalSince(started) > 30 {
            fail("No video arrived within 30 seconds. Check the credentials, codecs, and network path."); return
        }
        if isNanoKVM {
            if let openedAt = nanoSocketOpenedAt, !nanoSignaling.negotiationStarted, Date().timeIntervalSince(openedAt) >= 0.8 {
                performNano(nanoSignaling.fallbackOfferIfNeeded())
            }
            if nanoSignaling.negotiationStarted && Date().timeIntervalSince(lastKeepalive) >= 15 {
                performNano([nanoSignaling.heartbeat()]); lastKeepalive = Date()
            }
            if hidReady && Date().timeIntervalSince(lastPing) >= 10 {
                send(NanoKVMHID.heartbeat); lastPing = Date()
            }
        } else {
            if stage == .glWebRTC {
                if glSignaling.clientID != nil && Date().timeIntervalSince(lastKeepalive) >= 2 {
                    performGLWebRTC(glSignaling.ping()); lastKeepalive = Date()
                }
            } else if signaling.sessionID != nil {
                if Date().timeIntervalSince(lastMessage) > 45 { fail("The video service stopped responding."); return }
                if Date().timeIntervalSince(lastKeepalive) >= 15 {
                    perform([signaling.keepalive()]); lastKeepalive = Date()
                }
            }
            if hidReady && Date().timeIntervalSince(lastPing) >= 2 {
                lastPingSentAt = Date()
                ol_native_hid_text(engine, HIDFrame.ping); lastPing = Date()
            }
        }
        if receivedFrame, let engine {
            ol_native_poll_stats(engine)
        }
    }
    private func perform(_ actions: [JanusSignaling.Action]) {
        for action in actions {
            switch action {
            case .send(let message):
                if let data = try? JSONSerialization.data(withJSONObject: message), let text = String(data: data, encoding: .utf8) {
                    ol_native_send(engine, text)
                }
            case .offer(let sdp):
                onStatus("Negotiating video…")
                let filtered = mediaRoute.filterRemoteOffer(sdp)
                if filtered.keptWholeOffer {
                    ConnectionLog.shared.info(.ice, "Kept whole remote offer because network filter would leave no ICE candidates")
                } else if !filtered.dropped.isEmpty {
                    ConnectionLog.shared.info(.ice, "Filtered \(filtered.dropped.count) remote ICE candidate(s) from offer")
                }
                ol_native_offer(engine, filtered.sdp)
            case .candidate(let line, let text):
                if let candidate = ICECandidateLine(text), !mediaRoute.keepsRemote(candidate) {
                    ConnectionLog.shared.info(.ice, "Dropped remote ICE candidate (\(candidate.label)) outside chosen network")
                    continue
                }
                ol_native_ice(engine, UInt32(line), text)
            case .connected: onStatus("Waiting for video…")
            }
        }
    }
    private func performNano(_ actions: [NanoKVMSignaling.Action]) {
        for action in actions {
            switch action {
            case .send(let jsonText):
                ol_native_send(engine, jsonText)
            case .createOffer(let stunServer):
                onStatus("Negotiating NanoKVM video…")
                ol_native_create_offer(engine, mediaRoute.addsPublicSTUN ? stunServer : nil)
            case .answer(let sdp):
                onStatus("Waiting for video…")
                let filtered = mediaRoute.filterRemoteOffer(sdp)
                if filtered.keptWholeOffer {
                    ConnectionLog.shared.info(.ice, "Kept whole NanoKVM answer because network filter would leave no ICE candidates")
                } else if !filtered.dropped.isEmpty {
                    ConnectionLog.shared.info(.ice, "Filtered \(filtered.dropped.count) remote ICE candidate(s) from NanoKVM answer")
                }
                ol_native_answer(engine, filtered.sdp)
            case .candidate(let line, let text):
                if let candidate = ICECandidateLine(text), !mediaRoute.keepsRemote(candidate) {
                    ConnectionLog.shared.info(.ice, "Dropped remote NanoKVM ICE candidate (\(candidate.label)) outside chosen network")
                    continue
                }
                ol_native_ice(engine, UInt32(max(0, line)), text)
            }
        }
    }
    private func performGLWebRTC(_ actions: [GLWebRTCSignaling.Action]) {
        for action in actions {
            switch action {
            case .send(let jsonText):
                ol_native_send(engine, jsonText)
            case .createOffer(let stunServer):
                onStatus("Negotiating WebRTC (Native) video…")
                ol_native_create_offer(engine, mediaRoute.addsPublicSTUN ? stunServer : nil)
            case .answer(let sdp):
                onStatus("Waiting for video…")
                let filtered = mediaRoute.filterRemoteOffer(sdp)
                if filtered.keptWholeOffer {
                    ConnectionLog.shared.info(.ice, "Kept whole WebRTC (Native) answer because network filter would leave no ICE candidates")
                } else if !filtered.dropped.isEmpty {
                    ConnectionLog.shared.info(.ice, "Filtered \(filtered.dropped.count) remote ICE candidate(s) from WebRTC (Native) answer")
                }
                ol_native_answer(engine, filtered.sdp)
            case .candidate(let line, let text):
                if let candidate = ICECandidateLine(text), !mediaRoute.keepsRemote(candidate) {
                    ConnectionLog.shared.info(.ice, "Dropped remote WebRTC (Native) ICE candidate (\(candidate.label)) outside chosen network")
                    continue
                }
                ol_native_ice(engine, UInt32(max(0, line)), text)
            }
        }
    }
    private func event(_ event: String, text: String, number: Int) {
        guard !stopped else { return }
        switch event {
        case "error":
            if stage == .login, canFallbackToHTTP, let currentBase = base,
               var comps = URLComponents(url: currentBase, resolvingAgainstBaseURL: false) {
                canFallbackToHTTP = false
                comps.scheme = "http"
                if let httpURL = comps.url {
                    ConnectionLog.shared.info(.lifecycle, "HTTPS port 443 unavailable, retrying over HTTP (\(httpURL.absoluteString))")
                    self.base = httpURL
                    login()
                    return
                }
            }
            if stage == .janus, !receivedFrame, !triedGLWebRTC, signaling.sessionID == nil {
                ConnectionLog.shared.info(.signaling, "Janus signaling unavailable (\(text)); trying GL.iNet Native WebRTC (/lws/ws)")
                openGLWebRTC()
                return
            }
            if stage == .glWebRTC, !receivedFrame, !triedJanus, glSignaling.clientID == nil {
                ConnectionLog.shared.info(.signaling, "GL.iNet Native WebRTC unavailable (\(text)); trying Janus (/janus/ws)")
                openJanus()
                return
            }
            fail(text)
        case "certificate":
            canFallbackToHTTP = false
            let parts = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { fail("The device certificate could not be read."); return }
            awaitingTrust = true
            ConnectionLog.shared.warning(.device, "Unverified certificate for \(parts[0])")
            onCertificate(Certificate(key: parts[0], sha256: parts[1], reason: parts[2]))
        case "http":
            guard stage == .login, let base else { return }
            canFallbackToHTTP = false
            stage = .idle
            guard (200...299).contains(number) else {
                fail(number == 401 || number == 403 ? "The username, password, or one-time code was rejected." : "Sign-in returned HTTP \(number)."); return
            }
            let parsed = NanoKVMCrypto.parseLoginResponse(Data(text.utf8))
            if !parsed.ok {
                fail(parsed.error ?? "The device rejected the sign-in.")
                return
            }
            isNanoKVM = parsed.isNanoKVM
            credentials = nil
            if let token = parsed.token, !token.isEmpty {
                ol_native_cookie(engine, base.absoluteString, token)
            }
            ConnectionLog.shared.info(.lifecycle, "Authenticated with \(base.host ?? base.absoluteString)\(isNanoKVM ? " (NanoKVM)" : "")")
            onAuthenticated()
            if isNanoKVM {
                openNanoStream()
                openHID()
                requestJSON(path: "api/vm/gpio", type: NanoKVMGpioRsp.self) { [weak self] res in
                    if case .success(let gpio) = res {
                        self?.telemetry.powerLED = gpio.pwr
                        self?.telemetry.hddLED = gpio.hdd
                        self?.onTelemetryChanged()
                    }
                }
            } else {
                openHID()
                stage = .probing
                started = Date()
                onStatus("Detecting video mode…")
                requestJSON(path: "api/system/get_config", type: KVMSystemGetConfigResult.self) { [weak self] res in
                    guard let self, !self.stopped, self.stage == .probing else { return }
                    switch res {
                    case .success(let r):
                        self.detectedVideoMode = r.config.videoMode
                        self.detectedOrientation = r.config.orientation
                        if r.config.videoMode == KVMVideoMode.nativeWebRTC {
                            self.openGLWebRTC()
                        } else {
                            self.openJanus()
                        }
                    case .failure:
                        self.openJanus()
                    }
                }
            }
        case "open":
            if telemetry.sessionConnectedAt == nil { telemetry.sessionConnectedAt = Date() }
            if isNanoKVM {
                nanoSocketOpenedAt = Date()
                lastMessage = Date()
                lastKeepalive = Date()
                ConnectionLog.shared.info(.signaling, "NanoKVM video signaling connected")
            } else if stage == .glWebRTC {
                lastMessage = Date()
                lastKeepalive = Date()
                ConnectionLog.shared.info(.signaling, "GL.iNet Native WebRTC signaling connected")
                performGLWebRTC(glSignaling.begin())
            } else {
                ConnectionLog.shared.info(.signaling, "Janus signaling connected")
                perform(signaling.begin())
            }
        case "ws":
            lastMessage = Date()
            if isNanoKVM {
                do { performNano(try nanoSignaling.receive(Data(text.utf8))) }
                catch { fail(error.localizedDescription) }
            } else if stage == .glWebRTC {
                do { performGLWebRTC(try glSignaling.receive(Data(text.utf8))) }
                catch { fail(error.localizedDescription) }
            } else {
                do { perform(try signaling.receive(Data(text.utf8))) }
                catch { fail(error.localizedDescription) }
            }
        case "local-offer":
            if isNanoKVM {
                performNano([nanoSignaling.offer(text)])
            } else if stage == .glWebRTC {
                performGLWebRTC(glSignaling.offer(text))
            }
        case "answer": perform([signaling.answer(text)])
        case "ice":
            if let candidate = ICECandidateLine(text), !mediaRoute.keepsLocal(candidate) {
                ConnectionLog.shared.info(.ice, "Dropped local ICE candidate (\(candidate.label)) outside chosen network")
                return
            }
            if isNanoKVM {
                performNano([nanoSignaling.localCandidate(line: number, sdp: text)])
            } else if stage == .glWebRTC {
                performGLWebRTC(glSignaling.localCandidate(line: number, sdp: text))
            } else {
                perform([signaling.candidate(line: number, sdp: text)])
            }
        case "frame":
            receivedFrame = true
            if telemetry.sessionConnectedAt == nil { telemetry.sessionConnectedAt = Date() }
            ConnectionLog.shared.info(.stream, "First WebRTC video frame received")
            onStatus(hidReady ? "Connected" : "Connected · View only")
            onFrame()
        case "hid-open":
            hidReady = true
            telemetry.hidLink = .connected
            lastPing = Date()
            if isNanoKVM {
                telemetry.hidUSBConnected = true
                send(NanoKVMHID.heartbeat)
            } else {
                lastPingSentAt = Date()
                ol_native_hid_text(engine, HIDFrame.ping)
            }
            applyCursor()
            ConnectionLog.shared.info(.hid, "HID WebSocket connected")
            if wakeDisplayOnConnect && !sentWakeOnConnect {
                sentWakeOnConnect = true
                if isNanoKVM {
                    for frame in nanoMouse.moveRelative(dx: 1, dy: 0) { send(frame) }
                    for frame in nanoMouse.moveRelative(dx: -1, dy: 0) { send(frame) }
                } else {
                    for frame in HIDFrame.mouseRelative(dx: 1, dy: 0) { send(frame) }
                    for frame in HIDFrame.mouseRelative(dx: -1, dy: 0) { send(frame) }
                }
                ConnectionLog.shared.info(.hid, "Sent wake move on connect")
            }
            if receivedFrame { onStatus("Connected") }
            onInputChanged()
            onTelemetryChanged()
        case "hid":
            let data = Data(text.utf8)
            if telemetry.applyWebSocketEvent(data), let sent = lastPingSentAt {
                telemetry.hidRoundTripMs = max(1, Int((Date().timeIntervalSince(sent) * 1000).rounded()))
                lastPingSentAt = nil
            }
            if let absolute = HIDState.mouseAbsolute(data), absolute != mouseAbsolute {
                mouseAbsolute = absolute
                lastPoint = nil; lastAbsolute = nil
                applyCursor()
                onInputChanged()
            }
            onTelemetryChanged()
        case "hid-closed":
            guard hidReady || base != nil else { return }
            hidReady = false
            telemetry.hidLink = .disconnected
            chordTracker.reset(); buttons.removeAll()
            ConnectionLog.shared.warning(.hid, "HID unavailable: \(text)")
            onNotice("Keyboard and mouse are unavailable: \(text)")
            if receivedFrame { onStatus("Connected · View only") }
            onInputChanged()
            onTelemetryChanged()
        case "stats":
            telemetry.applyNativeStatsJSON(Data(text.utf8))
            onTelemetryChanged()
        case "crop":
            onCropChanged()
        default: break
        }
    }

    // MARK: Keyboard and mouse

    func capture() { ol_native_focus(engine, 1) }
    func releaseCapture() { ol_native_focus(engine, 0) }

    func setMouseAbsolute(_ absolute: Bool) {
        guard mouseAbsolute != absolute else { return }
        mouseAbsolute = absolute
        lastPoint = nil; lastAbsolute = nil
        applyCursor()
        onInputChanged()
    }

    func updateCursorVisibility(_ show: Bool) {
        showRemoteCursor = show
        applyCursor()
    }

    func sendShortcut(_ names: [String]) {
        guard hidReady else { onNotice("Keyboard input is not connected."); return }
        if isNanoKVM {
            for name in names {
                if let frame = nanoKeyboard.keyDown(name) { send(frame) }
            }
            for name in names.reversed() {
                if let frame = nanoKeyboard.keyUp(name) { send(frame) }
            }
            return
        }
        for name in names { send(HIDFrame.key(name, pressed: true)) }
        for name in names.reversed() { send(HIDFrame.key(name, pressed: false)) }
    }

    private func releaseRemoteKeys() {
        let held = chordTracker.heldKeys
        chordTracker.clearHeldKeys()
        guard hidReady, engine != nil else {
            _ = nanoKeyboard.reset()
            return
        }
        if isNanoKVM {
            send(nanoKeyboard.reset())
            return
        }
        // KVMD ignores an empty key name, so release each held key explicitly.
        for key in held.reversed() { send(HIDFrame.key(key, pressed: false)) }
    }

    func releaseInputs() {
        scrollAccumulator.reset()
        let held = chordTracker.heldKeys
        chordTracker.reset()
        guard hidReady, engine != nil else {
            buttons.removeAll()
            _ = nanoKeyboard.reset()
            _ = nanoMouse.reset(isAbsolute: mouseAbsolute)
            return
        }
        if isNanoKVM {
            send(nanoKeyboard.reset())
            send(nanoMouse.reset(isAbsolute: mouseAbsolute))
            buttons.removeAll()
            return
        }
        // KVMD ignores an empty key name, so release each held key explicitly.
        for key in held.reversed() { send(HIDFrame.key(key, pressed: false)) }
        for button in buttons { send(HIDFrame.mouseButton(button, pressed: false)) }
        buttons.removeAll()
    }

    private func send(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { ol_native_hid_send(engine, $0.baseAddress, Int32($0.count)) }
    }

    private func applyCursor() {
        // The remote cursor is part of the video; hide the local one in relative mode or when hidden.
        let hide = (hidReady && !mouseAbsolute) || !showRemoteCursor
        ol_native_cursor(engine, hide ? "none" : "default")
    }

    private func input(_ kind: Int, _ code: Int, _ x: Double, _ y: Double) {
        guard !stopped else { return }
        switch kind {
        case OL_INPUT_FOCUS_IN:
            captured = true; onInputChanged()
        case OL_INPUT_FOCUS_OUT:
            releaseInputs()
            captured = false; onInputChanged()
        case OL_INPUT_KEY_DOWN:
            guard let name = HIDKeyMap.code(hardwareKeycode: code) else { return }
            switch chordTracker.keyDown(name) {
            case .ignore:
                return
            case .toggleFullscreen:
                releaseRemoteKeys()
                onToggleFullscreen()
                return
            case .forward:
                guard hidReady, keyboardControlEnabled else { return }
                if isNanoKVM {
                    if let frame = nanoKeyboard.keyDown(name) { send(frame) }
                } else {
                    send(HIDFrame.key(name, pressed: true))
                }
            }
        case OL_INPUT_KEY_UP:
            guard let name = HIDKeyMap.code(hardwareKeycode: code) else { return }
            switch chordTracker.keyUp(name) {
            case .ignore:
                return
            case .forward(let shouldRelease):
                if hidReady, keyboardControlEnabled {
                    if isNanoKVM {
                        if let frame = nanoKeyboard.keyUp(name) { send(frame) }
                    } else {
                        send(HIDFrame.key(name, pressed: false))
                    }
                }
                if shouldRelease { releaseCapture() }
            }
        case OL_INPUT_BUTTON_DOWN, OL_INPUT_BUTTON_UP:
            guard hidReady, mouseControlEnabled, let name = HIDFrame.buttonName(gdkButton: code) else { return }
            let down = kind == OL_INPUT_BUTTON_DOWN
            if down {
                move(x, y, force: true)
                buttons.insert(name)
            } else if buttons.remove(name) == nil { return }
            if isNanoKVM {
                if let frame = nanoMouse.button(name, pressed: down, isAbsolute: mouseAbsolute) { send(frame) }
            } else {
                send(HIDFrame.mouseButton(name, pressed: down))
            }
        case OL_INPUT_MOTION:
            guard hidReady, mouseControlEnabled else { return }
            move(x, y, force: false)
        case OL_INPUT_SCROLL:
            guard hidReady, mouseControlEnabled else { return }
            var tx = x, ty = -y
            if reverseScrolling == "VERTICAL" || reverseScrolling == "BOTH" { ty = -ty }
            if reverseScrolling == "HORIZONTAL" || reverseScrolling == "BOTH" { tx = -tx }
            if let delta = scrollAccumulator.add(deltaX: tx, deltaY: ty, isPrecise: true) {
                if isNanoKVM {
                    send(nanoMouse.wheel(dy: delta.dy, isAbsolute: mouseAbsolute))
                } else {
                    send(HIDFrame.wheel(dx: delta.dx, dy: delta.dy))
                }
            }
        default: break
        }
    }

    private func move(_ x: Double, _ y: Double, force: Bool) {
        if mouseAbsolute {
            var width = 0.0, height = 0.0, videoWidth = 0.0, videoHeight = 0.0
            ol_native_geometry(engine, &width, &height, &videoWidth, &videoHeight)
            guard let point = VideoGeometry.absolute(x: x, y: y, widgetWidth: width, widgetHeight: height,
                                                     videoWidth: videoWidth, videoHeight: videoHeight,
                                                     crop: activeCropRect) else { return }
            if !force, let last = lastAbsolute, last == point { return }
            lastAbsolute = point
            if isNanoKVM {
                send(nanoMouse.moveAbsolute(kvmdX: point.x, kvmdY: point.y))
            } else {
                send(HIDFrame.mouseMove(x: point.x, y: point.y))
            }
        } else {
            defer { lastPoint = (x, y) }
            guard let last = lastPoint else { return }
            let dx = Int(((x - last.x) * relativeSensitivity).rounded())
            let dy = Int(((y - last.y) * relativeSensitivity).rounded())
            if isNanoKVM {
                for frame in nanoMouse.moveRelative(dx: dx, dy: dy) { send(frame) }
            } else {
                for frame in HIDFrame.mouseRelative(dx: dx, dy: dy) { send(frame) }
            }
        }
    }

    // MARK: Screenshot & VAAPI Recording

    enum CaptureError: LocalizedError {
        case failed(String)
        var errorDescription: String? { if case .failed(let msg) = self { return msg }; return nil }
    }

    static func probeVAAPI(preferredDevice: String = "") -> VAAPIProbeStatus {
        guard let raw = ol_vaapi_probe(preferredDevice) else { return VAAPIProbeStatus() }
        let json = String(cString: raw)
        g_free(raw)
        return (try? JSONDecoder().decode(VAAPIProbeStatus.self, from: Data(json.utf8))) ?? VAAPIProbeStatus()
    }

    func saveScreenshot(to url: URL) throws {
        guard let engine else { throw CaptureError.failed("No active video session.") }
        var errPtr: UnsafeMutablePointer<CChar>?
        let ok = ol_native_screenshot(engine, url.path, &errPtr)
        if ok == 0 {
            let msg = errPtr.map { String(cString: $0) } ?? "Screenshot failed."
            if let errPtr { g_free(errPtr) }
            throw CaptureError.failed(msg)
        }
        ConnectionLog.shared.info(.stream, "Saved screenshot \(url.lastPathComponent)")
    }

    func startRecording(to url: URL, codec: RecordingVideoCodec, vaapiDevice: String = "") throws -> String {
        guard let engine else { throw CaptureError.failed("No active video session.") }
        var backendPtr: UnsafeMutablePointer<CChar>?
        var errPtr: UnsafeMutablePointer<CChar>?
        let ok = ol_native_record_start(engine, url.path, codec == .hevc ? 1 : 0, vaapiDevice, &backendPtr, &errPtr)
        if ok == 0 {
            let msg = errPtr.map { String(cString: $0) } ?? "Could not start recording."
            if let errPtr { g_free(errPtr) }
            if let backendPtr { g_free(backendPtr) }
            throw CaptureError.failed(msg)
        }
        let backend = backendPtr.map { String(cString: $0) } ?? "VAAPI"
        if let backendPtr { g_free(backendPtr) }
        ConnectionLog.shared.info(.stream, "Started recording \(url.lastPathComponent) (\(backend))")
        return backend
    }

    func stopRecording() throws -> (duration: Double, frames: Int) {
        guard let engine else { throw CaptureError.failed("No active video session.") }
        var duration = 0.0
        var frames: Int32 = 0
        var errPtr: UnsafeMutablePointer<CChar>?
        let ok = ol_native_record_stop(engine, &duration, &frames, &errPtr)
        if ok == 0 {
            let msg = errPtr.map { String(cString: $0) } ?? "Recording failed to finalize."
            if let errPtr { g_free(errPtr) }
            throw CaptureError.failed(msg)
        }
        ConnectionLog.shared.info(.stream, "Finished recording (\(Int(frames)) frames, \(String(format: "%.1fs", duration)))")
        return (duration, Int(frames))
    }

    // MARK: Authenticated Device HTTP API

    func requestData(
        method: String = "GET",
        path: String,
        query: [(String, String)] = [],
        contentType: String? = nil,
        body: Data? = nil,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        guard !stopped, let engine, let base else {
            completion(.failure(CaptureError.failed("Not connected to a device.")))
            return
        }
        let url = KVMAPIEndpoint.url(base, path: path, query: query)
        let box = Unmanaged.passRetained(HTTPCompletionBox { status, data, error in
            if let error {
                completion(.failure(CaptureError.failed(error)))
                return
            }
            guard (200...299).contains(status) else {
                let message = KVMAPIEndpoint.extractErrorMessage(data, status: status)
                completion(.failure(CaptureError.failed(message)))
                return
            }
            completion(.success(data))
        }).toOpaque()

        let cb: OLNativeHTTPResponse = { status, ptr, len, errPtr, ctx in
            let handler = Unmanaged<HTTPCompletionBox>.fromOpaque(ctx!).takeRetainedValue()
            let data = (ptr != nil && len > 0) ? Data(bytes: ptr!, count: Int(len)) : Data()
            let err = errPtr.map { String(cString: $0) }
            handler.run(Int(status), data, err)
        }

        if let body, !body.isEmpty {
            body.withUnsafeBytes { raw in
                let basePtr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                ol_native_request(engine, method, url.absoluteString, contentType, basePtr, Int32(body.count), cb, box)
            }
        } else {
            ol_native_request(engine, method, url.absoluteString, contentType, nil, 0, cb, box)
        }
    }

    func requestJSON<T: Decodable>(
        method: String = "GET",
        path: String,
        query: [(String, String)] = [],
        contentType: String? = nil,
        body: Data? = nil,
        type: T.Type,
        completion: @escaping (Result<T, Error>) -> Void
    ) {
        requestData(method: method, path: path, query: query, contentType: contentType, body: body) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let data):
                do {
                    let wrapped = try JSONDecoder().decode(KVMResponse<T>.self, from: data)
                    completion(.success(wrapped.result))
                } catch {
                    if let nano = try? JSONDecoder().decode(NanoKVMResponse<T>.self, from: data),
                       nano.code == 0, let result = nano.data {
                        completion(.success(result))
                    } else if let direct = try? JSONDecoder().decode(T.self, from: data) {
                        completion(.success(direct))
                    } else {
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    func requestEmpty(
        method: String = "POST",
        path: String,
        query: [(String, String)] = [],
        contentType: String? = "application/x-www-form-urlencoded",
        body: Data? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        requestData(method: method, path: path, query: query, contentType: contentType, body: body) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success: completion(.success(()))
            }
        }
    }

    func sendRemoteText(
        _ text: String,
        keymap: String,
        slow: Bool = false,
        delay: Double = 0.02,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard !stopped else {
            completion(.failure(CaptureError.failed("Not connected to a device.")))
            return
        }
        let parts = RemotePasteChunker.parts(of: text)
        guard !parts.isEmpty else {
            completion(.success(()))
            return
        }
        let generation = pasteGeneration
        func sendPart(at index: Int) {
            guard !self.stopped, self.pasteGeneration == generation else {
                completion(.failure(CaptureError.failed("Disconnected before remote paste finished.")))
                return
            }
            guard index < parts.count else {
                completion(.success(()))
                return
            }
            let part = parts[index]
            if self.isNanoKVM {
                let lang = NanoKVMMapper.pasteLanguage(forKeymap: keymap)
                let body = (try? JSONSerialization.data(withJSONObject: ["content": part, "langue": lang])) ?? Data()
                self.requestEmpty(path: "api/hid/paste", contentType: "application/json", body: body) { [weak self] res in
                    guard let self else { return }
                    switch res {
                    case .success: sendPart(at: index + 1)
                    case .failure(let err): completion(.failure(err))
                    }
                }
                return
            }
            var query = RemotePasteChunker.queryItems(keymap: keymap, limit: 0)
            query.append(("slow", slow ? "true" : "false"))
            if slow {
                query.append(("delay", String(format: "%.3f", delay)))
            }
            self.requestEmpty(
                path: "api/hid/print",
                query: query,
                contentType: "text/plain; charset=utf-8",
                body: Data(part.utf8)
            ) { [weak self] res in
                guard let self else { return }
                switch res {
                case .success: sendPart(at: index + 1)
                case .failure(let err): completion(.failure(err))
                }
            }
        }
        sendPart(at: 0)
    }

    static func runGLWebRTCOfferSmokeTest(completion: @escaping (Bool, String?) -> Void) {
        final class OfferBox {
            var finished = false
            var timer: UInt32 = 0
            var engine: OpaquePointer?
            var sig = GLWebRTCSignaling(orientation: 0, pageID: "SmokeTestPageID")
            let completion: (Bool, String?) -> Void
            init(_ completion: @escaping (Bool, String?) -> Void) { self.completion = completion }
            @discardableResult
            func finish(passed: Bool, error: String?) -> Bool {
                guard !finished else { return false }
                finished = true
                if timer != 0 { g_source_remove(timer); timer = 0 }
                if let engine { ol_native_close(engine); self.engine = nil }
                completion(passed, error)
                return true
            }
        }
        let box = OfferBox(completion)
        _ = try? box.sig.receive(Data(#"{"type":"id","id":"smoke-client-1"}"#.utf8))
        let ptr = Unmanaged.passRetained(box).toOpaque()
        guard let engine = ol_native_new({ event, text, _, ctx in
            let b = Unmanaged<OfferBox>.fromOpaque(ctx!).takeUnretainedValue()
            let ev = String(cString: event!)
            let txt = String(cString: text!)
            if ev == "local-offer" {
                let hasVideo = txt.contains("m=video")
                let hasH264 = txt.contains("H264/90000")
                let hasPacketization = txt.contains("packetization-mode=1")
                let hasProfile = txt.contains("profile-level-id=42e01f")
                let hasRecvOnly = txt.contains("a=recvonly")
                let hasMid = txt.contains("a=mid:")
                let offerActions = b.sig.offer(txt)
                var validIce = false
                if case .send = offerActions.first {
                    _ = try? b.sig.receive(Data(#"{"type":"answer","sdp":"v=0\r\n"}"#.utf8))
                    if case .send(let iceJSON) = b.sig.localCandidate(line: 0, sdp: "candidate:1 1 UDP 1 10.89.1.232 50000 typ host").first,
                       let obj = try? JSONSerialization.jsonObject(with: Data(iceJSON.utf8)) as? [String: Any],
                       let mid = obj["sdpMid"] as? String, !mid.isEmpty {
                        validIce = (obj["id"] as? String == "smoke-client-1")
                    }
                }
                let didFinish: Bool
                if hasVideo && hasH264 && hasPacketization && hasProfile && hasRecvOnly && hasMid && validIce {
                    didFinish = b.finish(passed: true, error: nil)
                } else {
                    didFinish = b.finish(passed: false, error: "Offer missing expected attributes (video=\(hasVideo), h264=\(hasH264), pkt=\(hasPacketization), profile=\(hasProfile), recvonly=\(hasRecvOnly), mid=\(hasMid), ice=\(validIce))")
                }
                if didFinish { Unmanaged<OfferBox>.fromOpaque(ctx!).release() }
            } else if ev == "error" {
                if b.finish(passed: false, error: txt) {
                    Unmanaged<OfferBox>.fromOpaque(ctx!).release()
                }
            }
        }, ptr) else {
            Unmanaged<OfferBox>.fromOpaque(ptr).release()
            completion(false, "Could not create OLNative")
            return
        }
        box.engine = engine
        box.timer = g_timeout_add(5000, { ctx in
            let b = Unmanaged<OfferBox>.fromOpaque(ctx!).takeUnretainedValue()
            if b.finish(passed: false, error: "Timed out waiting for local-offer") {
                Unmanaged<OfferBox>.fromOpaque(ctx!).release()
            }
            return 0
        }, ptr)
        ol_native_create_offer(engine, nil)
    }
}
