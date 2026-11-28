import Foundation

/// GL.iNet Native WebRTC (`gl_webrtc` / `webrtc_client` on `/lws/ws`) signaling state machine.
public struct GLWebRTCSignaling: Sendable {
    public enum Action: Equatable, Sendable {
        case send(String)
        case createOffer(stunServer: String?)
        case answer(String)
        case candidate(Int, String)
    }

    public enum Failure: LocalizedError, Equatable, Sendable {
        case protocolError(String)

        public var errorDescription: String? {
            switch self {
            case .protocolError(let text): return text
            }
        }
    }

    public private(set) var pageID: String
    public private(set) var clientID: String?
    public private(set) var orientation: Int
    public private(set) var remoteDescriptionSet = false

    private var midByMLineIndex: [Int: String] = [:]
    private var pendingRemoteCandidates: [(Int, String)] = []
    private var pendingLocalCandidates: [(Int, String)] = []

    public init(orientation: Int = 0, pageID: String = GLWebRTCSignaling.makePageID()) {
        self.orientation = orientation
        self.pageID = pageID
    }

    public mutating func reset(orientation: Int? = nil, regeneratePageID: Bool = false) {
        if let orientation {
            self.orientation = orientation
        }
        if regeneratePageID {
            self.pageID = Self.makePageID()
        }
        clientID = nil
        remoteDescriptionSet = false
        midByMLineIndex.removeAll()
        pendingRemoteCandidates.removeAll()
        pendingLocalCandidates.removeAll()
    }

    public static func makePageID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(21))
    }

    public func websocketURL(base: URL, authToken: String? = nil) -> URL {
        let endpoint = KVMRequest.endpoint(base, path: "lws/ws", websocket: true)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return endpoint
        }
        var items = [URLQueryItem(name: "page_id", value: pageID)]
        if let authToken, !authToken.isEmpty {
            items.append(URLQueryItem(name: "auth_token", value: authToken))
        }
        components.queryItems = items
        return components.url ?? endpoint
    }

    public func begin() -> [Action] {
        [
            .send(Self.encodeJSON([
                "type": "create",
                "orientation": orientation,
                "channel": "video"
            ]))
        ]
    }

    public mutating func receive(_ data: Data) throws -> [Action] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure.protocolError("Invalid GL.iNet WebRTC message")
        }
        guard let type = object["type"] as? String, !type.isEmpty else {
            return []
        }

        switch type {
        case "id":
            let parsedID: String?
            if let s = object["id"] as? String, !s.isEmpty {
                parsedID = s
            } else if let n = object["id"] as? Int64 {
                parsedID = String(n)
            } else if let n = object["id"] as? Int {
                parsedID = String(n)
            } else {
                parsedID = nil
            }
            guard let id = parsedID, !id.isEmpty else {
                throw Failure.protocolError("GL.iNet WebRTC did not return a client ID")
            }
            clientID = id
            return [.createOffer(stunServer: "stun:stun.l.google.com:19302")]

        case "answer":
            guard let sdp = object["sdp"] as? String, !sdp.isEmpty else {
                return []
            }
            remoteDescriptionSet = true
            var actions: [Action] = [.answer(sdp)]
            for (line, cand) in pendingRemoteCandidates {
                actions.append(.candidate(line, cand))
            }
            pendingRemoteCandidates.removeAll()
            for (line, cand) in pendingLocalCandidates {
                actions.append(.send(encodeIce(line: line, sdp: cand)))
            }
            pendingLocalCandidates.removeAll()
            return actions

        case "ice":
            guard let rawCand = object["candidate"] as? String,
                  let cleaned = Self.cleanCandidate(rawCand) else {
                return []
            }
            let rawLine: Int
            if let intLine = object["sdpMLineIndex"] as? Int {
                rawLine = intLine
            } else if let strLine = object["sdpMLineIndex"] as? String, let parsed = Int(strLine) {
                rawLine = parsed
            } else {
                rawLine = 0
            }
            let line = max(0, rawLine)
            if remoteDescriptionSet {
                return [.candidate(line, cleaned)]
            } else {
                pendingRemoteCandidates.append((line, cleaned))
                return []
            }

        case "error":
            let message = [
                object["msg"] as? String,
                object["message"] as? String,
                object["error"] as? String
            ].compactMap { $0 }.first { !$0.isEmpty }
            throw Failure.protocolError(message ?? "GL.iNet WebRTC signaling error")

        default:
            return []
        }
    }

    public mutating func offer(_ sdp: String) -> [Action] {
        parseMediaSections(from: sdp)
        var payload: [String: Any] = [
            "type": "offer",
            "sdp": sdp
        ]
        if let clientID {
            payload["id"] = clientID
        }
        return [.send(Self.encodeJSON(payload))]
    }

    public mutating func localCandidate(line: Int, sdp: String) -> [Action] {
        guard let cleaned = Self.cleanCandidate(sdp) else {
            return []
        }
        let clampedLine = max(0, line)
        guard remoteDescriptionSet else {
            pendingLocalCandidates.append((clampedLine, cleaned))
            return []
        }
        return [.send(encodeIce(line: clampedLine, sdp: cleaned))]
    }

    public func ping() -> [Action] {
        guard let clientID else { return [] }
        return [
            .send(Self.encodeJSON([
                "type": "ping",
                "id": clientID
            ]))
        ]
    }

    private mutating func parseMediaSections(from sdp: String) {
        midByMLineIndex.removeAll()
        var sectionIndex = -1
        for rawLine in sdp.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("m=") {
                sectionIndex += 1
            } else if line.hasPrefix("a=mid:"), sectionIndex >= 0 {
                let mid = String(line.dropFirst("a=mid:".count))
                if !mid.isEmpty {
                    midByMLineIndex[sectionIndex] = mid
                }
            }
        }
    }

    private func encodeIce(line: Int, sdp: String) -> String {
        var payload: [String: Any] = [
            "type": "ice",
            "candidate": sdp,
            "sdpMid": midByMLineIndex[line] ?? String(line),
            "sdpMLineIndex": line
        ]
        if let clientID {
            payload["id"] = clientID
        }
        return Self.encodeJSON(payload)
    }

    private static func cleanCandidate(_ candidate: String) -> String? {
        var text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("a=") {
            text.removeFirst(2)
        }
        if text.isEmpty || text == "end-of-candidates" {
            return nil
        }
        return text
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
