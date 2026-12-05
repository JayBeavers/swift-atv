#if canImport(AudioToolbox)
    import AudioToolbox
    import Foundation

    /// Encodes 16 kHz mono 16-bit PCM into 20 ms Opus packets with the system encoder.
    final class OpusVoiceEncoder {
        static let framesPerPacket = 320
        static let bytesPerPacket = framesPerPacket * 2
        private let converter: AudioConverterRef
        private var pending = Data()

        init() throws {
            var input = AudioStreamBasicDescription(
                mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                mBitsPerChannel: 16, mReserved: 0)
            var output = AudioStreamBasicDescription(
                mSampleRate: 16_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: UInt32(Self.framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: 1,
                mBitsPerChannel: 0, mReserved: 0)
            var converter: AudioConverterRef?
            let status = AudioConverterNew(&input, &output, &converter)
            guard status == noErr, let converter else {
                throw CLIError.unsupportedPlatform("No Opus encoder (AudioConverterNew status \(status))")
            }
            var bitRate: UInt32 = 24_000
            AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, 4, &bitRate)
            self.converter = converter
        }

        deinit {
            AudioConverterDispose(converter)
        }

        /// Adds PCM; returns the Opus packets completed so far.
        func encode(_ pcm: Data) -> [Data] {
            pending.append(pcm)
            var packets: [Data] = []
            while pending.count >= Self.bytesPerPacket {
                let frame = Data(pending.prefix(Self.bytesPerPacket))
                pending.removeFirst(Self.bytesPerPacket)
                packets += convert(frame)
            }
            return packets
        }

        /// Pads the rest with silence and drains the encoder's delay.
        func flush() -> [Data] {
            var packets: [Data] = []
            if !pending.isEmpty {
                pending.append(Data(count: Self.bytesPerPacket - pending.count))
                packets += encode(Data())
            }
            for _ in 0..<3 { packets += convert(Data(count: Self.bytesPerPacket)) }
            return packets
        }

        private func convert(_ frame: Data) -> [Data] {
            let input = OpusEncoderInput(frame)
            var packets: [Data] = []
            var output = [UInt8](repeating: 0, count: 1500)
            while true {
                var count: UInt32 = 1
                var description = AudioStreamPacketDescription()
                let (status, packet) = output.withUnsafeMutableBytes { raw -> (OSStatus, Data?) in
                    var list = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 1500, mData: raw.baseAddress))
                    let status = AudioConverterFillComplexBuffer(
                        converter, opusSupplyInput, Unmanaged.passUnretained(input).toOpaque(),
                        &count, &list, &description)
                    guard count > 0, let base = raw.baseAddress else { return (status, nil) }
                    return (status, Data(bytes: base, count: Int(list.mBuffers.mDataByteSize)))
                }
                if let packet { packets.append(packet) }
                guard status == noErr, packet != nil else { return packets }
            }
        }
    }

    /// One PCM frame handed to the converter once, kept alive while it reads it.
    private final class OpusEncoderInput {
        let bytes: UnsafeMutableRawBufferPointer
        var consumed = false

        init(_ data: Data) {
            bytes = .allocate(byteCount: data.count, alignment: 2)
            bytes.copyBytes(from: data)
        }

        deinit { bytes.deallocate() }
    }

    private let opusNoMoreInput: OSStatus = 0x6D6F_7265  // 'more'

    private let opusSupplyInput: AudioConverterComplexInputDataProc = { _, ioCount, ioData, _, userData in
        guard let userData else { return opusNoMoreInput }
        let input = Unmanaged<OpusEncoderInput>.fromOpaque(userData).takeUnretainedValue()
        guard !input.consumed, !input.bytes.isEmpty else {
            ioCount.pointee = 0
            return opusNoMoreInput
        }
        input.consumed = true
        ioCount.pointee = UInt32(input.bytes.count / 2)
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        buffers[0].mData = input.bytes.baseAddress
        buffers[0].mDataByteSize = UInt32(input.bytes.count)
        buffers[0].mNumberChannels = 1
        return noErr
    }
#endif
