#if canImport(AudioToolbox)
    import AudioToolbox
    import Foundation
    import Testing

    @testable import SwiftATVCLI

    @Suite("Opus voice encoder")
    struct OpusVoiceEncoderTests {
        @Test("A tone survives encoding to 20 ms Opus packets and decoding back")
        func toneRoundTrip() throws {
            let samples = (0..<16_000).map { Int16(12_000 * sin(2 * Double.pi * 440 * Double($0) / 16_000)) }
            let pcm = samples.withUnsafeBytes { Data($0) }
            let encoder = try OpusVoiceEncoder()
            let packets = encoder.encode(pcm) + encoder.flush()
            #expect(packets.count >= 50)
            #expect(packets.allSatisfy { !$0.isEmpty && $0.count < 400 })

            let decoded = try decode(packets)
            let rms = sqrt(decoded.map { Double($0) * Double($0) }.reduce(0, +) / Double(max(decoded.count, 1)))
            #expect(decoded.count >= 15_000)
            #expect(rms > 4_000)
        }

        private func decode(_ packets: [Data]) throws -> [Int16] {
            var input = AudioStreamBasicDescription(
                mSampleRate: 16_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: 320, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
            var output = AudioStreamBasicDescription(
                mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                mBitsPerChannel: 16, mReserved: 0)
            var converter: AudioConverterRef?
            #expect(AudioConverterNew(&input, &output, &converter) == noErr)
            guard let converter else { return [] }
            defer { AudioConverterDispose(converter) }
            let feed = DecoderFeed(packets)
            var result: [Int16] = []
            var buffer = [Int16](repeating: 0, count: 320)
            while true {
                var count: UInt32 = 320
                let status = buffer.withUnsafeMutableBytes { raw -> OSStatus in
                    var list = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 640, mData: raw.baseAddress))
                    return AudioConverterFillComplexBuffer(
                        converter, decoderSupply, Unmanaged.passUnretained(feed).toOpaque(), &count, &list, nil)
                }
                result += buffer.prefix(Int(count))
                if count == 0 || (status != noErr && feed.done) { return result }
            }
        }
    }

    private final class DecoderFeed {
        let packets: [Data]
        var index = 0
        var current: UnsafeMutableRawBufferPointer?
        var description = AudioStreamPacketDescription()
        var done: Bool { index >= packets.count }

        init(_ packets: [Data]) { self.packets = packets }
        deinit { current?.deallocate() }
    }

    private let decoderSupply: AudioConverterComplexInputDataProc = { _, ioCount, ioData, outDescription, userData in
        let feed = Unmanaged<DecoderFeed>.fromOpaque(userData!).takeUnretainedValue()
        guard !feed.done else {
            ioCount.pointee = 0
            return 0x6D6F_7265
        }
        let packet = feed.packets[feed.index]
        feed.index += 1
        feed.current?.deallocate()
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: packet.count, alignment: 1)
        bytes.copyBytes(from: packet)
        feed.current = bytes
        feed.description = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        ioCount.pointee = 1
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        buffers[0].mData = bytes.baseAddress
        buffers[0].mDataByteSize = UInt32(packet.count)
        buffers[0].mNumberChannels = 1
        if let outDescription {
            withUnsafeMutablePointer(to: &feed.description) { outDescription.pointee = $0 }
        }
        return noErr
    }
#endif
