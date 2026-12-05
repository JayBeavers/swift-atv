import Foundation
import NIOCore

/// Streams one audio source to a RAOP receiver, after pyatv's `raop/stream_client.py`.
internal final class RAOPStreamClient: @unchecked Sendable {
    static let maxPacketsCompensate = 3
    static let missingMetadata = MediaMetadata(title: "Streaming with SwiftATV", artist: "SwiftATV", album: "AirPlay")

    let rtsp: RTSPSession
    let context: RAOPStreamContext
    private let streamProtocol: any RAOPStreamProtocol
    private let settings: ATVSettings
    private let group: EventLoopGroup
    private let codec: RAOPAudioCodec
    private let backlog = RAOPPacketBacklog()
    private let lock = NSLock()

    private var controlClient: RAOPControlClient?
    private var timingServer: RAOPTimingServer?
    private var audioSocket: RAOPUDPSocket?
    private var properties: [String: String] = [:]
    private var metadataTypes: RAOPMetadataTypes = []
    private var _info: [String: Any] = [:]
    private var _metadata = MediaMetadata()
    private var isPlaying = false

    init(
        rtsp: RTSPSession,
        context: RAOPStreamContext,
        streamProtocol: any RAOPStreamProtocol,
        settings: ATVSettings,
        group: EventLoopGroup
    ) {
        self.rtsp = rtsp
        self.context = context
        self.streamProtocol = streamProtocol
        self.settings = settings
        self.group = group
        self.codec = settings.protocols.raop.audioCodec
    }

    /// Values from the receiver's `/info` response.
    var info: [String: Any] { lock.withLock { _info } }

    var playbackMetadata: MediaMetadata {
        lock.withLock { Self.isEmpty(_metadata) ? Self.missingMetadata : _metadata }
    }

    func initialize(properties: [String: String]) async throws(ATVError) {
        let metadataTypes = RAOPMetadataTypes.parse(properties)
        lock.withLock {
            self.properties = properties
            self.metadataTypes = metadataTypes
        }
        context.format = try PCMAudioFormat.receiverFormat(properties)

        let localIP = rtsp.localIP
        let control = try await RAOPControlClient.start(
            host: localIP,
            port: settings.protocols.raop.controlPort,
            group: group,
            context: context,
            backlog: backlog
        )
        lock.withLock { controlClient = control }
        let timing = try await RAOPTimingServer.start(
            host: localIP,
            port: settings.protocols.raop.timingPort,
            group: group
        )
        lock.withLock { timingServer = timing }

        let info = try await rtsp.info()
        lock.withLock { _info = info }

        if Self.requiresAuthSetup(properties) {
            try await rtsp.authSetup()
        }
        try await streamProtocol.setup(timingPort: timing.port, controlPort: control.port)
    }

    /// pyatv only runs auth-setup for AirPort Express units that advertise MFiSAP.
    static func requiresAuthSetup(_ properties: [String: String]) -> Bool {
        RAOPEncryptionTypes.parse(properties).contains(.mfiSAP) && (properties["am"] ?? "").hasPrefix("AirPort")
    }

    func setVolume(_ dbfs: Double) async throws(ATVError) {
        try await rtsp.setParameter("volume", value: String(dbfs))
        context.volume = dbfs
    }

    func stop() {
        lock.withLock { isPlaying = false }
    }

    func sendAudio(
        _ source: any RAOPAudioSource,
        metadata: MediaMetadata,
        volume: Double?,
        onPlaying: (@Sendable () -> Void)? = nil
    ) async throws(ATVError) {
        guard let control = lock.withLock({ controlClient }) else {
            throw ATVError.invalidState("RAOP stream client is not initialized")
        }
        context.reset()
        let remoteIP = rtsp.remoteIP
        let audioAddress: SocketAddress
        let controlAddress: SocketAddress
        do {
            audioAddress = try SocketAddress(ipAddress: remoteIP, port: context.serverPort)
            controlAddress = try SocketAddress(ipAddress: remoteIP, port: context.controlPort)
        } catch {
            throw ATVError.wrap(error)
        }

        do {
            let socket = try await RAOPUDPSocket.bind(host: rtsp.localIP, port: 0, group: group)
            lock.withLock { audioSocket = socket }
            control.startSync(to: controlAddress)
            try await sendMetadata(metadata, duration: source.duration)
            await streamProtocol.startFeedback()
            onPlaying?()

            try await rtsp.record()
            try await rtsp.flush(headers: [
                "Range": "npt=0-",
                "Session": "\(context.rtspSession)",
                "RTP-Info": "seq=\(context.rtpSequence);rtptime=\(context.rtpTime)",
            ])
            if let volume {
                try await setVolume(volume)
            }
            try await streamData(source, socket: socket, address: audioAddress)
        } catch {
            await finishStreaming()
            throw error
        }
        await finishStreaming()
    }

    private func sendMetadata(_ metadata: MediaMetadata, duration: Double?) async throws(ATVError) {
        let types = lock.withLock {
            _metadata = metadata
            return metadataTypes
        }
        if types.contains(.progress) {
            let start = context.rtpTime
            let end = UInt64(start) + UInt64((duration ?? 0) * Double(context.format.sampleRate))
            try await rtsp.setParameter("progress", value: "\(start)/\(start)/\(end)")
        }
        if types.contains(.text) {
            try await rtsp.setMetadata(
                rtspSession: context.rtspSession,
                sequence: context.rtpSequence,
                rtpTime: context.rtpTime,
                metadata: playbackMetadata
            )
        }
        if types.contains(.artwork), let artwork = metadata.artwork {
            try await rtsp.setArtwork(
                rtspSession: context.rtspSession,
                sequence: context.rtpSequence,
                rtpTime: context.rtpTime,
                artwork: artwork
            )
        }
    }

    private func streamData(
        _ source: any RAOPAudioSource,
        socket: RAOPUDPSocket,
        address: SocketAddress
    ) async throws(ATVError) {
        lock.withLock { isPlaying = true }
        let clock = ContinuousClock()
        let start = clock.now
        let sampleRate = Double(context.format.sampleRate)
        var totalFrames = 0
        var first = true

        while lock.withLock({ isPlaying }) {
            let sent = try await sendPacket(source, first: first, socket: socket, address: address)
            first = false
            guard sent > 0 else { break }
            totalFrames += sent

            let expected = Int((clock.now - start).seconds * sampleRate)
            let behind = expected - totalFrames
            if behind >= RAOPPacket.framesPerPacket {
                var exhausted = false
                for _ in 0..<min(behind / RAOPPacket.framesPerPacket, Self.maxPacketsCompensate) {
                    let extra = try await sendPacket(source, first: false, socket: socket, address: address)
                    guard extra > 0 else {
                        exhausted = true
                        break
                    }
                    totalFrames += extra
                }
                if exhausted { break }
            }

            let ahead = Double(totalFrames) / sampleRate - (clock.now - start).seconds
            if ahead > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(ahead * 1_000_000_000))
                } catch {
                    throw ATVError.operationCancelled(
                        TimeoutContext(protocol: .raop, operation: "streamAudio", duration: 0)
                    )
                }
            }
        }
    }

    /// Sends one packet; after the source ends, pads with silence until latency is covered.
    private func sendPacket(
        _ source: any RAOPAudioSource,
        first: Bool,
        socket: RAOPUDPSocket,
        address: SocketAddress
    ) async throws(ATVError) -> Int {
        guard context.paddingSent < Int(context.latency) else { return 0 }
        let packetSize = context.packetSize
        var frames = try await source.readFrames(RAOPPacket.framesPerPacket)
        let isPadding = frames.isEmpty
        if isPadding {
            frames = Data(count: packetSize)
        } else {
            frames = RAOPAudioEncoder.paddedPCM(frames, packetSize: packetSize)
        }

        let sequence = context.rtpSequence
        let header = RAOPPacket.audioHeader(
            first: first,
            sequence: sequence,
            timestamp: context.rtpTime,
            ssrc: rtsp.sessionID
        )
        let payload = try RAOPAudioEncoder.payload(for: frames, codec: codec, format: context.format)
        let packet = try streamProtocol.packet(header: header, audio: payload)
        socket.send(packet, to: address)
        backlog.insert(packet, for: sequence)

        let frameCount = frames.count / context.format.frameSize
        context.advance(frames: frameCount, padding: isPadding)
        return frameCount
    }

    private func finishStreaming() async {
        lock.withLock { isPlaying = false }
        backlog.removeAll()
        try? await rtsp.teardown(rtspSession: context.rtspSession)
        let socket = lock.withLock {
            defer { audioSocket = nil }
            return audioSocket
        }
        await socket?.close()
        await close()
    }

    func close() async {
        await streamProtocol.teardown()
        let (control, timing) = lock.withLock {
            defer {
                controlClient = nil
                timingServer = nil
            }
            return (controlClient, timingServer)
        }
        await control?.close()
        await timing?.close()
    }

    private static func isEmpty(_ metadata: MediaMetadata) -> Bool {
        metadata.title == nil && metadata.artist == nil && metadata.album == nil && metadata.artwork == nil
    }
}

extension Duration {
    fileprivate var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
