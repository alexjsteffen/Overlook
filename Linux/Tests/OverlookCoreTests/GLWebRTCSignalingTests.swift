import Foundation
import XCTest
@testable import OverlookCore

final class GLWebRTCSignalingTests: XCTestCase {
    func testWebsocketURLBuilding() throws {
        let sig = GLWebRTCSignaling(orientation: 90, pageID: "PageId123456789012345")
        let httpsBase = try DeviceAddress.parse("https://10.89.0.30/proxy/")
        let wssURL = sig.websocketURL(base: httpsBase, authToken: "tok123")
        XCTAssertEqual(wssURL.scheme, "wss")
        XCTAssertEqual(wssURL.host, "10.89.0.30")
        XCTAssertEqual(wssURL.path, "/proxy/lws/ws")
        let wssComps = try XCTUnwrap(URLComponents(url: wssURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(wssComps.queryItems, [
            URLQueryItem(name: "page_id", value: "PageId123456789012345"),
            URLQueryItem(name: "auth_token", value: "tok123")
        ])

        let httpBase = try DeviceAddress.parse("http://192.168.1.50:8080")
        let wsURL = sig.websocketURL(base: httpBase)
        XCTAssertEqual(wsURL.scheme, "ws")
        XCTAssertEqual(wsURL.port, 8080)
        XCTAssertEqual(wsURL.path, "/lws/ws")
        let wsComps = try XCTUnwrap(URLComponents(url: wsURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(wsComps.queryItems, [
            URLQueryItem(name: "page_id", value: "PageId123456789012345")
        ])
    }

    func testSignalingLifecycleAndCandidateBuffering() throws {
        var sig = GLWebRTCSignaling(orientation: 180, pageID: "PageTestID")
        let beginActions = sig.begin()
        XCTAssertEqual(beginActions.count, 1)
        if case .send(let createJSON) = beginActions[0] {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(createJSON.utf8)) as? [String: Any])
            XCTAssertEqual(obj["type"] as? String, "create")
            XCTAssertEqual(obj["orientation"] as? Int, 180)
            XCTAssertEqual(obj["channel"] as? String, "video")
        } else {
            XCTFail("Expected .send for create")
        }

        XCTAssertTrue(sig.ping().isEmpty)

        let idActions = try sig.receive(Data(#"{"type":"id","id":"2359cee000000002"}"#.utf8))
        XCTAssertEqual(idActions, [.createOffer(stunServer: "stun:stun.l.google.com:19302")])
        XCTAssertEqual(sig.clientID, "2359cee000000002")

        let sampleOffer = [
            "v=0",
            "o=- 1 2 IN IP4 127.0.0.1",
            "s=-",
            "m=video 9 UDP/TLS/RTP/SAVPF 96",
            "a=mid:video0",
            "a=recvonly",
            ""
        ].joined(separator: "\r\n")
        let offerActions = sig.offer(sampleOffer)
        XCTAssertEqual(offerActions.count, 1)
        if case .send(let offerJSON) = offerActions[0] {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(offerJSON.utf8)) as? [String: Any])
            XCTAssertEqual(obj["type"] as? String, "offer")
            XCTAssertEqual(obj["id"] as? String, "2359cee000000002")
            XCTAssertEqual(obj["sdp"] as? String, sampleOffer)
        } else {
            XCTFail("Expected .send for offer")
        }

        // Candidates arriving before answer are buffered, and empty/end-of-candidates are skipped.
        XCTAssertTrue(sig.localCandidate(line: 0, sdp: "a=end-of-candidates").isEmpty)
        XCTAssertTrue(sig.localCandidate(line: 0, sdp: "   ").isEmpty)
        XCTAssertTrue(sig.localCandidate(line: 0, sdp: "a=candidate:1 1 UDP 2130706431 10.89.1.232 50000 typ host").isEmpty)

        XCTAssertTrue(try sig.receive(Data(#"{"type":"ice","candidate":"end-of-candidates","sdpMLineIndex":0}"#.utf8)).isEmpty)
        XCTAssertTrue(try sig.receive(Data(#"{"type":"ice","candidate":"a=candidate:2 1 UDP 2130706431 10.89.0.30 50001 typ host","sdpMLineIndex":0}"#.utf8)).isEmpty)

        // Answer flushes buffered remote and local candidates in order with parsed sdpMid.
        let answerActions = try sig.receive(Data(#"{"type":"answer","sdp":"v=0\r\na=sendonly\r\n"}"#.utf8))
        XCTAssertTrue(sig.remoteDescriptionSet)
        XCTAssertEqual(answerActions.count, 3)
        XCTAssertEqual(answerActions[0], .answer("v=0\r\na=sendonly\r\n"))
        XCTAssertEqual(answerActions[1], .candidate(0, "candidate:2 1 UDP 2130706431 10.89.0.30 50001 typ host"))
        if case .send(let flushedLocalJSON) = answerActions[2] {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(flushedLocalJSON.utf8)) as? [String: Any])
            XCTAssertEqual(obj["type"] as? String, "ice")
            XCTAssertEqual(obj["id"] as? String, "2359cee000000002")
            XCTAssertEqual(obj["candidate"] as? String, "candidate:1 1 UDP 2130706431 10.89.1.232 50000 typ host")
            XCTAssertEqual(obj["sdpMid"] as? String, "video0")
            XCTAssertEqual(obj["sdpMLineIndex"] as? Int, 0)
        } else {
            XCTFail("Expected .send for flushed local ICE candidate")
        }

        // Post-answer trickle ICE emits immediately.
        let trickleRemote = try sig.receive(Data(#"{"type":"ice","candidate":"candidate:3 1 UDP 1 10.89.0.30 50002 typ host","sdpMLineIndex":"0"}"#.utf8))
        XCTAssertEqual(trickleRemote, [.candidate(0, "candidate:3 1 UDP 1 10.89.0.30 50002 typ host")])

        let trickleLocal = sig.localCandidate(line: 0, sdp: "candidate:4 1 UDP 1 10.89.1.232 50003 typ host")
        XCTAssertEqual(trickleLocal.count, 1)
        if case .send(let iceJSON) = trickleLocal[0] {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(iceJSON.utf8)) as? [String: Any])
            XCTAssertEqual(obj["sdpMid"] as? String, "video0")
            XCTAssertEqual(obj["candidate"] as? String, "candidate:4 1 UDP 1 10.89.1.232 50003 typ host")
        } else {
            XCTFail("Expected .send for post-answer local ICE candidate")
        }

        // Ping includes clientID.
        let pingActions = sig.ping()
        XCTAssertEqual(pingActions.count, 1)
        if case .send(let pingJSON) = pingActions[0] {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pingJSON.utf8)) as? [String: Any])
            XCTAssertEqual(obj["type"] as? String, "ping")
            XCTAssertEqual(obj["id"] as? String, "2359cee000000002")
        } else {
            XCTFail("Expected .send for ping")
        }

        // Error payloads throw Failure.protocolError.
        XCTAssertThrowsError(try sig.receive(Data(#"{"type":"error","msg":"session limit reached"}"#.utf8))) { err in
            XCTAssertEqual(err as? GLWebRTCSignaling.Failure, .protocolError("session limit reached"))
        }
        XCTAssertThrowsError(try sig.receive(Data("not json".utf8)))
    }
}
