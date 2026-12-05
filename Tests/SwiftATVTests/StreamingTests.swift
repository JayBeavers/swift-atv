import Foundation
import Testing

@testable import SwiftATV

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("RAOP parsers (pyatv test_parsers.py)")
struct RAOPParserTests {
    @Test(
        "Audio properties default and override",
        arguments: [
            ([:], PCMAudioFormat(sampleRate: 44100, channels: 2, bytesPerChannel: 2)),
            (["sr": "22050"], PCMAudioFormat(sampleRate: 22050, channels: 2, bytesPerChannel: 2)),
            (["ch": "4"], PCMAudioFormat(sampleRate: 44100, channels: 4, bytesPerChannel: 2)),
            (["ss": "32"], PCMAudioFormat(sampleRate: 44100, channels: 2, bytesPerChannel: 4)),
        ]
    )
    func audioProperties(properties: [String: String], expected: PCMAudioFormat) throws {
        #expect(try PCMAudioFormat.receiverFormat(properties) == expected)
    }

    @Test("Invalid audio properties throw", arguments: [["sr": "abc"], ["ch": "cde"], ["ss": "fgh"]])
    func invalidAudioProperty(properties: [String: String]) {
        #expect(throws: ATVError.self) { try PCMAudioFormat.receiverFormat(properties) }
    }

    @Test("Encryption types")
    func encryptionTypes() {
        #expect(RAOPEncryptionTypes.parse(["et": "0"]) == .unencrypted)
        #expect(RAOPEncryptionTypes.parse(["et": "1"]) == .rsa)
        #expect(RAOPEncryptionTypes.parse(["et": "3"]) == .fairPlay)
        #expect(RAOPEncryptionTypes.parse(["et": "4"]) == .mfiSAP)
        #expect(RAOPEncryptionTypes.parse(["et": "5"]) == .fairPlaySAPv25)
        #expect(RAOPEncryptionTypes.parse(["et": "0,1"]) == [.unencrypted, .rsa])
        #expect(RAOPEncryptionTypes.parse([:]) == .unknown)
        #expect(RAOPEncryptionTypes.parse(["et": ""]) == .unknown)
        #expect(RAOPEncryptionTypes.parse(["et": "foobar"]) == .unknown)
        #expect(RAOPEncryptionTypes.parse(["et": "0,1000"]) == .unencrypted)
    }

    @Test("Metadata types")
    func metadataTypes() {
        #expect(RAOPMetadataTypes.parse([:]) == .notSupported)
        #expect(RAOPMetadataTypes.parse(["md": "0"]) == .text)
        #expect(RAOPMetadataTypes.parse(["md": "1"]) == .artwork)
        #expect(RAOPMetadataTypes.parse(["md": "0,1,2"]) == [.text, .artwork, .progress])
    }

    @Test("Auth-setup only for AirPort units with MFiSAP")
    func authSetupRequirement() {
        #expect(RAOPStreamClient.requiresAuthSetup(["et": "0,4", "am": "AirPort10,115"]))
        #expect(!RAOPStreamClient.requiresAuthSetup(["et": "0,4", "am": "AudioAccessory5,1"]))
        #expect(!RAOPStreamClient.requiresAuthSetup(["et": "0", "am": "AirPort10,115"]))
    }

    @Test("Service names split on @ into MAC identifier and display name")
    func serviceName() {
        #expect(RAOPServiceName.displayName(from: "AABBCCDDEEFF@Living Room") == "Living Room")
        #expect(RAOPServiceName.displayName(from: "Living Room") == "Living Room")
        #expect(RAOPServiceName.identifier(from: "aabbccddeeff@Living Room") == "AA:BB:CC:DD:EE:FF")
        #expect(RAOPServiceName.identifier(from: "Living Room") == nil)
        #expect(RAOPServiceName.identifier(from: "XYZ@Living Room") == nil)
    }

    @Test("Volume maps between percent and dBFS like pyatv")
    func volume() {
        #expect(AirPlayVolume.dbfs(fromPercent: 0) == -144)
        #expect(AirPlayVolume.dbfs(fromPercent: 100) == 0)
        #expect(AirPlayVolume.dbfs(fromPercent: 50) == -15)
        #expect(AirPlayVolume.percent(fromDBFS: -15) == 50)
        #expect(AirPlayVolume.percent(fromDBFS: -30) == 0)
        #expect(AirPlayVolume.percent(fromDBFS: -144) == 0)
    }
}

@Suite("RAOP packets and timing")
struct RAOPPacketTests {
    @Test("NTP conversions match pyatv timing.py")
    func timing() {
        let ntp = RAOPTiming.ntp(fromMicroseconds: 1_700_000_000_123_456)
        #expect(ntp == 0xE8FE_6F80_1F9A_CFFA)
        #expect(RAOPTiming.timestamp(fromNTP: ntp, rate: 44100) == 172_386_406_085_443)
        #expect(RAOPTiming.milliseconds(fromTimestamp: 44100, rate: 44100) == 1000)
        #expect(RAOPTiming.milliseconds(fromTimestamp: 22050, rate: 44100) == 500)
        let parts = RAOPTiming.parts(ntp)
        #expect(parts.seconds == 0xE8FE_6F80)
        #expect(parts.fraction == 0x1F9A_CFFA)
    }

    @Test("Audio header layout")
    func audioHeader() {
        let header = RAOPPacket.audioHeader(first: true, sequence: 0x1234, timestamp: 0xAABB_CCDD, ssrc: 0x0102_0304)
        #expect(header.hex == "80e01234aabbccdd01020304")
        #expect(RAOPPacket.audioHeader(first: false, sequence: 1, timestamp: 0, ssrc: 0)[1] == 0x60)
    }

    @Test("Sync packet layout")
    func syncPacket() {
        let packet = RAOPPacket.sync(first: true, rtpTime: 100_000, latency: 66150, ntp: 0x1122_3344_5566_7788)
        #expect(packet.hex == "90d400070000843a1122334455667788000186a0")
        #expect(RAOPPacket.sync(first: false, rtpTime: 0, latency: 0, ntp: 0)[0] == 0x80)
    }

    @Test("Timing response echoes the request send time")
    func timingResponse() throws {
        var request = Data([0x80, 0xD2, 0x00, 0x07])
        request.append(Data(count: 20))
        request.append(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04]))
        let decoded = try #require(RAOPPacket.decodeTimingRequest(request))
        #expect(decoded.sendTimeSeconds == 0xDEAD_BEEF)
        let response = RAOPPacket.timingResponse(to: decoded, receivedAt: 0x0000_0001_0000_0002)
        #expect(response.count == 32)
        #expect(response.prefix(4).hex == "80d30007")
        #expect(response[8..<16].hex == "deadbeef01020304")
        #expect(response[16..<32].hex == "00000001000000020000000100000002")
    }

    @Test("Retransmit request decodes and reply wraps the original packet")
    func retransmit() throws {
        let request = Data([0x80, 0xD5, 0x00, 0x01, 0x12, 0x34, 0x00, 0x02])
        let decoded = try #require(RAOPPacket.decodeRetransmitRequest(request))
        #expect(decoded == RAOPPacket.RetransmitRequest(lostSequence: 0x1234, lostPackets: 2))
        #expect(RAOPPacket.decodeRetransmitRequest(Data([0x80, 0xD4, 0, 0, 0, 0, 0, 0])) == nil)
        let original = Data([0x80, 0x60, 0x12, 0x34, 0xAA])
        #expect(RAOPPacket.retransmitReply(for: original).hex == "80d61234" + "8060123" + "4aa")
    }

    @Test("Packet FIFO drops the oldest insert past its limit (pyatv test_fifo.py)")
    func fifo() {
        var fifo = RAOPPacketFIFO(limit: 2)
        fifo.insert(Data([1]), for: 1)
        fifo.insert(Data([2]), for: 2)
        fifo.insert(Data([3]), for: 3)
        #expect(fifo.count == 2)
        #expect(fifo[1] == nil)
        #expect(fifo[2] == Data([2]))
        #expect(fifo[3] == Data([3]))
        fifo.removeAll()
        #expect(fifo.count == 0)
    }

    @Test("Stream context tracks RTP time, padding and position")
    func context() {
        let context = RAOPStreamContext()
        context.reset(sequence: 10, ntp: RAOPTiming.ntp(fromMicroseconds: 1_000_000))
        #expect(context.rtpSequence == 10)
        #expect(context.latency == 66150)
        #expect(context.rtpTime == 66150)
        #expect(context.packetSize == 352 * 4)
        context.advance(frames: 44100, padding: false)
        #expect(context.rtpSequence == 11)
        #expect(context.position == 1.0)
        context.advance(frames: 352, padding: true)
        #expect(context.paddingSent == 352)
    }
}

@Suite("RAOP audio framing")
struct RAOPAudioFramingTests {
    @Test("Short PCM packets are padded with silence")
    func padding() {
        #expect(RAOPAudioEncoder.paddedPCM(Data([1, 2]), packetSize: 4) == Data([1, 2, 0, 0]))
        #expect(RAOPAudioEncoder.paddedPCM(Data([1, 2, 3, 4]), packetSize: 4) == Data([1, 2, 3, 4]))
    }

    @Test("PCM payload is passed through")
    func pcmPayload() throws {
        let frames = Data([1, 2, 3, 4])
        #expect(try RAOPAudioEncoder.payload(for: frames, codec: .pcm, format: .cdQuality) == frames)
    }

    @Test("Uncompressed ALAC frame matches the RAOP-Player bit layout")
    func alacOneFrame() throws {
        let pcm = Data([0x34, 0x12, 0xCD, 0xAB])
        let alac = try RAOPAudioEncoder.uncompressedALAC(pcm, format: .cdQuality)
        #expect(alac.hex == "200012000000022469579bc0")
    }

    @Test("Full ALAC packet header carries the 352-frame count")
    func alacPacketHeader() throws {
        let alac = try RAOPAudioEncoder.uncompressedALAC(Data(count: 352 * 4), format: .cdQuality)
        #expect(alac.prefix(8).hex == "200012000002c000")
        #expect(alac.suffix(2).hex == "01c0")
        #expect(alac.count == 1416)
    }

    @Test("ALAC rejects formats it cannot frame")
    func alacRejects24Bit() {
        #expect(throws: ATVError.self) {
            try RAOPAudioEncoder.uncompressedALAC(Data(count: 6), format: PCMAudioFormat(bytesPerChannel: 3))
        }
    }

    @Test("ANNOUNCE SDP matches pyatv's payload for L16")
    func announcePCM() {
        let sdp = RAOPAnnounce.sdp(
            sessionID: 1234,
            localIP: "10.0.0.2",
            remoteIP: "10.0.0.3",
            format: .cdQuality,
            codec: .pcm
        )
        let expected =
            "v=0\r\no=iTunes 1234 0 IN IP4 10.0.0.2\r\ns=iTunes\r\nc=IN IP4 10.0.0.3\r\nt=0 0\r\n"
            + "m=audio 0 RTP/AVP 96\r\na=rtpmap:96 L16/44100/2\r\n"
            + "a=fmtp:96 352 0 16 40 10 14 2 255 0 0 44100\r\n"
        #expect(sdp == expected)
    }

    @Test("ANNOUNCE SDP names AppleLossless for ALAC")
    func announceALAC() {
        let sdp = RAOPAnnounce.sdp(
            sessionID: 1,
            localIP: "a",
            remoteIP: "b",
            format: .cdQuality,
            codec: .alac
        )
        #expect(sdp.contains("a=rtpmap:96 AppleLossless\r\n"))
    }

    @Test("Transport header parsing (pyatv airplayv1.parse_transport)")
    func transport() {
        let parsed = RAOPAnnounce.parseTransport(
            "RTP/AVP/UDP;unicast;mode=record;server_port=6000;control_port=6001;timing_port=6002"
        )
        #expect(parsed.params == ["RTP/AVP/UDP", "unicast"])
        #expect(parsed.options["mode"] == "record")
        #expect(parsed.options["server_port"] == "6000")
        #expect(parsed.options["control_port"] == "6001")
        #expect(parsed.options["timing_port"] == "6002")
    }

    @Test("DMAP metadata container")
    func dmap() {
        let data = DMAPTag.metadata(MediaMetadata(title: "Title", artist: "Artist", album: "Album"))
        var expected = Data("mlit".utf8) + Data([0, 0, 0, 40])
        expected += Data("minm".utf8) + Data([0, 0, 0, 5]) + Data("Title".utf8)
        expected += Data("asal".utf8) + Data([0, 0, 0, 5]) + Data("Album".utf8)
        expected += Data("asar".utf8) + Data([0, 0, 0, 6]) + Data("Artist".utf8)
        #expect(data == expected)
        #expect(DMAPTag.string("minm", "é").suffix(6) == Data([0, 0, 0, 2, 0xC3, 0xA9]))
    }

    @Test("AirPlay 2 audio packets are sealed with header AAD and carry the nonce counter")
    func encryptedPacket() throws {
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        let header = RAOPPacket.audioHeader(first: false, sequence: 5, timestamp: 0x1000, ssrc: 0xABCD)
        let audio = Data(repeating: 0x55, count: 32)
        let packet = try AirPlayV2StreamProtocol.encryptedPacket(header: header, audio: audio, key: key, counter: 3)
        #expect(packet.prefix(12) == header)
        #expect(packet.suffix(8).hex == "0300000000000000")
        let sealed = packet[12..<(packet.count - 8)]
        let box = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: Data(count: 4) + packet.suffix(8)),
            ciphertext: sealed.prefix(audio.count),
            tag: sealed.suffix(16)
        )
        #expect(try ChaChaPoly.open(box, using: key, authenticating: header[4..<12]) == audio)
    }
}

@Suite("RTSP session wire format")
struct RTSPWireFormatTests {
    @Test("Requests carry sorted headers and Content-Length")
    func buildRequest() {
        let request = RTSPSession.buildRequest(
            method: "SET_PARAMETER",
            uri: "rtsp://10.0.0.2/1",
            protocolVersion: "RTSP/1.0",
            headers: ["CSeq": "3", "Content-Type": "text/parameters"],
            body: Data("volume: -15.0".utf8)
        )
        let text = String(decoding: request, as: UTF8.self)
        #expect(
            text
                == "SET_PARAMETER rtsp://10.0.0.2/1 RTSP/1.0\r\nCSeq: 3\r\nContent-Type: text/parameters\r\n"
                + "Content-Length: 13\r\n\r\nvolume: -15.0"
        )
    }

    @Test("Session headers match pyatv's RtspSession.exchange")
    func sessionHeaders() {
        let rtsp = RTSPSession(host: "127.0.0.1", port: 1, sessionID: 1, dacpID: "ABCDEF", activeRemote: 42)
        #expect(
            rtsp.sessionHeaders(cSeq: 0) == [
                "CSeq": "0", "DACP-ID": "ABCDEF", "Active-Remote": "42", "Client-Instance": "ABCDEF",
            ]
        )
    }

    @Test("Digest authorization matches pyatv get_digest_payload")
    func digest() throws {
        let info = RTSPDigestInfo(username: "pyatv", realm: "raop", password: "secret", nonce: "abc123")
        #expect(
            info.authorization(method: "ANNOUNCE", uri: "rtsp://10.0.0.2/1234")
                == "Digest username=\"pyatv\", realm=\"raop\", nonce=\"abc123\", uri=\"rtsp://10.0.0.2/1234\", "
                + "response=\"e79f06db2f6b3dad0cca1a3299b624a9\""
        )
        let parsed = try #require(
            RTSPDigestInfo.parse(wwwAuthenticate: "Digest realm=\"raop\", nonce=\"abc123\"", password: "secret")
        )
        #expect(parsed.realm == "raop")
        #expect(parsed.nonce == "abc123")
    }

    @Test("RTP-Info headers and artwork content type")
    func rtpInfo() {
        #expect(
            RTSPSession.rtpInfoHeaders(rtspSession: 9, sequence: 10, rtpTime: 11) == [
                "Session": "9", "RTP-Info": "seq=10;rtptime=11",
            ]
        )
        #expect(RTSPSession.imageContentType(Data([0x89, 0x50, 0x4E, 0x47])) == "image/png")
        #expect(RTSPSession.imageContentType(Data([0xFF, 0xD8])) == "image/jpeg")
    }

    @Test("auth-setup body is the unencrypted flag plus a static Curve25519 key")
    func authSetupBody() {
        #expect(RTSPSession.authSetupBody.count == 33)
        #expect(RTSPSession.authSetupBody.prefix(3).hex == "015902")
    }

    @Test("Transient pair-setup M1 sets the transient flag")
    func transientM1() {
        #expect(AirPlayStreamAuth.transientM1().hex == "000100060101130110")
    }

    @Test("Credential selection follows pyatv extract_credentials")
    func credentialSelection() throws {
        let coreUtils = ServiceInfo(protocol: .raop, port: 7000, properties: ["ft": "0x0,0x10000"])
        #expect(
            try AirPlayStreamAuth.credentials(for: coreUtils, settings: ATVSettings()).authenticationType == .transient)
        let plain = ServiceInfo(protocol: .raop, port: 7000, properties: ["ft": "0x5A7FFFF7"])
        #expect(try AirPlayStreamAuth.credentials(for: plain, settings: ATVSettings()).authenticationType == .null)
        var settings = ATVSettings()
        settings.setCredentials("not-valid", for: .raop)
        #expect(throws: ATVError.self) { try AirPlayStreamAuth.credentials(for: plain, settings: settings) }
    }

    @Test("Streaming falls back to Companion HAP credentials")
    func companionCredentialFallback() throws {
        let service = ServiceInfo(protocol: .raop, port: 7000, properties: ["ft": "0x0,0x10000"])
        var settings = ATVSettings()
        settings.setCredentials("01:02:03:04", for: .companion)
        #expect(try AirPlayStreamAuth.credentials(for: service, settings: settings).authenticationType == .hap)
        settings.setCredentials("05:06:07:08", for: .airPlay)
        #expect(try AirPlayStreamAuth.credentials(for: service, settings: settings).ltpk == Data([0x05]))
    }
}

@Suite("AirPlay play URL")
struct AirPlayPlayURLTests {
    @Test("AirPlay 1 /play body matches pyatv")
    func v1Body() {
        let body = AirPlayStreamRequests.v1PlayBody(url: "http://host/a.mp4", position: 12.5, sessionID: "S")
        #expect(body["Content-Location"] as? String == "http://host/a.mp4")
        #expect(body["Start-Position"] as? Double == 12.5)
        #expect(body["X-Apple-Session-ID"] as? String == "S")
        #expect(AirPlayStreamRequests.v1PlayHeaders["User-Agent"] == "MediaControl/1.0")
    }

    @Test("AirPlay 2 /play body has pyatv's keys and encodes as a binary plist")
    func v2Body() throws {
        let body = AirPlayStreamRequests.v2PlayBody(
            url: "http://host/a.mp4",
            position: 3,
            uuid: "U",
            identity: ClientIdentitySettings()
        )
        let pyatvKeys: Set<String> = [
            "Content-Location", "Start-Position-Seconds", "uuid", "streamType", "mediaType",
            "mightSupportStorePastisKeyRequests", "playbackRestrictions", "secureConnectionMs", "volume",
            "infoMs", "connectMs", "authMs", "bonjourMs", "referenceRestrictions", "SenderMACAddress", "model",
            "postAuthMs", "clientBundleID", "clientProcName", "osBuildVersion", "rate",
        ]
        #expect(Set(body.keys) == pyatvKeys)
        #expect(body["Start-Position-Seconds"] as? Double == 3)
        let encoded = try RTSPSession.binaryPlist(body)
        #expect(encoded.prefix(6) == Data("bplist".utf8))
        #expect(RTSPSession.decodePlist(encoded)?["mediaType"] as? String == "file")
        #expect(AirPlayStreamRequests.v2PlayHeaders(sessionID: "s")["X-Apple-Stream-ID"] == "1")
    }

    @Test("Remote-control stream SETUP asks for a type 130 stream")
    func remoteControlStream() {
        let streams = AirPlayStreamRequests.remoteControlStreamBody(channelID: "C", clientUUID: "U")["streams"]
        let stream = (streams as? [[String: any Sendable]])?.first
        #expect(stream?["type"] as? Int == 130)
        #expect(stream?["controlType"] as? Int == 1)
        #expect(stream?["clientTypeUUID"] as? String == "A6B27562-B43A-4F2D-B75F-82391E250194")
    }

    @Test("Play-queue commands queue the URL with a CMTime start, then play")
    func playQueueCommands() {
        let commands = AirPlayStreamRequests.playQueueCommands(url: "http://a/b.mp4", position: 1.5, itemUUID: "I")
        #expect(commands.map { $0["type"] as? String } == ["insertPlayQueueItem", "setProperty", "setRate"])
        let item = commands[0]["item"] as? [String: any Sendable]
        #expect(item?["Content-Location"] as? String == "http://a/b.mp4")
        let start = item?["Start-Position"] as? [String: any Sendable]
        #expect(start?["value"] as? Int == 1500)
        #expect(start?["timescale"] as? Int == 1000)
        #expect(start?["flags"] as? Int == 1)
        let noStart = AirPlayStreamRequests.playQueueCommands(url: "u", position: 0, itemUUID: "I")
        #expect((noStart[0]["item"] as? [String: any Sendable])?["Start-Position"] == nil)
    }

    @Test("Event-channel commands decode the nested playbackState")
    func playbackStateEvent() throws {
        let nested = try RTSPSession.binaryPlist(["type": "playbackState", "name": "playing"])
        let body = try RTSPSession.binaryPlist(["params": ["data": nested]])
        #expect(AirPlayStreamRequests.playbackState(fromEventBody: body) == "playing")
        let other = try RTSPSession.binaryPlist(["params": ["data": try RTSPSession.binaryPlist(["type": "x"])]])
        #expect(AirPlayStreamRequests.playbackState(fromEventBody: other) == nil)
        #expect(AirPlayStreamRequests.playbackState(fromEventBody: Data()) == nil)
    }

    @Test("Queued playback ends when started media stops or the channel closes")
    func queuedPlaybackEnds() async throws {
        for end in [AirPlayPlaybackEvent.state("stopped"), .closed, .startTimedOut] {
            let (events, continuation) = AsyncStream.makeStream(of: AirPlayPlaybackEvent.self)
            continuation.yield(.state("loading"))
            continuation.yield(.state("playing"))
            continuation.yield(end)
            if end == .startTimedOut { continuation.finish() }
            try await AirPlayPlayer.waitForQueuedMedia(events)
        }
    }

    @Test("Queued playback fails when media never starts")
    func queuedPlaybackNeverStarts() async {
        for end in [AirPlayPlaybackEvent.state("stopped"), .closed, .startTimedOut] {
            let (events, continuation) = AsyncStream.makeStream(of: AirPlayPlaybackEvent.self)
            continuation.yield(.state("loading"))
            continuation.yield(end)
            await #expect(throws: ATVError.self) { try await AirPlayPlayer.waitForQueuedMedia(events) }
        }
    }

    @Test("AirPlay 2 follow-up requests start playback at rate 1")
    func v2PostPlay() {
        let uris = AirPlayStreamRequests.v2PostPlayRequests.map(\.uri)
        #expect(
            uris == [
                "/setProperty?isInterestedInDateRange", "/setProperty?actionAtItemEnd", "/rate?value=1.000000",
                "/setProperty?forwardEndTime", "/setProperty?reverseEndTime",
            ]
        )
    }

    @Test("AirPlay 2 SETUP bodies use the client identity and stream parameters")
    func v2Setup() {
        let identity = ClientIdentitySettings()
        let setup = AirPlayStreamRequests.v2SetupBody(timingPort: 1234, identity: identity, sessionUUID: "X")
        #expect(setup["timingPort"] as? Int == 1234)
        #expect(setup["timingProtocol"] as? String == "NTP")
        #expect(setup["deviceID"] as? String == identity.deviceID)
        let audio = AirPlayStreamRequests.v2AudioStreamBody(
            controlPort: 5,
            sharedKey: Data(count: 32),
            connectionID: 9,
            format: .cdQuality,
            codec: .pcm
        )
        let stream = (audio["streams"] as? [[String: any Sendable]])?.first
        #expect(stream?["ct"] as? Int == 1)
        #expect(stream?["audioFormat"] as? Int == 0x800)
        #expect(stream?["spf"] as? Int == 352)
        #expect(stream?["controlPort"] as? Int == 5)
        #expect(stream?["streamConnectionID"] as? Int == 9)
    }

    @Test("/play status handling matches pyatv's retry rules")
    func classify() {
        #expect(AirPlayPlayer.classify(200) == .success)
        #expect(AirPlayPlayer.classify(500) == .retry)
        #expect(AirPlayPlayer.classify(403) == .failure)
        #expect(AirPlayPlayer.classify(503) == .failure)
    }

    @Test("/playback-info parsing")
    func pollState() throws {
        let playing = try RTSPSession.binaryPlist(["duration": 10.0, "position": 1.0])
        #expect(AirPlayPlayer.pollState(playing) == .playing)
        #expect(AirPlayPlayer.pollState(Data()) == .notPlaying)
        let failed = try RTSPSession.binaryPlist(["error": ["code": -12, "domain": "AVFoundation"]])
        #expect(AirPlayPlayer.pollState(failed) == .failed("got error -12 (AVFoundation) when playing video"))
    }
}

@Suite("Streaming sources and local file server")
struct StreamingSourceTests {
    @Test("PCM stream source regroups chunks into whole frames")
    func pcmSource() async throws {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        continuation.yield(Data([1, 2, 3]))
        continuation.yield(Data([4, 5, 6, 7, 8, 9]))
        continuation.finish()
        let source = PCMStreamSource(stream, format: .cdQuality)
        #expect(try await source.readFrames(1) == Data([1, 2, 3, 4]))
        #expect(try await source.readFrames(4) == Data([5, 6, 7, 8]))
        #expect(try await source.readFrames(4).isEmpty)
    }

    @Test("WAV header parsing finds fmt and data chunks")
    func wavHeader() throws {
        let header = try WAVHeader.parse(Self.wav(frames: 3))
        #expect(header.format == .cdQuality)
        #expect(header.dataOffset == 44)
        #expect(header.dataLength == 12)
        #expect(throws: ATVError.self) { try WAVHeader.parse(Data("not a wav".utf8)) }
    }

    @Test("WAV source reads frames then ends")
    func wavSource() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("swiftatv-\(UUID()).wav")
        try Self.wav(frames: 3).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try WAVFileSource(url: url, target: .cdQuality)
        #expect(source.duration == 3.0 / 44100.0)
        #expect(try await source.readFrames(2).count == 8)
        #expect(try await source.readFrames(2).count == 4)
        #expect(try await source.readFrames(2).isEmpty)
        await source.close()
        #expect(throws: ATVError.self) { try WAVFileSource(url: url, target: PCMAudioFormat(sampleRate: 48000)) }
    }

    @Test("Byte ranges")
    func byteRange() {
        #expect(LocalFileServer.byteRange("bytes=0-9", size: 100) == 0...9)
        #expect(LocalFileServer.byteRange("bytes=90-", size: 100) == 90...99)
        #expect(LocalFileServer.byteRange("bytes=-10", size: 100) == 90...99)
        #expect(LocalFileServer.byteRange("bytes=50-500", size: 100) == 50...99)
        #expect(LocalFileServer.byteRange("bytes=200-", size: 100) == nil)
        #expect(LocalFileServer.byteRange(nil, size: 100) == nil)
        #expect(LocalFileServer.contentType(for: URL(fileURLWithPath: "/a/b.MP4")) == "video/mp4")
    }

    @Test("Local file server serves only its file, with ranges")
    func localServer() async throws {
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent("swiftatv test \(UUID()).mp4")
        let contents = Data((0..<200).map { UInt8($0) })
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let server = LocalFileServer(fileURL: url, host: "127.0.0.1", group: .singletonMultiThreadedEventLoopGroup)
        try await server.start()
        defer { Task { await server.close() } }
        let address = try #require(URL(string: server.fileAddress))

        let (full, fullResponse) = try await URLSession.shared.data(from: address)
        #expect((fullResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(full == contents)

        var request = URLRequest(url: address)
        request.setValue("bytes=10-19", forHTTPHeaderField: "Range")
        let (partial, partialResponse) = try await URLSession.shared.data(for: request)
        #expect((partialResponse as? HTTPURLResponse)?.statusCode == 206)
        #expect(partial == contents[10...19])

        let other = try #require(URL(string: address.absoluteString.replacingOccurrences(of: ".mp4", with: ".txt")))
        let (_, otherResponse) = try await URLSession.shared.data(from: other)
        #expect((otherResponse as? HTTPURLResponse)?.statusCode == 404)
    }

    static func wav(frames: Int) -> Data {
        var data = Data("RIFF".utf8)
        data += le32(UInt32(36 + frames * 4)) + Data("WAVEfmt ".utf8) + le32(16)
        data += le16(1) + le16(2) + le32(44100) + le32(44100 * 4) + le16(4) + le16(16)
        data += Data("data".utf8) + le32(UInt32(frames * 4)) + Data(repeating: 1, count: frames * 4)
        return data
    }

    private static func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
    private static func le32(_ value: UInt32) -> Data { le16(UInt16(value & 0xFFFF)) + le16(UInt16(value >> 16)) }
}

@Suite("Stream facade wiring")
struct StreamFacadeTests {
    static let config = AppleTVConfiguration(
        address: "192.0.2.1",
        name: "Test",
        services: [
            ServiceInfo(protocol: .airPlay, port: 7000, properties: ["features": "0x5A7FFFF7,0x1E"]),
            ServiceInfo(protocol: .raop, port: 7000, properties: ["md": "0,1,2"]),
        ]
    )

    @Test("Capabilities report play URL and stream file from discovered services")
    func capabilities() {
        let facade = FacadeAppleTV(configuration: Self.config, settings: ATVSettings())
        #expect(facade.capabilities.capabilityInfo(.stream(.playURL)).state == .available)
        #expect(facade.capabilities.capabilityInfo(.stream(.streamFile)).state == .available)

        let bare = FacadeAppleTV(
            configuration: AppleTVConfiguration(address: "192.0.2.2", name: "Bare"),
            settings: ATVSettings()
        )
        #expect(bare.capabilities.capabilityInfo(.stream(.playURL)).state == .unsupported)
        #expect(bare.capabilities.capabilityInfo(.stream(.streamFile)).state == .unsupported)
    }

    @Test("Play URL is unavailable without video feature flags")
    func playURLWithoutVideo() {
        let service = ServiceInfo(protocol: .airPlay, port: 7000, properties: ["features": "0x200"])
        #expect(DeviceStreamController.playURLCapability(service).state == .unavailable)
    }

    @Test("Streaming without the needed service fails before any connection")
    func missingServices() async {
        let facade = FacadeAppleTV(
            configuration: AppleTVConfiguration(address: "192.0.2.2", name: "Bare"),
            settings: ATVSettings()
        )
        await #expect(throws: ATVError.self) { try await facade.stream.playURL(URL(string: "http://a/b.mp4")!) }
        await #expect(throws: ATVError.self) { try await facade.stream.streamFile(URL(fileURLWithPath: "/tmp/a.wav")) }
    }

    @Test("RAOP connects lazily and exposes volume")
    func raopSetup() async throws {
        let facade = FacadeAppleTV(configuration: Self.config, settings: ATVSettings(), protocolPriority: [.raop])
        try await facade.setupProtocol(ServiceInfo(protocol: .raop, port: 7000))
        #expect(facade.connectedPrimaryProtocol == .raop)
        #expect(facade.capabilities.capabilityInfo(.audio(.setVolume)).state == .available)
        #expect(await facade.audio.volume == 33)
        try await facade.audio.setVolume(50)
        #expect(await facade.audio.volume == 50)
        try await facade.audio.volumeUp()
        #expect(await facade.audio.volume == 55)
        await facade.close()
    }

    @Test("Settings without a raop section still decode")
    func legacySettings() throws {
        var settings = ATVSettings()
        settings.protocols.raop.audioCodec = .alac
        let encoded = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(ATVSettings.self, from: encoded).protocols.raop.audioCodec == .alac)

        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var protocols = try #require(json["protocols"] as? [String: Any])
        protocols.removeValue(forKey: "raop")
        json["protocols"] = protocols
        let legacy = try JSONSerialization.data(withJSONObject: json)
        #expect(try JSONDecoder().decode(ATVSettings.self, from: legacy).protocols.raop == RAOPSettings())
    }
}
