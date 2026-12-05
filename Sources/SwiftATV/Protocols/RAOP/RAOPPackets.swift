import Foundation

/// NTP and RTP timestamp conversions, after pyatv's `raop/timing.py`.
internal enum RAOPTiming {
    static let ntpEpochOffset: UInt64 = 0x83AA_7E80

    static func ntpNow() -> UInt64 {
        let micros = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        return ntp(fromMicroseconds: micros)
    }

    static func ntp(fromMicroseconds micros: UInt64) -> UInt64 {
        let seconds = micros / 1_000_000
        let fraction = micros - seconds * 1_000_000
        return (seconds + ntpEpochOffset) << 32 | ((fraction << 32) / 1_000_000)
    }

    static func parts(_ ntp: UInt64) -> (seconds: UInt32, fraction: UInt32) {
        (UInt32(truncatingIfNeeded: ntp >> 32), UInt32(truncatingIfNeeded: ntp))
    }

    static func timestamp(fromNTP ntp: UInt64, rate: Int) -> UInt64 {
        ((ntp >> 16) * UInt64(rate)) >> 16
    }

    static func ntp(fromTimestamp timestamp: UInt64, rate: Int) -> UInt64 {
        ((timestamp << 16) / UInt64(rate)) << 16
    }

    static func milliseconds(fromNTP ntp: UInt64) -> UInt64 {
        ((ntp >> 10) * 1000) >> 22
    }

    static func milliseconds(fromTimestamp timestamp: UInt64, rate: Int) -> UInt64 {
        milliseconds(fromNTP: ntp(fromTimestamp: timestamp, rate: rate))
    }
}

/// RTP packet layouts used by RAOP control, timing and audio channels.
internal enum RAOPPacket {
    static let framesPerPacket = 352

    /// Timing request from the receiver, answered by the timing server.
    struct TimingRequest: Sendable, Equatable {
        let proto: UInt8
        let sendTimeSeconds: UInt32
        let sendTimeFraction: UInt32
    }

    struct RetransmitRequest: Sendable, Equatable {
        let lostSequence: UInt16
        let lostPackets: UInt16
    }

    static func header(proto: UInt8, type: UInt8, sequence: UInt16) -> Data {
        var data = Data([proto, type])
        data.appendUInt16BE(sequence)
        return data
    }

    static func audioHeader(first: Bool, sequence: UInt16, timestamp: UInt32, ssrc: UInt32) -> Data {
        var data = header(proto: 0x80, type: first ? 0xE0 : 0x60, sequence: sequence)
        data.appendUInt32BE(timestamp)
        data.appendUInt32BE(ssrc)
        return data
    }

    static func sync(first: Bool, rtpTime: UInt32, latency: UInt32, ntp: UInt64) -> Data {
        let (seconds, fraction) = RAOPTiming.parts(ntp)
        var data = header(proto: first ? 0x90 : 0x80, type: 0xD4, sequence: 0x0007)
        data.appendUInt32BE(rtpTime &- latency)
        data.appendUInt32BE(seconds)
        data.appendUInt32BE(fraction)
        data.appendUInt32BE(rtpTime)
        return data
    }

    static func decodeTimingRequest(_ data: Data) -> TimingRequest? {
        guard data.count >= 32 else { return nil }
        return TimingRequest(
            proto: data[data.startIndex],
            sendTimeSeconds: data.readUInt32BE(at: 24),
            sendTimeFraction: data.readUInt32BE(at: 28)
        )
    }

    static func timingResponse(to request: TimingRequest, receivedAt ntp: UInt64) -> Data {
        let (seconds, fraction) = RAOPTiming.parts(ntp)
        var data = header(proto: request.proto, type: 0x53 | 0x80, sequence: 7)
        data.appendUInt32BE(0)
        data.appendUInt32BE(request.sendTimeSeconds)
        data.appendUInt32BE(request.sendTimeFraction)
        data.appendUInt32BE(seconds)
        data.appendUInt32BE(fraction)
        data.appendUInt32BE(seconds)
        data.appendUInt32BE(fraction)
        return data
    }

    static func decodeRetransmitRequest(_ data: Data) -> RetransmitRequest? {
        guard data.count >= 8, data[data.startIndex + 1] & 0x7F == 0x55 else { return nil }
        return RetransmitRequest(lostSequence: data.readUInt16BE(at: 4), lostPackets: data.readUInt16BE(at: 6))
    }

    /// Resends a backlog packet wrapped in a retransmit-reply header that echoes its sequence number.
    static func retransmitReply(for packet: Data) -> Data {
        var data = Data([0x80, 0xD6])
        data.append(packet[(packet.startIndex + 2)..<(packet.startIndex + 4)])
        data.append(packet)
        return data
    }
}

/// Insertion-ordered packet backlog that drops the oldest packet past its limit.
internal struct RAOPPacketFIFO: Sendable {
    private var packets: [UInt16: Data] = [:]
    private var order: [UInt16] = []
    let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    var count: Int { packets.count }

    subscript(sequence: UInt16) -> Data? { packets[sequence] }

    mutating func insert(_ packet: Data, for sequence: UInt16) {
        if packets[sequence] != nil {
            order.removeAll { $0 == sequence }
        }
        if packets[sequence] == nil, packets.count >= limit, let oldest = order.first {
            order.removeFirst()
            packets.removeValue(forKey: oldest)
        }
        packets[sequence] = packet
        order.append(sequence)
    }

    mutating func removeAll() {
        packets.removeAll()
        order.removeAll()
    }
}

/// Mutable state for one RAOP streaming session, shared by the sender and the control channel.
internal final class RAOPStreamContext: @unchecked Sendable {
    private let lock = NSLock()

    private var _format = PCMAudioFormat.cdQuality
    private var _rtpSequence: UInt16 = 0
    private var _startTimestamp: UInt64 = 0
    private var _headTimestamp: UInt64 = 0
    private var _latency: UInt64 = 22050 + 44100
    private var _paddingSent = 0
    private var _volume: Double?

    var credentials: HAPCredentials = .none
    var password: String?
    var serverPort = 0
    var controlPort = 0
    var timingPort = 0
    var rtspSession = 0

    var format: PCMAudioFormat {
        get { lock.withLock { _format } }
        set { lock.withLock { _format = newValue } }
    }

    var volume: Double? {
        get { lock.withLock { _volume } }
        set { lock.withLock { _volume = newValue } }
    }

    var rtpSequence: UInt16 { lock.withLock { _rtpSequence } }
    var headTimestamp: UInt64 { lock.withLock { _headTimestamp } }
    var latency: UInt64 { lock.withLock { _latency } }
    var paddingSent: Int { lock.withLock { _paddingSent } }

    /// RTP time including latency.
    var rtpTime: UInt32 {
        lock.withLock { UInt32(truncatingIfNeeded: _headTimestamp &- (_startTimestamp &- _latency)) }
    }

    /// Position in seconds, excluding latency.
    var position: Double {
        lock.withLock {
            Double(RAOPTiming.milliseconds(fromTimestamp: _headTimestamp - _startTimestamp, rate: _format.sampleRate))
                / 1000.0
        }
    }

    var packetSize: Int { lock.withLock { RAOPPacket.framesPerPacket * _format.frameSize } }

    func reset(sequence: UInt16 = .random(in: 0...UInt16.max), ntp: UInt64 = RAOPTiming.ntpNow()) {
        lock.withLock {
            _rtpSequence = sequence
            _startTimestamp = RAOPTiming.timestamp(fromNTP: ntp, rate: _format.sampleRate)
            _headTimestamp = _startTimestamp
            _latency = 22050 + UInt64(_format.sampleRate)
            _paddingSent = 0
        }
    }

    func advance(frames: Int, padding: Bool) {
        lock.withLock {
            _rtpSequence &+= 1
            _headTimestamp += UInt64(frames)
            if padding { _paddingSent += frames }
        }
    }
}
