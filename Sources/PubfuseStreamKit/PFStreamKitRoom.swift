#if os(iOS)
import AVFoundation
import Combine
import Foundation
import SwiftUI
import UIKit
import WebRTC

// Pubfuse Stream Kit for iOS. How it connects:
//  - one peer connection sends: the client offers, the server answers (camera and microphone)
//  - one peer connection receives: the server offers, the client answers (stream id = identity, track id = SID)
//  - signaling is JSON over a WebSocket at the `url` your token response contains

/// Track/participant info (JSON from the SFU).
public struct PFStreamKitTrackInfo: Codable, Hashable, Sendable {
    public var sid: String
    public var cid: String?
    public var kind: String
    public var source: String
    public var muted: Bool
    public var participant: String?
    public var mimeType: String?
}

public struct PFStreamKitParticipant: Codable, Hashable, Sendable, Identifiable {
    public var identity: String
    public var name: String?
    public var metadata: String?
    public var kind: String
    public var joinedAt: String
    public var tracks: [PFStreamKitTrackInfo]
    public var canPublish: Bool
    public var canSubscribe: Bool?
    public var canPublishData: Bool?
    public var id: String { identity }
}

/// One entry of a `speakersChanged` message.
public struct PFStreamKitSpeaker: Codable, Hashable, Sendable {
    public var identity: String
    public var level: Double?
    public var active: Bool?
}

/// One entry of a `connectionQuality` message.
public struct PFStreamKitQuality: Codable, Hashable, Sendable {
    public var identity: String
    public var quality: String
    public var uplinkLoss: Double?
    public var downlinkLoss: Double?
}

/// A `data` message from another participant (or the server).
public struct PFStreamKitData: Sendable {
    public let from: String?
    public let topic: String?
    /// The raw JSON of the payload (object, string, or other value).
    public let payload: Data
}

struct PFStreamKitICE: Codable {
    let urls: [String]
    let username: String?
    let credential: String?
}

struct PFStreamKitCandidate: Codable {
    let candidate: String
    let sdpMid: String?
    let sdpMLineIndex: Int32?
}

/// Capture + encode preset the server sends on join.
public struct PFStreamKitPublishPreset: Codable, Sendable {
    public var quality: String?
    public var width: Int?
    public var height: Int?
    public var fps: Int?
    public var maxBitrate: Int?
    public var audioBitrate: Int?
}

struct PFStreamKitMessage: Codable {
    var type: String
    var target: String?
    var sdp: String?
    var candidate: PFStreamKitCandidate?
    var track: PFStreamKitTrackInfo?
    var participant: PFStreamKitParticipant?
    var participants: [PFStreamKitParticipant]?
    var iceServers: [PFStreamKitICE]?
    var sid: String?
    var muted: Bool?
    var topic: String?
    var from: String?
    var room: String?
    var reason: String?
    var error: String?
    var forceRelay: Bool?
    var publish: PFStreamKitPublishPreset?
    var metadata: String?
    var speakers: [PFStreamKitSpeaker]?
    var quality: [PFStreamKitQuality]?
    var destinationIdentities: [String]?
}

/// The video track type Stream Kit renders (WebRTC's RTCVideoTrack), so apps don't need to import WebRTC.
public typealias PFStreamKitVideoTrack = RTCVideoTrack

/// A remote video track bound to a participant.
public struct PFStreamKitRemoteVideo: Identifiable {
    public let id: String // track SID
    public let identity: String
    public let source: String
    public let track: RTCVideoTrack
}

@MainActor
public final class PFStreamKitRoom: NSObject, ObservableObject {
    @Published public private(set) var state: String = "idle" // idle | connecting | connected | disconnected | error
    @Published public private(set) var participants: [PFStreamKitParticipant] = []
    @Published public private(set) var remoteVideos: [PFStreamKitRemoteVideo] = []
    @Published public private(set) var localVideoTrack: RTCVideoTrack?
    @Published public private(set) var micMuted = false
    @Published public private(set) var cameraMuted = false
    @Published public private(set) var lastError: String?
    public private(set) var selfIdentity: String?
    public private(set) var roomName: String?
    @Published public private(set) var roomMetadata: String?
    @Published public private(set) var activeSpeakers: [String] = []
    @Published public private(set) var connectionQuality: [String: String] = [:] // identity → excellent | good | poor | lost
    @Published public private(set) var canPublish = false
    /// True while the server has muted our mic/camera; our own unmute is refused until it clears.
    @Published public private(set) var micServerMuted = false
    @Published public private(set) var cameraServerMuted = false
    /// Room data messages (chat-like signals, reactions, custom app events).
    public let dataReceived = PassthroughSubject<PFStreamKitData, Never>()
    /// Fires when the server flips our publish permission (co-host approved / removed).
    public let publishPermissionChanged = PassthroughSubject<Bool, Never>()

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private var ws: URLSessionWebSocketTask?
    private var pub: RTCPeerConnection?
    private var sub: RTCPeerConnection?
    private var iceServers: [RTCIceServer] = []
    private var forceRelay = false
    /// Capture and encode settings sent by the server; nil means 720p30.
    public private(set) var publishPreset: PFStreamKitPublishPreset?
    private var capturer: RTCCameraVideoCapturer?
    private var rotationFixer: PFCameraRotationFixer?
    private var localAudio: RTCAudioTrack?
    private var localSids: [String: String] = [:] // cid → sid
    private var usingFrontCamera = true
    private var pingTimer: Timer?
    /// True when we left on purpose or the server told us to leave; such a disconnect is not retried.
    public private(set) var closedByUser = false
    private var pendingCandidates: [String: [RTCIceCandidate]] = [:] // target → waiting for remote SDP

    public override init() { super.init() }

    /// Connect with the `url` and `token` your server got from Stream Kit.
    public func connect(serverUrl: String, token: String) {
        if let old = ws { // never keep two connections
            ws = nil
            teardown()
            old.cancel(with: .normalClosure, reason: nil)
        }
        closedByUser = false
        state = "connecting"
        let sep = serverUrl.contains("?") ? "&" : "?"
        let enc = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        guard let url = URL(string: "\(serverUrl)\(sep)access_token=\(enc)") else {
            state = "error"; lastError = "Invalid server URL"; return
        }
        let task = URLSession.shared.webSocketTask(with: url)
        ws = task
        task.resume()
        receive(on: task)
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.send(PFStreamKitMessage(type: "ping")) }
        }
    }

    /// Connect and wait until the room is joined. Throws on failure or timeout.
    public func join(serverUrl: String, token: String, publish: Bool, timeout: TimeInterval = 10) async throws {
        Self.configureAudio(publishing: publish)
        connect(serverUrl: serverUrl, token: token)
        let deadline = Date().addingTimeInterval(timeout)
        while state == "connecting" && Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        guard state == "connected" else {
            let reason = lastError ?? "Could not join the Stream Kit room"
            disconnect()
            throw NSError(domain: "PFStreamKit", code: -1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        if publish { try await enableCameraAndMicrophone() }
    }

    private static func configureAudio(publishing: Bool) {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        if publishing {
            try? session.setCategory(AVAudioSession.Category.playAndRecord.rawValue, with: [.defaultToSpeaker, .allowBluetooth])
            try? session.setMode(AVAudioSession.Mode.videoChat.rawValue)
        } else {
            try? session.setCategory(AVAudioSession.Category.playback.rawValue, with: [])
            try? session.setMode(AVAudioSession.Mode.moviePlayback.rawValue)
        }
        try? session.setActive(true)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                // A late answer from an earlier connection must not touch the current one.
                guard let self, self.ws === task else { return }
                switch result {
                case .failure(let err):
                    if !self.closedByUser { self.state = "disconnected"; self.lastError = err.localizedDescription }
                    self.teardown()
                case .success(let msg):
                    var data: Data?
                    switch msg {
                    case .string(let s): data = s.data(using: .utf8)
                    case .data(let d): data = d
                    @unknown default: data = nil
                    }
                    if let data {
                        if let m = try? JSONDecoder().decode(PFStreamKitMessage.self, from: data), m.type != "data" {
                            self.handle(m)
                        } else {
                            self.handleRaw(data)
                        }
                    }
                    self.receive(on: task)
                }
            }
        }
    }

    private func send(_ m: PFStreamKitMessage) {
        guard let data = try? JSONEncoder().encode(m), let s = String(data: data, encoding: .utf8) else { return }
        ws?.send(.string(s)) { _ in }
    }

    private func makePC() -> RTCPeerConnection? {
        let cfg = RTCConfiguration()
        cfg.iceServers = iceServers
        cfg.sdpSemantics = .unifiedPlan
        cfg.bundlePolicy = .maxBundle
        cfg.continualGatheringPolicy = .gatherContinually
        if forceRelay { cfg.iceTransportPolicy = .relay }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        return Self.factory.peerConnection(with: cfg, constraints: constraints, delegate: self)
    }

    private func handle(_ m: PFStreamKitMessage) {
        switch m.type {
        case "joined":
            selfIdentity = m.participant?.identity
            roomName = m.room
            iceServers = (m.iceServers ?? []).map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
            forceRelay = m.forceRelay ?? false
            publishPreset = m.publish
            participants = m.participants ?? []
            roomMetadata = m.metadata
            canPublish = m.participant?.canPublish == true
            sub = makePC()
            if canPublish { pub = makePC() }
            state = "connected"
        case "offer":
            guard let sub, let sdp = m.sdp else { return }
            sub.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp)) { [weak self] _ in
                Task { @MainActor in self?.flushCandidates("subscriber") }
                let c = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                sub.answer(for: c) { answer, _ in
                    guard let answer else { return }
                    sub.setLocalDescription(answer) { _ in
                        Task { @MainActor in self?.send(PFStreamKitMessage(type: "answer", target: "subscriber", sdp: answer.sdp)) }
                    }
                }
            }
        case "answer":
            if let sdp = m.sdp {
                pub?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] _ in
                    Task { @MainActor in self?.flushCandidates("publisher") }
                }
            }
        case "candidate":
            guard let c = m.candidate else { return }
            let target = m.target == "subscriber" ? "subscriber" : "publisher"
            let pc = target == "subscriber" ? sub : pub
            let ice = RTCIceCandidate(sdp: c.candidate, sdpMLineIndex: c.sdpMLineIndex ?? 0, sdpMid: c.sdpMid)
            if pc?.remoteDescription == nil {
                pendingCandidates[target, default: []].append(ice)
            } else {
                pc?.add(ice) { _ in }
            }
        case "participantJoined":
            if let p = m.participant { participants.removeAll { $0.identity == p.identity }; participants.append(p) }
        case "participantLeft":
            if let p = m.participant {
                participants.removeAll { $0.identity == p.identity }
                remoteVideos.removeAll { $0.identity == p.identity }
            }
        case "trackPublished":
            guard let t = m.track else { return }
            if t.participant == selfIdentity {
                if let cid = t.cid { localSids[cid] = t.sid }
                return
            }
            if let i = participants.firstIndex(where: { $0.identity == t.participant }), !participants[i].tracks.contains(where: { $0.sid == t.sid }) {
                participants[i].tracks.append(t)
            }
            relabelRemoteVideos()
        case "trackUnpublished":
            guard let t = m.track else { return }
            remoteVideos.removeAll { $0.id == t.sid }
            if let i = participants.firstIndex(where: { $0.identity == t.participant }) { participants[i].tracks.removeAll { $0.sid == t.sid } }
        case "trackMuted":
            guard let t = m.track, let i = participants.firstIndex(where: { $0.identity == t.participant }) else { return }
            participants[i].tracks = participants[i].tracks.map { $0.sid == t.sid ? t : $0 }
        case "leave":
            closedByUser = true
            state = "disconnected"
            teardown()
        case "mute":
            // Server-forced mute of one of our tracks.
            guard let sid = m.sid, let muted = m.muted else { return }
            let cid = localSids.first(where: { $0.value == sid })?.key
            let server = m.reason == "server"
            if let a = localAudio, cid == a.trackId {
                a.isEnabled = !muted
                micMuted = muted
                if server { micServerMuted = muted } else if !muted { micServerMuted = false }
            } else if let v = localVideoTrack, cid == v.trackId {
                v.isEnabled = !muted
                cameraMuted = muted
                if server { cameraServerMuted = muted } else if !muted { cameraServerMuted = false }
            }
        case "participantUpdated":
            guard let p = m.participant else { return }
            if p.identity == selfIdentity {
                let was = canPublish
                canPublish = p.canPublish
                if p.canPublish && !was {
                    if pub == nil { pub = makePC() }
                    publishPermissionChanged.send(true)
                } else if !p.canPublish && was {
                    stopPublishing()
                    publishPermissionChanged.send(false)
                }
            } else if let i = participants.firstIndex(where: { $0.identity == p.identity }) {
                participants[i] = p
                relabelRemoteVideos()
            } else {
                participants.append(p)
            }
        case "roomUpdated":
            roomMetadata = m.metadata
        case "speakersChanged":
            activeSpeakers = (m.speakers ?? []).filter { $0.active != false }.map { $0.identity }
        case "connectionQuality":
            for q in m.quality ?? [] { connectionQuality[q.identity] = q.quality }
        case "error":
            lastError = m.error
        default:
            break
        }
    }

    /// Messages that don't fit the typed shape (e.g. `data` with an object payload).
    private func handleRaw(_ data: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["type"] as? String == "data" else { return }
        let payload = obj["payload"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? Data()
        dataReceived.send(PFStreamKitData(from: obj["from"] as? String, topic: obj["topic"] as? String, payload: payload))
    }

    /// Send a data message to the room (≤64KB). `destinations` nil = everyone.
    public func sendData(_ payload: Any, topic: String? = nil, destinations: [String]? = nil) {
        var obj: [String: Any] = ["type": "data", "payload": payload]
        if let topic { obj["topic"] = topic }
        if let destinations { obj["destinationIdentities"] = destinations }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed]),
              data.count <= 66_000, let text = String(data: data, encoding: .utf8) else { return }
        ws?.send(.string(text)) { _ in }
    }

    /// Stop our camera/mic and drop the publisher connection (permission removed or co-host left stage).
    public func stopPublishing() {
        for sid in localSids.values { send(PFStreamKitMessage(type: "unpublish", sid: sid)) }
        capturer?.stopCapture()
        capturer = nil
        pub?.close()
        pub = canPublish ? makePC() : nil
        localVideoTrack = nil
        localAudio = nil
        localSids = [:]
        micMuted = false
        cameraMuted = false
        micServerMuted = false
        cameraServerMuted = false
    }

    private func flushCandidates(_ target: String) {
        guard let pc = target == "subscriber" ? sub : pub else { return }
        for c in pendingCandidates.removeValue(forKey: target) ?? [] { pc.add(c) { _ in } }
    }

    private func relabelRemoteVideos() {
        remoteVideos = remoteVideos.map { v in
            // Media can arrive before trackPublished, so resolve the owner by track SID.
            let owner = participants.first(where: { $0.tracks.contains(where: { $0.sid == v.id }) })
            let src = owner?.tracks.first(where: { $0.sid == v.id })?.source ?? v.source
            return PFStreamKitRemoteVideo(id: v.id, identity: owner?.identity ?? v.identity, source: src, track: v.track)
        }
    }

    // MARK: Publishing

    /// Publish camera + microphone. Call after `state == "connected"`.
    public func enableCameraAndMicrophone() async throws {
        func fail(_ m: String) -> NSError { NSError(domain: "PFStreamKit", code: -2, userInfo: [NSLocalizedDescriptionKey: m]) }
        guard await AVCaptureDevice.requestAccess(for: .video), await AVCaptureDevice.requestAccess(for: .audio) else {
            throw fail("Allow camera and microphone access in Settings to go live")
        }
        guard let pub else { throw fail("This token cannot publish") }
        Self.configureAudio(publishing: true)

        let audioSource = Self.factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let audio = Self.factory.audioTrack(with: audioSource, trackId: "mic-\(UUID().uuidString.prefix(8))")
        localAudio = audio
        send(PFStreamKitMessage(type: "addTrack", track: PFStreamKitTrackInfo(sid: "", cid: audio.trackId, kind: "audio", source: "microphone", muted: false)))
        let aInit = RTCRtpTransceiverInit()
        aInit.direction = .sendOnly
        aInit.streamIds = [selfIdentity ?? "local"]
        if let br = publishPreset?.audioBitrate, br > 0 {
            let e = RTCRtpEncodingParameters(); e.maxBitrateBps = NSNumber(value: br); aInit.sendEncodings = [e]
        }
        pub.addTransceiver(with: audio, init: aInit)

        let videoSource = Self.factory.videoSource()
        // Frames pass through the rotation fixer so iPads (landscape-mounted cameras) send upright video.
        let fixer = PFCameraRotationFixer(target: videoSource)
        rotationFixer = fixer
        let cap = RTCCameraVideoCapturer(delegate: fixer)
        capturer = cap
        startCapture(cap)
        let video = Self.factory.videoTrack(with: videoSource, trackId: "cam-\(UUID().uuidString.prefix(8))")
        localVideoTrack = video
        send(PFStreamKitMessage(type: "addTrack", track: PFStreamKitTrackInfo(sid: "", cid: video.trackId, kind: "video", source: "camera", muted: false)))
        let vInit = RTCRtpTransceiverInit()
        vInit.direction = .sendOnly
        vInit.streamIds = [selfIdentity ?? "local"]
        if let p = publishPreset, let br = p.maxBitrate, br > 0 {
            let e = RTCRtpEncodingParameters()
            e.maxBitrateBps = NSNumber(value: br)
            if let f = p.fps, f > 0 { e.maxFramerate = NSNumber(value: f) }
            vInit.sendEncodings = [e]
        }
        pub.addTransceiver(with: video, init: vInit)
        renegotiatePublisher()
    }

    private func startCapture(_ cap: RTCCameraVideoCapturer) {
        let position: AVCaptureDevice.Position = usingFrontCamera ? .front : .back
        guard let device = RTCCameraVideoCapturer.captureDevices().first(where: { $0.position == position }) ?? RTCCameraVideoCapturer.captureDevices().first else { return }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        // Camera formats are landscape, so match the long side.
        let wantWidth = max(publishPreset?.width ?? 1280, publishPreset?.height ?? 720)
        let wantFps = max(1, publishPreset?.fps ?? 30)
        let target = formats.min(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(Int(da.width) - wantWidth) < abs(Int(db.width) - wantWidth)
        }) ?? formats.first
        guard let format = target else { return }
        let fps = min(wantFps, Int(format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30))
        rotationFixer?.use(device: device)
        cap.startCapture(with: device, format: format, fps: fps)
    }

    public func switchCamera() {
        guard let cap = capturer else { return }
        usingFrontCamera.toggle()
        cap.stopCapture { [weak self] in Task { @MainActor in self?.startCapture(cap) } }
    }

    private func renegotiatePublisher() {
        guard let pub else { return }
        let c = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        pub.offer(for: c) { [weak self] offer, _ in
            guard let offer else { return }
            pub.setLocalDescription(offer) { _ in
                Task { @MainActor in self?.send(PFStreamKitMessage(type: "offer", target: "publisher", sdp: offer.sdp)) }
            }
        }
    }

    public func setMicMuted(_ muted: Bool) {
        if !muted && micServerMuted { lastError = "The host muted your microphone"; return }
        localAudio?.isEnabled = !muted
        micMuted = muted
        if let cid = localAudio?.trackId, let sid = localSids[cid] { send(PFStreamKitMessage(type: "mute", sid: sid, muted: muted)) }
    }

    public func setCameraMuted(_ muted: Bool) {
        if !muted && cameraServerMuted { lastError = "The host turned off your camera"; return }
        localVideoTrack?.isEnabled = !muted
        cameraMuted = muted
        if let cid = localVideoTrack?.trackId, let sid = localSids[cid] { send(PFStreamKitMessage(type: "mute", sid: sid, muted: muted)) }
    }

    /// Connection details as JSON, for support and bug reports.
    public func diagnostics() -> String {
        let obj: [String: Any] = [
            "provider": "pubfuse",
            "room": roomName ?? "",
            "self": selfIdentity ?? "",
            "state": state,
            "publisher": pub.map { "\($0.connectionState.rawValue)/ice \($0.iceConnectionState.rawValue)" } ?? "none",
            "subscriber": sub.map { "\($0.connectionState.rawValue)/ice \($0.iceConnectionState.rawValue)" } ?? "none",
            "participants": participants.map { ["identity": $0.identity, "tracks": $0.tracks.map { "\($0.source):\($0.sid)" }] },
            "remoteVideos": remoteVideos.map { $0.id },
            "lastError": lastError ?? "",
        ]
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public func disconnect() {
        closedByUser = true
        send(PFStreamKitMessage(type: "leave"))
        teardown()
        let old = ws
        ws = nil
        old?.cancel(with: .normalClosure, reason: nil)
        state = "disconnected"
    }

    private func teardown() {
        pingTimer?.invalidate()
        pingTimer = nil
        capturer?.stopCapture()
        capturer = nil
        pub?.close()
        sub?.close()
        pub = nil
        sub = nil
        pendingCandidates = [:]
        localVideoTrack = nil
        localAudio = nil
        localSids = [:]
        micMuted = false
        cameraMuted = false
        micServerMuted = false
        cameraServerMuted = false
        canPublish = false
        activeSpeakers = []
        connectionQuality = [:]
        participants = []
        remoteVideos = []
    }
}

extension PFStreamKitRoom: RTCPeerConnectionDelegate {
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor in
            if newState == .failed { self.lastError = "Media connection failed (ICE). A TURN server may be required." }
        }
    }
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Task { @MainActor in
            let target = peerConnection === self.sub ? "subscriber" : "publisher"
            self.send(PFStreamKitMessage(type: "candidate", target: target, candidate: PFStreamKitCandidate(candidate: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex)))
        }
    }
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        guard let track = transceiver.receiver.track as? RTCVideoTrack else { return }
        let sid = track.trackId
        Task { @MainActor in
            let identity = self.participants.first(where: { $0.tracks.contains(where: { $0.sid == sid }) })?.identity ?? "unknown"
            let source = self.participants.first(where: { $0.identity == identity })?.tracks.first(where: { $0.sid == sid })?.source ?? "camera"
            self.remoteVideos.removeAll { $0.id == sid }
            self.remoteVideos.append(PFStreamKitRemoteVideo(id: sid, identity: identity, source: source, track: track))
        }
    }
}

/// SwiftUI view that shows a video track.
public struct PFStreamKitVideoView: UIViewRepresentable {
    public let track: RTCVideoTrack?
    public var mirror: Bool = false
    /// Fill crops the video to cover the view edge to edge.
    public var fill: Bool = true
    public init(track: RTCVideoTrack?, mirror: Bool = false, fill: Bool = true) {
        self.track = track
        self.mirror = mirror
        self.fill = fill
    }
    public func makeUIView(context: Context) -> RTCMTLVideoView {
        let v = RTCMTLVideoView(frame: .zero)
        v.videoContentMode = fill ? .scaleAspectFill : .scaleAspectFit
        v.clipsToBounds = true
        return v
    }
    public func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        if context.coordinator.track !== track {
            context.coordinator.track?.remove(view)
            track?.add(view)
            context.coordinator.track = track
        }
        view.transform = mirror ? CGAffineTransform(scaleX: -1, y: 1) : .identity
        view.videoContentMode = fill ? .scaleAspectFill : .scaleAspectFit
    }
    public static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
    }
    public func makeCoordinator() -> Coordinator { Coordinator() }
    public final class Coordinator { var track: RTCVideoTrack? }
}

/// WebRTC's camera capturer works out frame rotation from the device orientation and assumes the
/// iPhone camera mounting. On iPad that leaves portrait video sideways.
/// On iPad we take the rotation from AVCaptureDevice.RotationCoordinator, which knows how each
/// camera is mounted and how the device is held; on iPhone frames pass through unchanged.
final class PFCameraRotationFixer: NSObject, RTCVideoCapturerDelegate {
    private let target: RTCVideoCapturerDelegate
    private var coordinator: AnyObject?  // AVCaptureDevice.RotationCoordinator (iOS 17+)
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad

    init(target: RTCVideoCapturerDelegate) {
        self.target = target
    }

    func use(device: AVCaptureDevice) {
        if #available(iOS 17.0, *), isPad {
            coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        } else {
            coordinator = nil
        }
    }

    func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame) {
        guard #available(iOS 17.0, *), let coordinator = coordinator as? AVCaptureDevice.RotationCoordinator else {
            target.capturer(capturer, didCapture: frame)
            return
        }
        let angle = (Int(coordinator.videoRotationAngleForHorizonLevelCapture.rounded()) % 360 + 360) % 360
        let rotation: RTCVideoRotation
        switch angle {
        case 90: rotation = ._90
        case 180: rotation = ._180
        case 270: rotation = ._270
        default: rotation = ._0
        }
        if rotation == frame.rotation {
            target.capturer(capturer, didCapture: frame)
        } else {
            target.capturer(capturer, didCapture: RTCVideoFrame(buffer: frame.buffer, rotation: rotation, timeStampNs: frame.timeStampNs))
        }
    }
}
#endif
