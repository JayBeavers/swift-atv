import Foundation

/// Turns little-endian PCM frames into RTP audio payloads.
internal enum RAOPAudioEncoder {
    /// Pads a short final packet with silence, as pyatv does.
    static func paddedPCM(_ frames: Data, packetSize: Int) -> Data {
        guard frames.count < packetSize else { return frames }
        return frames + Data(count: packetSize - frames.count)
    }

    static func payload(
        for frames: Data,
        codec: RAOPAudioCodec,
        format: PCMAudioFormat
    ) throws(ATVError) -> Data {
        switch codec {
        case .pcm:
            return frames
        case .alac:
            return try uncompressedALAC(frames, format: format)
        }
    }

    /// Builds an ALAC frame that stores samples verbatim (escape flag set), so no codec is needed.
    static func uncompressedALAC(_ pcm: Data, format: PCMAudioFormat) throws(ATVError) -> Data {
        guard format.bytesPerChannel == 2, (1...2).contains(format.channels) else {
            throw ATVError.notSupported("ALAC framing supports 16-bit mono or stereo, not \(format)")
        }
        let frameCount = pcm.count / format.frameSize
        var writer = BitWriter()
        writer.write(UInt32(format.channels - 1), bits: 3)  // element: SCE (mono) or CPE (stereo)
        writer.write(0, bits: 4)  // element instance tag
        writer.write(0, bits: 12)  // unused
        writer.write(1, bits: 1)  // sample count present
        writer.write(0, bits: 2)  // shift
        writer.write(1, bits: 1)  // escape: uncompressed samples follow
        writer.write(UInt32(frameCount), bits: 32)
        let bytes = [UInt8](pcm)
        for sampleIndex in stride(from: 0, to: frameCount * format.frameSize, by: 2) {
            let sample = UInt16(bytes[sampleIndex]) | UInt16(bytes[sampleIndex + 1]) << 8
            writer.write(UInt32(sample), bits: 16)
        }
        writer.write(7, bits: 3)  // end element
        return writer.data
    }
}

/// MSB-first bit writer.
internal struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var bitCount = 0

    var data: Data { Data(bytes) }

    mutating func write(_ value: UInt32, bits: Int) {
        for shift in stride(from: bits - 1, through: 0, by: -1) {
            let bit = UInt8((value >> UInt32(shift)) & 1)
            if bitCount % 8 == 0 {
                bytes.append(0)
            }
            bytes[bytes.count - 1] |= bit << UInt8(7 - bitCount % 8)
            bitCount += 1
        }
    }
}

/// SDP payload for the AirPlay 1 RTSP ANNOUNCE.
internal enum RAOPAnnounce {
    static func sdp(
        sessionID: UInt32,
        localIP: String,
        remoteIP: String,
        format: PCMAudioFormat,
        codec: RAOPAudioCodec
    ) -> String {
        let rtpmap =
            switch codec {
            case .pcm: "L16/\(format.sampleRate)/\(format.channels)"
            case .alac: "AppleLossless"
            }
        return "v=0\r\n"
            + "o=iTunes \(sessionID) 0 IN IP4 \(localIP)\r\n"
            + "s=iTunes\r\n"
            + "c=IN IP4 \(remoteIP)\r\n"
            + "t=0 0\r\n"
            + "m=audio 0 RTP/AVP 96\r\n"
            + "a=rtpmap:96 \(rtpmap)\r\n"
            + "a=fmtp:96 \(RAOPPacket.framesPerPacket) 0 \(format.bytesPerChannel * 8) 40 10 14 "
            + "\(format.channels) 255 0 0 \(format.sampleRate)\r\n"
    }

    /// Splits an RTSP `Transport` header into flags and `key=value` options.
    static func parseTransport(_ transport: String) -> (params: [String], options: [String: String]) {
        var params: [String] = []
        var options: [String: String] = [:]
        for option in transport.split(separator: ";", omittingEmptySubsequences: false) {
            let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                options[String(parts[0])] = String(parts[1])
            } else {
                params.append(String(option))
            }
        }
        return (params, options)
    }
}
