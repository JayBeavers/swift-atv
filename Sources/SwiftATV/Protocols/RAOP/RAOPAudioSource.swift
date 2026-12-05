import Foundation

#if canImport(AVFoundation)
    import AVFoundation
#endif

/// Source of little-endian, interleaved PCM frames for RAOP streaming.
internal protocol RAOPAudioSource: Sendable {
    var format: PCMAudioFormat { get }
    /// Length in seconds, when known.
    var duration: Double? { get }
    func metadata() async -> MediaMetadata
    /// Returns up to `count` frames; an empty result means the source is exhausted.
    func readFrames(_ count: Int) async throws(ATVError) -> Data
    func close() async
}

/// Buffers caller-supplied PCM chunks into fixed-size frame reads.
///
/// Reads come from the single streaming task, so the iterator needs no lock.
internal final class PCMStreamSource: RAOPAudioSource, @unchecked Sendable {
    let format: PCMAudioFormat
    let duration: Double? = nil
    private var iterator: AsyncStream<Data>.AsyncIterator
    private var buffer = Data()
    private var finished = false

    init(_ stream: AsyncStream<Data>, format: PCMAudioFormat) {
        self.format = format
        self.iterator = stream.makeAsyncIterator()
    }

    func metadata() async -> MediaMetadata { MediaMetadata() }

    func readFrames(_ count: Int) async throws(ATVError) -> Data {
        let wanted = count * format.frameSize
        while buffer.count < wanted, !finished {
            if let chunk = await iterator.next() {
                buffer.append(chunk)
            } else {
                finished = true
            }
        }
        let available = min(wanted, buffer.count - buffer.count % format.frameSize)
        let frames = Data(buffer.prefix(available))
        buffer.removeFirst(available)
        return frames
    }

    func close() async {
        finished = true
        buffer.removeAll()
    }
}

/// Reads 16-bit PCM from a RIFF/WAVE file without platform audio frameworks.
internal final class WAVFileSource: RAOPAudioSource, @unchecked Sendable {
    let format: PCMAudioFormat
    let duration: Double?
    private let handle: FileHandle
    private let dataEnd: UInt64
    private let lock = NSLock()

    init(url: URL, target: PCMAudioFormat) throws(ATVError) {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ATVError.invalidData("Cannot open \(url.lastPathComponent): \(error)")
        }
        let header: WAVHeader
        do {
            header = try WAVHeader.parse(handle.readData(ofLength: 4096))
        } catch {
            try? handle.close()
            throw error
        }
        guard header.format == target else {
            try? handle.close()
            throw ATVError.notSupported(
                "WAV format \(header.format) does not match receiver format \(target); "
                    + "convert it first or stream on a platform with AVFoundation"
            )
        }
        handle.seek(toFileOffset: UInt64(header.dataOffset))
        self.handle = handle
        self.format = header.format
        self.dataEnd = UInt64(header.dataOffset + header.dataLength)
        self.duration = Double(header.dataLength / header.format.frameSize) / Double(header.format.sampleRate)
    }

    func metadata() async -> MediaMetadata { MediaMetadata(duration: duration) }

    func readFrames(_ count: Int) async throws(ATVError) -> Data {
        lock.withLock {
            let remaining = dataEnd > handle.offsetInFile ? dataEnd - handle.offsetInFile : 0
            let length = min(UInt64(count * format.frameSize), remaining)
            return handle.readData(ofLength: Int(length))
        }
    }

    func close() async {
        lock.withLock { try? handle.close() }
    }
}

/// The `fmt ` and `data` chunks of a WAVE file.
internal struct WAVHeader: Equatable {
    let format: PCMAudioFormat
    let dataOffset: Int
    let dataLength: Int

    static func parse(_ data: Data) throws(ATVError) -> WAVHeader {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, Data(bytes[0..<4]) == Data("RIFF".utf8), Data(bytes[8..<12]) == Data("WAVE".utf8)
        else {
            throw ATVError.invalidData("Not a RIFF/WAVE file")
        }
        var offset = 12
        var format: PCMAudioFormat?
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
            let size = Int(littleEndian32(bytes, offset + 4))
            let body = offset + 8
            if id == "fmt ", body + 16 <= bytes.count {
                let audioFormat = littleEndian16(bytes, body)
                guard audioFormat == 1 else {
                    throw ATVError.notSupported("WAV audio format \(audioFormat) is not PCM")
                }
                format = PCMAudioFormat(
                    sampleRate: Int(littleEndian32(bytes, body + 4)),
                    channels: Int(littleEndian16(bytes, body + 2)),
                    bytesPerChannel: Int(littleEndian16(bytes, body + 14)) / 8
                )
            } else if id == "data" {
                guard let format else {
                    throw ATVError.invalidData("WAV data chunk precedes fmt chunk")
                }
                return WAVHeader(format: format, dataOffset: body, dataLength: size)
            }
            offset = body + size + size % 2
        }
        throw ATVError.invalidData("WAV file has no data chunk in its header")
    }

    private static func littleEndian16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func littleEndian32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(littleEndian16(bytes, offset)) | UInt32(littleEndian16(bytes, offset + 2)) << 16
    }
}

#if canImport(AVFoundation)
    /// Decodes any file AVFoundation reads and converts it to the receiver's PCM format.
    internal final class AVAudioFileSource: RAOPAudioSource, @unchecked Sendable {
        let format: PCMAudioFormat
        let duration: Double?
        private let url: URL
        private let file: AVAudioFile
        private let converter: AVAudioConverter
        private let outputFormat: AVAudioFormat
        private let lock = NSLock()
        private var inputExhausted = false

        init(url: URL, target: PCMAudioFormat) throws(ATVError) {
            guard target.bytesPerChannel == 2,
                let output = AVAudioFormat(
                    commonFormat: .pcmFormatInt16,
                    sampleRate: Double(target.sampleRate),
                    channels: AVAudioChannelCount(target.channels),
                    interleaved: true
                )
            else {
                throw ATVError.notSupported("Receiver format \(target) is not supported for decoding")
            }
            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: url)
            } catch {
                throw ATVError.invalidData("Cannot decode \(url.lastPathComponent): \(error)")
            }
            guard let converter = AVAudioConverter(from: file.processingFormat, to: output) else {
                throw ATVError.notSupported("No converter from \(file.processingFormat) to \(output)")
            }
            self.url = url
            self.file = file
            self.converter = converter
            self.outputFormat = output
            self.format = target
            self.duration = Double(file.length) / file.processingFormat.sampleRate
        }

        func metadata() async -> MediaMetadata {
            var result = MediaMetadata(duration: duration)
            let asset = AVURLAsset(url: url)
            guard let items = try? await asset.load(.commonMetadata) else { return result }
            for item in items {
                switch item.commonKey {
                case .commonKeyTitle?: result.title = try? await item.load(.stringValue)
                case .commonKeyArtist?: result.artist = try? await item.load(.stringValue)
                case .commonKeyAlbumName?: result.album = try? await item.load(.stringValue)
                case .commonKeyArtwork?: result.artwork = try? await item.load(.dataValue)
                default: break
                }
            }
            return result
        }

        func readFrames(_ count: Int) async throws(ATVError) -> Data {
            let result: Result<Data, ATVError> = lock.withLock {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(count))
                else {
                    return .failure(ATVError.internalError("Cannot allocate audio buffer"))
                }
                var conversionError: NSError?
                let status = converter.convert(to: buffer, error: &conversionError) { [self] packets, inputStatus in
                    readInput(packets, status: inputStatus)
                }
                if status == .error {
                    return .failure(
                        ATVError.invalidData("Audio conversion failed: \(String(describing: conversionError))"))
                }
                guard let samples = buffer.int16ChannelData?[0] else { return .success(Data()) }
                let byteCount = Int(buffer.frameLength) * format.frameSize
                return .success(Data(bytes: samples, count: byteCount))
            }
            return try result.get()
        }

        private func readInput(
            _ packets: AVAudioPacketCount,
            status: UnsafeMutablePointer<AVAudioConverterInputStatus>
        ) -> AVAudioBuffer? {
            guard !inputExhausted,
                let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(packets, 1024))
            else {
                status.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: input)
            } catch {
                inputExhausted = true
            }
            if input.frameLength == 0 {
                inputExhausted = true
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return input
        }

        func close() async {}
    }
#endif

internal enum RAOPAudioSources {
    /// Opens a local file, preferring AVFoundation decoding where it exists.
    static func open(_ url: URL, target: PCMAudioFormat) throws(ATVError) -> any RAOPAudioSource {
        #if canImport(AVFoundation)
            if url.pathExtension.lowercased() != "wav" {
                return try AVAudioFileSource(url: url, target: target)
            }
            if let wav = try? WAVFileSource(url: url, target: target) {
                return wav
            }
            return try AVAudioFileSource(url: url, target: target)
        #else
            return try WAVFileSource(url: url, target: target)
        #endif
    }
}
