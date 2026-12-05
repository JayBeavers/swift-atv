import ArgumentParser
import Foundation
import SwiftATV

/// `play_url` and `stream_file`.
enum StreamCommands {
    static let group = CommandGroup(name: "Streaming", subcommands: [PlayURL.self, StreamFile.self])

    struct PlayURL: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "play_url",
            abstract: "Play a URL or local file over AirPlay and wait until playback ends."
        )

        @OptionGroup var global: GlobalOptions

        @Argument(help: "HTTP(S) URL, or a local file path that is served to the device.")
        var url: String

        @Option(help: "Start position in seconds.")
        var position: Double = 0

        func validate() throws {
            guard position >= 0 else { throw ValidationError("--position must not be negative") }
        }

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.stream.playURL(mediaURL(from: url), position: position)
            reporter.success([("command", .string("play_url")), ("url", .string(url))], text: "")
        }
    }

    struct StreamFile: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "stream_file",
            abstract: "Stream an audio file over RAOP; '-' streams raw PCM from standard input."
        )

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Audio file path, or '-' for signed little-endian PCM on standard input.")
        var path: String

        @Option(help: "Title metadata.") var title: String?
        @Option(help: "Artist metadata.") var artist: String?
        @Option(help: "Album metadata.") var album: String?
        @Option(help: "Artwork image file.") var artwork: String?

        @Option(help: "Sample rate of PCM read from standard input.") var sampleRate = 44_100
        @Option(help: "Channels of PCM read from standard input.") var channels = 2
        @Option(help: "Bytes per sample of PCM read from standard input.") var bytesPerChannel = 2

        func validate() throws {
            guard sampleRate > 0, channels > 0, bytesPerChannel > 0 else {
                throw ValidationError("--sample-rate, --channels and --bytes-per-channel must be positive")
            }
        }

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let metadata = try mediaMetadata()
            if path == "-" {
                let format = PCMAudioFormat(
                    sampleRate: sampleRate, channels: channels, bytesPerChannel: bytesPerChannel)
                try await connection.device.stream.streamPCM(
                    standardInputChunks(size: format.frameSize * 352),
                    format: format,
                    metadata: metadata
                )
            } else {
                try await connection.device.stream.streamFile(fileURL(path), metadata: metadata)
            }
            reporter.success([("command", .string("stream_file")), ("path", .string(path))], text: "")
        }

        func mediaMetadata() throws -> MediaMetadata? {
            guard title != nil || artist != nil || album != nil || artwork != nil else { return nil }
            let image = try artwork.map { try Data(contentsOf: fileURL($0)) }
            return MediaMetadata(title: title, artist: artist, album: album, artwork: image)
        }
    }
}

/// A URL with a scheme as given, otherwise a file URL for a local path.
func mediaURL(from argument: String) -> URL {
    if let url = URL(string: argument), let scheme = url.scheme, scheme.count > 1 {
        return url
    }
    return fileURL(argument)
}

func fileURL(_ path: String) -> URL {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
}

/// Standard input in chunks of `size` bytes, read on a dedicated thread.
func standardInputChunks(size: Int) -> AsyncStream<Data> {
    AsyncStream { continuation in
        Thread {
            let input = FileHandle.standardInput
            while true {
                let chunk = input.readData(ofLength: size)
                if chunk.isEmpty { break }
                continuation.yield(chunk)
            }
            continuation.finish()
        }.start()
    }
}
