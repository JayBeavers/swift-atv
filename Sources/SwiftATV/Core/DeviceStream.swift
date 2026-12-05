import Foundation
import NIOCore
import NIOPosix

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Streams to a device from its discovered AirPlay and RAOP services.
///
/// Like pyatv, nothing connects until a stream starts, so streaming works whichever
/// control protocol the facade connected.
internal final class DeviceStreamController: StreamController, CapabilityProvider, @unchecked Sendable {
    private let configuration: AppleTVConfiguration
    private let settings: ATVSettings
    private let group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    private let lock = NSLock()
    private var sessions: [UUID: RTSPSession] = [:]
    private var raopClient: RAOPStreamClient?
    private var isStreamingAudio = false

    let raopAudio: RAOPAudioController
    let raopCapabilities: StaticCapabilities

    init(configuration: AppleTVConfiguration, settings: ATVSettings) {
        self.configuration = configuration
        self.settings = settings
        let audio = RAOPAudioController()
        self.raopAudio = audio
        self.raopCapabilities = StaticCapabilities([
            .audio(.volume): CapabilityInfo(state: .available),
            .audio(.setVolume): CapabilityInfo(state: .available),
            .audio(.volumeUp): CapabilityInfo(state: .available),
            .audio(.volumeDown): CapabilityInfo(state: .available),
        ])
        audio.activeClient = { [weak self] in
            self?.lock.withLock { self?.raopClient }
        }
    }

    // MARK: - Capabilities

    func capabilityInfo(_ capability: Capability) -> CapabilityInfo {
        switch capability {
        case .stream(.playURL):
            return Self.playURLCapability(configuration.service(for: .airPlay))
        case .stream(.streamFile):
            return Self.streamFileCapability(configuration.service(for: .raop))
        default:
            return CapabilityInfo(state: .unsupported)
        }
    }

    func allCapabilities(includeUnsupported: Bool) -> [Capability: CapabilityInfo] {
        var result: [Capability: CapabilityInfo] = [:]
        for capability in StreamCapability.allCases.map(Capability.stream) {
            let info = capabilityInfo(capability)
            if includeUnsupported || info.state != .unsupported {
                result[capability] = info
            }
        }
        return result
    }

    func inState(_ states: [CapabilityState], capabilities: Capability...) -> Bool {
        capabilities.allSatisfy { states.contains(capabilityInfo($0).state) }
    }

    static func playURLCapability(_ service: ServiceInfo?) -> CapabilityInfo {
        guard let service, service.enabled else { return CapabilityInfo(state: .unsupported) }
        let features = AirPlaySupport.property(service.properties, keys: ["features", "ft"])
        let flags = (try? AirPlayFeatureFlags.parse(features)) ?? []
        if flags.contains(.supportsAirPlayVideoV1) || flags.contains(.supportsAirPlayVideoV2) {
            return CapabilityInfo(state: .available)
        }
        return CapabilityInfo(state: .unavailable)
    }

    static func streamFileCapability(_ service: ServiceInfo?) -> CapabilityInfo {
        guard let service, service.enabled else { return CapabilityInfo(state: .unsupported) }
        return CapabilityInfo(state: .available)
    }

    // MARK: - Play URL

    func playURL(_ url: URL, position: TimeInterval) async throws(ATVError) {
        guard let service = configuration.service(for: .airPlay), service.enabled else {
            throw ATVError.noService("No enabled AirPlay service to play URLs")
        }
        guard url.isFileURL || ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw ATVError.invalidConfig("playURL needs an http(s) or file URL, got \(url)")
        }
        let credentials = try AirPlayStreamAuth.credentials(for: service, settings: settings)
        let rtsp = RTSPSession(host: configuration.address, port: service.port, group: group)
        let id = register(rtsp)
        var server: LocalFileServer?
        var timing: RAOPTimingServer?
        var streamProtocol: (any RAOPStreamProtocol)?
        do throws(ATVError) {
            try await rtsp.connect()
            var target = url.absoluteString
            if url.isFileURL {
                guard FileManager.default.isReadableFile(atPath: url.path) else {
                    throw ATVError.invalidConfig("Cannot read \(url.path)")
                }
                let fileServer = LocalFileServer(fileURL: url, host: rtsp.localIP, group: group)
                server = fileServer
                try await fileServer.start()
                target = fileServer.fileAddress
            }
            let context = RAOPStreamContext()
            context.credentials = credentials
            let created = makeProtocol(
                service: service,
                preferred: settings.protocols.airplay.airPlayVersion,
                context: context,
                rtsp: rtsp
            )
            streamProtocol = created
            let timingServer = try await RAOPTimingServer.start(host: rtsp.localIP, port: 0, group: group)
            timing = timingServer
            try await AirPlayPlayer(rtsp: rtsp, streamProtocol: created)
                .play(url: target, position: position, timingPort: timingServer.port)
        } catch {
            await cleanUp(id: id, rtsp: rtsp, streamProtocol: streamProtocol, timing: timing, server: server)
            throw error
        }
        await cleanUp(id: id, rtsp: rtsp, streamProtocol: streamProtocol, timing: timing, server: server)
    }

    private func cleanUp(
        id: UUID,
        rtsp: RTSPSession,
        streamProtocol: (any RAOPStreamProtocol)?,
        timing: RAOPTimingServer?,
        server: LocalFileServer?
    ) async {
        await streamProtocol?.teardown()
        await timing?.close()
        await server?.close()
        unregister(id)
        await rtsp.close()
    }

    // MARK: - RAOP

    func streamFile(_ fileURL: URL, metadata: MediaMetadata?) async throws(ATVError) {
        let localURL: URL
        var downloaded: URL?
        if fileURL.isFileURL {
            localURL = fileURL
        } else {
            let file = try await Self.download(fileURL)
            downloaded = file
            localURL = file
        }
        defer {
            if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
        }
        try await streamAudio(metadata: metadata) { format throws(ATVError) in
            try RAOPAudioSources.open(localURL, target: format)
        }
    }

    func streamPCM(
        _ frames: AsyncStream<Data>,
        format: PCMAudioFormat,
        metadata: MediaMetadata?
    ) async throws(ATVError) {
        try await streamAudio(metadata: metadata) { receiverFormat throws(ATVError) in
            guard format == receiverFormat else {
                throw ATVError.notSupported("PCM format \(format) does not match receiver format \(receiverFormat)")
            }
            return PCMStreamSource(frames, format: format)
        }
    }

    private func streamAudio(
        metadata: MediaMetadata?,
        makeSource: (PCMAudioFormat) throws(ATVError) -> any RAOPAudioSource
    ) async throws(ATVError) {
        guard let service = configuration.service(for: .raop), service.enabled else {
            throw ATVError.noService("No enabled RAOP service to stream audio")
        }
        try acquire()
        let rtsp = RTSPSession(host: configuration.address, port: service.port, group: group)
        let id = register(rtsp)
        var source: (any RAOPAudioSource)?
        do throws(ATVError) {
            try await rtsp.connect()
            let context = RAOPStreamContext()
            context.credentials = try AirPlayStreamAuth.credentials(for: service, settings: settings)
            context.password = settings.protocols.raop.password ?? service.password
            let client = RAOPStreamClient(
                rtsp: rtsp,
                context: context,
                streamProtocol: makeProtocol(
                    service: service,
                    preferred: settings.protocols.raop.protocolVersion,
                    context: context,
                    rtsp: rtsp
                ),
                settings: settings,
                group: group
            )
            lock.withLock { raopClient = client }
            try await client.initialize(properties: service.properties)
            let audioSource = try makeSource(context.format)
            source = audioSource
            var playMetadata = metadata
            if playMetadata == nil {
                playMetadata = await audioSource.metadata()
            }
            let deferredVolume = await raopAudio.prepare(client: client)
            try await client.sendAudio(audioSource, metadata: playMetadata ?? MediaMetadata(), volume: deferredVolume)
        } catch {
            await finishAudio(id: id, rtsp: rtsp, source: source)
            throw error
        }
        await finishAudio(id: id, rtsp: rtsp, source: source)
    }

    private func finishAudio(id: UUID, rtsp: RTSPSession, source: (any RAOPAudioSource)?) async {
        await source?.close()
        let client = lock.withLock {
            defer {
                raopClient = nil
                isStreamingAudio = false
            }
            return raopClient
        }
        await client?.close()
        unregister(id)
        await rtsp.close()
    }

    private func acquire() throws(ATVError) {
        let acquired = lock.withLock {
            guard !isStreamingAudio else { return false }
            isStreamingAudio = true
            return true
        }
        guard acquired else {
            throw ATVError.invalidState("Already streaming audio to this device")
        }
    }

    private func makeProtocol(
        service: ServiceInfo,
        preferred: AirPlayVersion,
        context: RAOPStreamContext,
        rtsp: RTSPSession
    ) -> any RAOPStreamProtocol {
        let codec = settings.protocols.raop.audioCodec
        switch AirPlaySupport.protocolVersion(service: service, preferred: preferred) {
        case .v1:
            return AirPlayV1StreamProtocol(context: context, rtsp: rtsp, codec: codec)
        case .v2:
            return AirPlayV2StreamProtocol(context: context, rtsp: rtsp, codec: codec, settings: settings, group: group)
        }
    }

    private static func download(_ url: URL) async throws(ATVError) -> URL {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw ATVError.invalidConfig("streamFile needs a file or http(s) URL, got \(url)")
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw ATVError.http(statusCode: http.statusCode, message: "Download of \(url) failed")
            }
            let name = url.lastPathComponent.isEmpty ? "stream" : url.lastPathComponent
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("swiftatv-\(UUID().uuidString)-\(name)")
            try data.write(to: file)
            return file
        } catch let error as ATVError {
            throw error
        } catch {
            throw ATVError.wrap(error)
        }
    }

    // MARK: - Lifecycle

    private func register(_ rtsp: RTSPSession) -> UUID {
        let id = UUID()
        lock.withLock { sessions[id] = rtsp }
        return id
    }

    private func unregister(_ id: UUID) {
        _ = lock.withLock { sessions.removeValue(forKey: id) }
    }

    func close() async {
        let (active, client) = lock.withLock { (Array(sessions.values), raopClient) }
        client?.stop()
        for session in active {
            await session.close()
        }
    }
}

/// RAOP volume, applied to the active stream or kept for the next one, as pyatv's `RaopAudio`.
internal final class RAOPAudioController: AudioController, @unchecked Sendable {
    static let initialVolume: Float = 33

    private let lock = NSLock()
    private var dbfs: Double?
    private var continuations: [UUID: AsyncStream<Float>.Continuation] = [:]
    var activeClient: @Sendable () -> RAOPStreamClient? = { nil }

    var volume: Float {
        get async { currentVolume }
    }

    private var currentVolume: Float {
        lock.withLock { dbfs.map { Float(AirPlayVolume.percent(fromDBFS: $0)) } ?? Self.initialVolume }
    }

    var volumeStream: AsyncStream<Float> {
        AsyncStream { continuation in
            let id = UUID()
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                _ = self?.lock.withLock { self?.continuations.removeValue(forKey: id) }
            }
        }
    }

    var outputDevices: [OutputDevice] { get async { [] } }
    var outputDevicesStream: AsyncStream<[OutputDevice]> { AsyncStream { $0.finish() } }

    func setVolume(_ level: Float, device: OutputDevice?) async throws(ATVError) {
        let clamped = Double(max(0, min(level, 100)))
        let value = AirPlayVolume.dbfs(fromPercent: clamped)
        if let client = activeClient() {
            try await client.setVolume(value)
        }
        let (percent, listeners) = lock.withLock {
            dbfs = value
            return (Float(AirPlayVolume.percent(fromDBFS: value)), Array(continuations.values))
        }
        listeners.forEach { $0.yield(percent) }
    }

    func volumeUp() async throws(ATVError) {
        try await setVolume(min(currentVolume + 5, 100), device: nil)
    }

    func volumeDown() async throws(ATVError) {
        try await setVolume(max(currentVolume - 5, 0), device: nil)
    }

    /// Picks the starting volume; returns a volume to apply after RECORD when setting it now fails.
    func prepare(client: RAOPStreamClient) async -> Double? {
        let hasChanged = lock.withLock { dbfs != nil }
        if !hasChanged, let initial = client.info["initialVolume"] as? Double {
            lock.withLock { dbfs = initial }
            client.context.volume = initial
            return nil
        }
        let target = lock.withLock { dbfs } ?? AirPlayVolume.dbfs(fromPercent: Double(Self.initialVolume))
        do {
            try await client.setVolume(target)
            lock.withLock { dbfs = target }
            return nil
        } catch {
            return target
        }
    }

    func addOutputDevices(_ deviceIDs: [String]) async throws(ATVError) {
        throw ATVError.notSupported("RAOP has no output devices")
    }

    func removeOutputDevices(_ deviceIDs: [String]) async throws(ATVError) {
        throw ATVError.notSupported("RAOP has no output devices")
    }

    func setOutputDevices(_ deviceIDs: [String]) async throws(ATVError) {
        throw ATVError.notSupported("RAOP has no output devices")
    }
}

/// Fixed capability states.
internal struct StaticCapabilities: CapabilityProvider {
    let states: [Capability: CapabilityInfo]

    init(_ states: [Capability: CapabilityInfo]) {
        self.states = states
    }

    func capabilityInfo(_ capability: Capability) -> CapabilityInfo {
        states[capability] ?? CapabilityInfo(state: .unsupported)
    }

    func allCapabilities(includeUnsupported: Bool) -> [Capability: CapabilityInfo] {
        includeUnsupported ? states.merging(unsupportedStates()) { current, _ in current } : states
    }

    func inState(_ states: [CapabilityState], capabilities: Capability...) -> Bool {
        capabilities.allSatisfy { states.contains(capabilityInfo($0).state) }
    }

    private func unsupportedStates() -> [Capability: CapabilityInfo] {
        Dictionary(uniqueKeysWithValues: Capability.allCases.map { ($0, CapabilityInfo(state: .unsupported)) })
    }
}
