import Foundation
import NIOCore

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// Version-specific streaming steps shared by RAOP audio and AirPlay play-URL.
internal protocol RAOPStreamProtocol: AnyObject, Sendable {
    func setup(timingPort: Int, controlPort: Int) async throws(ATVError)
    func teardown() async
    func startFeedback() async
    /// Builds the UDP packet for one audio payload.
    func packet(header: Data, audio: Data) throws(ATVError) -> Data
    func playURL(timingPort: Int, url: String, position: Double) async throws(ATVError) -> AirPlayHTTPResponse
    var supportsPlayQueue: Bool { get }
    /// Queues `url` over a remote-control stream; playback state arrives on `events`.
    func queueURL(
        timingPort: Int,
        url: String,
        position: Double,
        events: AsyncStream<AirPlayPlaybackEvent>.Continuation
    ) async throws(ATVError)
}

extension RAOPStreamProtocol {
    var supportsPlayQueue: Bool { false }

    func queueURL(
        timingPort: Int,
        url: String,
        position: Double,
        events: AsyncStream<AirPlayPlaybackEvent>.Continuation
    ) async throws(ATVError) {
        throw ATVError.notSupported("This AirPlay version has no play queue")
    }
}

/// What the receiver reports on the event channel while a queued item plays.
internal enum AirPlayPlaybackEvent: Equatable, Sendable {
    case state(String)
    case closed
    case startTimedOut
}

/// Request bodies and headers, kept separate so tests can compare them with pyatv.
internal enum AirPlayStreamRequests {
    static let v1PlayHeaders = [
        "User-Agent": "MediaControl/1.0",
        "Content-Type": RTSPSession.bplistContentType,
    ]

    static func v2PlayHeaders(sessionID: String) -> [String: String] {
        [
            "User-Agent": RTSPSession.userAgent,
            "Content-Type": RTSPSession.bplistContentType,
            "X-Apple-ProtocolVersion": "1",
            "X-Apple-Session-ID": sessionID,
            "X-Apple-Stream-ID": "1",
        ]
    }

    static func v1PlayBody(url: String, position: Double, sessionID: String) -> [String: any Sendable] {
        ["Content-Location": url, "Start-Position": position, "X-Apple-Session-ID": sessionID]
    }

    static func v2PlayBody(
        url: String,
        position: Double,
        uuid: String,
        identity: ClientIdentitySettings
    ) -> [String: any Sendable] {
        [
            "Content-Location": url,
            "Start-Position-Seconds": position,
            "uuid": uuid,
            "streamType": 1,
            "mediaType": "file",
            "mightSupportStorePastisKeyRequests": true,
            "playbackRestrictions": 0,
            "secureConnectionMs": 22,
            "volume": 1.0,
            "infoMs": 122,
            "connectMs": 18,
            "authMs": 0,
            "bonjourMs": 0,
            "referenceRestrictions": 3,
            "SenderMACAddress": identity.macAddress,
            "model": identity.model,
            "postAuthMs": 0,
            "clientBundleID": "dev.swiftatv",
            "clientProcName": "dev.swiftatv",
            "osBuildVersion": identity.operatingSystemBuild,
            "rate": 1.0,
        ]
    }

    static func v2SetupBody(timingPort: Int, identity: ClientIdentitySettings, sessionUUID: String) -> [String:
        any Sendable]
    {
        [
            "deviceID": identity.deviceID,
            "sessionUUID": sessionUUID,
            "timingPort": timingPort,
            "timingProtocol": "NTP",
            "isMultiSelectAirPlay": true,
            "groupContainsGroupLeader": false,
            "macAddress": identity.macAddress,
            "model": identity.model,
            "name": identity.name,
            "osBuildVersion": identity.operatingSystemBuild,
            "osName": identity.operatingSystemName,
            "osVersion": identity.operatingSystemVersion,
            "senderSupportsRelay": false,
            "sourceVersion": "690.7.1",
            "statsCollectionEnabled": false,
        ]
    }

    static func v2AudioStreamBody(
        controlPort: Int,
        sharedKey: Data,
        connectionID: UInt32,
        format: PCMAudioFormat,
        codec: RAOPAudioCodec
    ) -> [String: any Sendable] {
        let stream: [String: any Sendable] = [
            "audioFormat": codec == .alac ? 0x40000 : 0x800,
            "audioMode": "default",
            "controlPort": controlPort,
            "ct": codec == .alac ? 2 : 1,
            "isMedia": true,
            "latencyMax": 88200,
            "latencyMin": 11025,
            "shk": sharedKey,
            "spf": RAOPPacket.framesPerPacket,
            "sr": format.sampleRate,
            "type": 0x60,
            "supportsDynamicStreamID": false,
            "streamConnectionID": Int(connectionID),
        ]
        return ["streams": [stream]]
    }

    /// Client type tvOS expects for a remote-control (`type` 130) stream.
    static let remoteControlClientType = "A6B27562-B43A-4F2D-B75F-82391E250194"

    static func remoteControlStreamBody(channelID: String, clientUUID: String) -> [String: any Sendable] {
        let stream: [String: any Sendable] = [
            "type": 130,
            "controlType": 1,
            "channelID": channelID,
            "clientUUID": clientUUID,
            "clientTypeUUID": remoteControlClientType,
        ]
        return ["streams": [stream]]
    }

    /// tvOS reads the start as a CMTime under `Start-Position` and ignores `Start-Position-Seconds`.
    static func playQueueCommands(url: String, position: Double, itemUUID: String) -> [[String: any Sendable]] {
        var item: [String: any Sendable] = ["uuid": itemUUID, "mediaType": "file", "Content-Location": url]
        if position > 0 {
            let start: [String: any Sendable] = [
                "value": Int((position * 1000).rounded()), "timescale": 1000, "flags": 1, "epoch": 0,
            ]
            item["Start-Position"] = start
        }
        return [
            ["type": "insertPlayQueueItem", "item": item],
            ["type": "setProperty", "property": "actionAtItemEnd", "value": 1],
            ["type": "setRate", "rate": 1.0],
        ]
    }

    static func commandHeaders(sessionID: String, streamID: String) -> [String: String] {
        ["X-Apple-ProtocolVersion": "1", "X-Apple-Session-ID": sessionID, "X-Apple-StreamID": streamID]
    }

    /// The `playbackState` name in an event-channel `/command`, whose `params.data` nests a bplist.
    static func playbackState(fromEventBody body: Data) -> String? {
        guard let params = RTSPSession.decodePlist(body)?["params"] as? [String: Any],
            let data = params["data"] as? Data,
            let event = RTSPSession.decodePlist(data),
            event["type"] as? String == "playbackState"
        else { return nil }
        return event["name"] as? String
    }

    static let v2PostPlayRequests: [(method: String, uri: String, body: [String: any Sendable]?)] = [
        ("PUT", "/setProperty?isInterestedInDateRange", ["value": true]),
        ("PUT", "/setProperty?actionAtItemEnd", ["value": 0]),
        ("POST", "/rate?value=1.000000", nil),
        ("PUT", "/setProperty?forwardEndTime", ["value": ["flags": 0, "value": 0, "epoch": 0, "timescale": 0]]),
        ("PUT", "/setProperty?reverseEndTime", ["value": ["flags": 0, "value": 0, "epoch": 0, "timescale": 0]]),
    ]
}

/// AirPlay 1: ANNOUNCE + SETUP with a `Transport` header, unencrypted RTP.
internal final class AirPlayV1StreamProtocol: RAOPStreamProtocol, @unchecked Sendable {
    static let keepAliveInterval: UInt64 = 25_000_000_000

    private let context: RAOPStreamContext
    private let rtsp: RTSPSession
    private let codec: RAOPAudioCodec
    private let lock = NSLock()
    private var keepAliveTask: Task<Void, Never>?

    init(context: RAOPStreamContext, rtsp: RTSPSession, codec: RAOPAudioCodec) {
        self.context = context
        self.rtsp = rtsp
        self.codec = codec
    }

    func setup(timingPort: Int, controlPort: Int) async throws(ATVError) {
        _ = try await AirPlayStreamAuth.verify(context.credentials, rtsp: rtsp)
        let sdp = RAOPAnnounce.sdp(
            sessionID: rtsp.sessionID,
            localIP: rtsp.localIP,
            remoteIP: rtsp.remoteIP,
            format: context.format,
            codec: codec
        )
        try await rtsp.announce(sdp, password: context.password)
        let response = try await rtsp.setup(headers: [
            "Transport":
                "RTP/AVP/UDP;unicast;interleaved=0-1;mode=record;control_port=\(controlPort);timing_port=\(timingPort)"
        ])
        guard let transport = response.headers["transport"] else {
            throw ATVError.invalidResponse("RAOP SETUP response has no Transport header")
        }
        let options = RAOPAnnounce.parseTransport(transport).options
        guard let control = options["control_port"].flatMap(Int.init),
            let server = options["server_port"].flatMap(Int.init),
            let session = response.headers["session"].flatMap({ Int($0.split(separator: ";").first ?? "") })
        else {
            throw ATVError.invalidResponse("RAOP SETUP response is missing ports or session: \(transport)")
        }
        context.timingPort = options["timing_port"].flatMap(Int.init) ?? 0
        context.controlPort = control
        context.serverPort = server
        context.rtspSession = session
    }

    func teardown() async {
        lock.withLock {
            keepAliveTask?.cancel()
            keepAliveTask = nil
        }
    }

    func startFeedback() async {
        guard let feedback = try? await rtsp.feedback(allowError: true), feedback.statusCode == 200 else {
            return
        }
        let task = Task { [rtsp] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: Self.keepAliveInterval)
                } catch {
                    return
                }
                _ = try? await rtsp.feedback()
            }
        }
        lock.withLock { keepAliveTask = task }
    }

    func packet(header: Data, audio: Data) throws(ATVError) -> Data {
        header + audio
    }

    func playURL(timingPort: Int, url: String, position: Double) async throws(ATVError) -> AirPlayHTTPResponse {
        _ = try await AirPlayStreamAuth.verify(context.credentials, rtsp: rtsp)
        let body = AirPlayStreamRequests.v1PlayBody(url: url, position: position, sessionID: UUID().uuidString)
        return try await rtsp.http(
            "POST",
            path: "/play",
            headers: AirPlayStreamRequests.v1PlayHeaders,
            body: try RTSPSession.binaryPlist(body),
            allowError: true
        )
    }
}

/// AirPlay 2: encrypted control channel, event channel, and ChaCha20-encrypted audio.
internal final class AirPlayV2StreamProtocol: RAOPStreamProtocol, @unchecked Sendable {
    static let feedbackInterval: UInt64 = 2_000_000_000

    private let context: RAOPStreamContext
    private let rtsp: RTSPSession
    private let codec: RAOPAudioCodec
    private let settings: ATVSettings
    private let group: EventLoopGroup
    private let sessionID = UUID().uuidString.lowercased()
    private let commandSessionID = UUID().uuidString
    private let lock = NSLock()
    private var verifier: (any AirPlayKeyDeriver)?
    private var eventChannel: AirPlayEventChannel?
    private var feedbackTask: Task<Void, Never>?
    private var playbackEvents: AsyncStream<AirPlayPlaybackEvent>.Continuation?
    private var audioKey: SymmetricKey?
    private var nonceCounter: UInt64 = 0

    init(
        context: RAOPStreamContext,
        rtsp: RTSPSession,
        codec: RAOPAudioCodec,
        settings: ATVSettings,
        group: EventLoopGroup
    ) {
        self.context = context
        self.rtsp = rtsp
        self.codec = codec
        self.settings = settings
        self.group = group
    }

    func setup(timingPort: Int, controlPort: Int) async throws(ATVError) {
        try await setupBase(timingPort: timingPort)
        try await setupAudioStream(controlPort: controlPort)
    }

    private func setupBase(timingPort: Int) async throws(ATVError) {
        guard let verifier = try await AirPlayStreamAuth.verifyConnection(context.credentials, rtsp: rtsp) else {
            throw ATVError.noCredentials("AirPlay 2 streaming requires HAP or transient credentials")
        }
        lock.withLock { self.verifier = verifier }

        let response = try await rtsp.setup(
            body: .plist(
                AirPlayStreamRequests.v2SetupBody(
                    timingPort: timingPort,
                    identity: settings.clientIdentity,
                    sessionUUID: UUID().uuidString.uppercased()
                )
            )
        )
        let eventPort = (RTSPSession.decodePlist(response.body)?["eventPort"] as? Int) ?? 0
        let keys = try verifier.deriveKeys(
            salt: "Events-Salt",
            outputInfo: "Events-Read-Encryption-Key",
            inputInfo: "Events-Write-Encryption-Key"
        )
        let channel = try await connectEventChannel(port: eventPort, keys: keys)
        lock.withLock { eventChannel = channel }
    }

    /// Some receivers open the event port shortly after answering SETUP, so retry like pyatv.
    private func connectEventChannel(
        port: Int,
        keys: (outputKey: Data, inputKey: Data)
    ) async throws(ATVError) -> AirPlayEventChannel {
        var attempt = 0
        let events = lock.withLock { playbackEvents }
        while true {
            let channel = AirPlayEventChannel(
                host: rtsp.remoteIP,
                port: port,
                outputKey: keys.outputKey,
                inputKey: keys.inputKey,
                group: group,
                requestTimeout: rtsp.requestTimeout,
                onClose: { _ in events?.yield(.closed) },
                onRequest: { request in
                    if let state = AirPlayStreamRequests.playbackState(fromEventBody: request.body) {
                        events?.yield(.state(state))
                    }
                }
            )
            do {
                try await channel.connect()
                return channel
            } catch {
                await channel.close()
                attempt += 1
                guard attempt < 5 else { throw error }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func setupAudioStream(controlPort: Int) async throws(ATVError) {
        guard let verifier = lock.withLock({ self.verifier }) else {
            throw ATVError.invalidState("AirPlay 2 base stream is not set up")
        }
        let sharedKey = try verifier.deriveKeys(
            salt: "Events-Salt",
            outputInfo: "Events-Write-Encryption-Key",
            inputInfo: "Events-Read-Encryption-Key"
        ).outputKey.prefix(32)
        let response = try await rtsp.setup(
            body: .plist(
                AirPlayStreamRequests.v2AudioStreamBody(
                    controlPort: controlPort,
                    sharedKey: Data(sharedKey),
                    connectionID: rtsp.sessionID,
                    format: context.format,
                    codec: codec
                )
            )
        )
        guard let streams = RTSPSession.decodePlist(response.body)?["streams"] as? [[String: Any]],
            let stream = streams.first,
            let control = stream["controlPort"] as? Int,
            let data = stream["dataPort"] as? Int
        else {
            throw ATVError.invalidResponse("AirPlay 2 audio SETUP is missing controlPort or dataPort")
        }
        context.controlPort = control
        context.serverPort = data
        lock.withLock {
            audioKey = SymmetricKey(data: sharedKey)
            nonceCounter = 0
        }
    }

    func teardown() async {
        let (task, channel) = lock.withLock {
            defer {
                feedbackTask = nil
                eventChannel = nil
                playbackEvents = nil
            }
            return (feedbackTask, eventChannel)
        }
        task?.cancel()
        await channel?.close()
    }

    func startFeedback() async {
        let task = Task { [rtsp] in
            while !Task.isCancelled {
                _ = try? await rtsp.feedback()
                do {
                    try await Task.sleep(nanoseconds: Self.feedbackInterval)
                } catch {
                    return
                }
            }
        }
        lock.withLock {
            feedbackTask?.cancel()
            feedbackTask = task
        }
    }

    func packet(header: Data, audio: Data) throws(ATVError) -> Data {
        let (key, counter) = lock.withLock {
            defer { nonceCounter &+= 1 }
            return (audioKey, nonceCounter)
        }
        guard let key else { return header + audio }
        return try Self.encryptedPacket(header: header, audio: audio, key: key, counter: counter)
    }

    /// Encrypts with AAD `header[4..<12]` and appends the 8-byte little-endian nonce counter.
    static func encryptedPacket(header: Data, audio: Data, key: SymmetricKey, counter: UInt64) throws(ATVError) -> Data
    {
        var nonceSuffix = Data()
        withUnsafeBytes(of: counter.littleEndian) { nonceSuffix.append(contentsOf: $0) }
        do {
            let nonce = try ChaChaPoly.Nonce(data: Data(count: 4) + nonceSuffix)
            let aad = header[(header.startIndex + 4)..<(header.startIndex + 12)]
            let sealed = try ChaChaPoly.seal(audio, using: key, nonce: nonce, authenticating: aad)
            return header + sealed.ciphertext + sealed.tag + nonceSuffix
        } catch {
            throw ATVError.wrap(error)
        }
    }

    var supportsPlayQueue: Bool { true }

    /// tvOS 18 and later answer `/play` but never start it; they play items queued this way.
    func queueURL(
        timingPort: Int,
        url: String,
        position: Double,
        events: AsyncStream<AirPlayPlaybackEvent>.Continuation
    ) async throws(ATVError) {
        lock.withLock { playbackEvents = events }
        try await setupBase(timingPort: timingPort)
        await startFeedback()
        try await rtsp.record()

        let response = try await rtsp.setup(
            body: .plist(
                AirPlayStreamRequests.remoteControlStreamBody(
                    channelID: UUID().uuidString,
                    clientUUID: UUID().uuidString
                )
            )
        )
        guard let streams = RTSPSession.decodePlist(response.body)?["streams"] as? [[String: Any]],
            let streamID = streams.first?["streamID"].map({ "\($0)" })
        else {
            throw ATVError.invalidResponse("AirPlay remote-control SETUP returned no streamID")
        }
        let headers = AirPlayStreamRequests.commandHeaders(sessionID: commandSessionID, streamID: streamID)
        let itemUUID = UUID().uuidString
        for command in AirPlayStreamRequests.playQueueCommands(url: url, position: position, itemUUID: itemUUID) {
            let data = try RTSPSession.binaryPlist(command)
            _ = try await rtsp.exchange(
                "POST",
                uri: "/command",
                headers: headers,
                body: .plist(["params": ["data": data] as [String: any Sendable]]),
                protocolVersion: "HTTP/1.1"
            )
        }
    }

    func playURL(timingPort: Int, url: String, position: Double) async throws(ATVError) -> AirPlayHTTPResponse {
        try await setupBase(timingPort: timingPort)
        await startFeedback()
        try await rtsp.record()

        let body = AirPlayStreamRequests.v2PlayBody(
            url: url,
            position: position,
            uuid: UUID().uuidString,
            identity: settings.clientIdentity
        )
        let response = try await rtsp.http(
            "POST",
            path: "/play",
            headers: AirPlayStreamRequests.v2PlayHeaders(sessionID: sessionID),
            body: try RTSPSession.binaryPlist(body),
            allowError: true
        )
        guard (200..<300).contains(response.statusCode) else {
            return response
        }
        for request in AirPlayStreamRequests.v2PostPlayRequests {
            _ = try await rtsp.exchange(
                request.method,
                uri: request.uri,
                body: request.body.map { .plist($0) },
                allowError: true
            )
        }
        return response
    }
}
