import Foundation

/// Siri button over Companion `_hidC`, and voice input as the iPhone remote sends it.
public struct CompanionSiri: SiriController, Sendable {
    private let handler: CompanionProtocolHandler

    public init(protocol handler: CompanionProtocolHandler) {
        self.handler = handler
    }

    public func siri(action: InputAction) async throws(ATVError) {
        let pressCount = action == .doubleTap ? 2 : 1
        for press in 0..<pressCount {
            try await setSiriButton(pressed: true)
            try? await Task.sleep(nanoseconds: action == .hold ? 1_000_000_000 : 20_000_000)
            try await setSiriButton(pressed: false)
            if press + 1 < pressCount {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    public func setSiriButton(pressed: Bool) async throws(ATVError) {
        _ = try await handler.sendRequest("_hidC", content: Self.buttonContent(pressed: pressed))
    }

    /// Holds Siri with `_siriStart`; the session sends 16 kHz mono Opus packets of 20 ms.
    public func startVoiceInput(format: VoiceInputFormat) async throws(ATVError) -> any VoiceInputSession {
        guard format == .opus16kHzMono else {
            throw ATVError.notSupported("Companion voice input takes VoiceInputFormat.opus16kHzMono")
        }
        let endpoints = await handler.siriEndpoints
        try await handler.subscribeEvents(["_siriEndpoint"])
        _ = try await handler.sendRequest("_siriStart", content: Self.siriContent)
        return CompanionVoiceInputSession(handler: handler, endpoints: endpoints)
    }

    /// No voice trigger ("Hey Siri"): the button is held.
    static let siriContent = OPACK.Value.dict([
        (.string("_vtDurMs"), .uint(0)),
        (.string("_vtTwoShotSec"), .uint(0)),
    ])

    internal static func buttonContent(pressed: Bool) -> OPACK.Value {
        .dictionary([
            ("_hBtS", .uint(pressed ? 1 : 2)),
            ("_hidC", .uint(UInt64(HIDCommand.siri.rawValue))),
        ])
    }
}

/// Companion Siri audio: `_siA` events of five 20 ms Opus packets, sent no faster than real time.
public final class CompanionVoiceInputSession: @unchecked Sendable, VoiceInputSession {
    static let packetsPerEvent = 5
    static let packetDuration: Duration = .milliseconds(20)

    public let format = VoiceInputFormat.opus16kHzMono
    private let handler: CompanionProtocolHandler
    private let endpoints: Int
    private let clock = ContinuousClock()
    private let lock = NSLock()
    private var pending: [Data] = []
    private var sentPackets = 0
    private var next: ContinuousClock.Instant?
    private var finished = false
    private var stateContinuations: [AsyncStream<VoiceRecordingState>.Continuation] = []

    init(handler: CompanionProtocolHandler, endpoints: Int) {
        self.handler = handler
        self.endpoints = endpoints
    }

    /// Reports `.notRecording` once the device stops listening; audio after that is dropped.
    public var recordingStateStream: AsyncStream<VoiceRecordingState> {
        let (stream, continuation) = AsyncStream.makeStream(of: VoiceRecordingState.self)
        lock.withLock { stateContinuations.append(continuation) }
        return stream
    }

    /// Takes one or more Opus packets, one per packet description.
    public func send(_ audio: Data, packetDescriptions: [VoiceInputPacketDescription]) async throws(ATVError) {
        let packets = try Self.split(audio, packetDescriptions)
        let isFinished = lock.withLock {
            pending += packets
            return finished
        }
        guard !isFinished else { throw ATVError.invalidState("Voice input session is finished") }
        try await sendEvents(all: false)
    }

    /// Sends the rest of the audio and releases Siri; keep the connection open while Siri answers.
    public func finish() async throws(ATVError) {
        let wasFinished = lock.withLock {
            defer { finished = true }
            return finished
        }
        guard !wasFinished else { return }
        defer { finishStateStreams() }
        try await sendEvents(all: true)
        let sent = lock.withLock { sentPackets }
        guard !(await deviceEnded() && sent > 0) else { return }
        _ = try await handler.sendRequest("_siriStop", content: CompanionSiri.siriContent)
        if sent == 0 { throw ATVError.invalidState("No voice audio was sent before Siri was released") }
    }

    private func sendEvents(all: Bool) async throws(ATVError) {
        while true {
            if await deviceEnded() {
                lock.withLock { pending.removeAll() }
                return
            }
            let batch: [Data]? = lock.withLock {
                guard pending.count >= Self.packetsPerEvent || (all && !pending.isEmpty) else { return nil }
                let count = min(pending.count, Self.packetsPerEvent)
                defer { pending.removeFirst(count) }
                return Array(pending.prefix(count))
            }
            guard let batch else { return }
            let now = clock.now
            let at = lock.withLock { next.map { max($0, now) } ?? now }
            try? await clock.sleep(until: at)
            try await handler.sendEvent("_siA", content: Self.audioContent(batch))
            lock.withLock {
                next = at + Self.packetDuration * batch.count
                sentPackets += batch.count
            }
        }
    }

    private func deviceEnded() async -> Bool {
        let ended = await handler.siriEndpoints != endpoints
        if ended {
            let continuations = lock.withLock { stateContinuations }
            continuations.forEach { $0.yield(.notRecording) }
        }
        return ended
    }

    private func finishStateStreams() {
        let continuations = lock.withLock {
            defer { stateContinuations.removeAll() }
            return stateContinuations
        }
        continuations.forEach { $0.finish() }
    }

    /// `_siA` content: 3 = packets back to back, 4 = linear gain, 5 = size and offset of each.
    static func audioContent(_ packets: [Data]) -> OPACK.Value {
        var offset = 0
        var sizes: [OPACK.Value] = []
        for packet in packets {
            sizes.append(.dict([(.int(1), .int(Int64(packet.count))), (.int(2), .int(Int64(offset)))]))
            offset += packet.count
        }
        return .dict([
            (.int(3), .data(packets.reduce(Data(), +))),
            (.int(4), .double(1.0)),
            (.int(5), .array(sizes)),
        ])
    }

    static func split(_ audio: Data, _ descriptions: [VoiceInputPacketDescription]) throws(ATVError) -> [Data] {
        guard !descriptions.isEmpty else {
            throw ATVError.invalidData("Companion voice input needs one packet description per Opus packet")
        }
        return try descriptions.map { description throws(ATVError) in
            let start = Int(description.startOffset)
            let end = start + Int(description.dataByteSize)
            guard start >= 0, end <= audio.count, description.dataByteSize <= UInt16.max else {
                throw ATVError.invalidData("Voice input packet description exceeds the buffer")
            }
            return audio.subdata(in: (audio.startIndex + start)..<(audio.startIndex + end))
        }
    }
}
