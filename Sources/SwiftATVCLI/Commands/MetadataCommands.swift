import ArgumentParser
import Foundation
import SwiftATV

/// `playing` and `artwork_save`.
enum MetadataCommands {
    static let group = CommandGroup(name: "Metadata", subcommands: [PlayingCommand.self, ArtworkSave.self])

    struct PlayingCommand: DeviceCommand {
        static let configuration = CommandConfiguration.atv("playing", abstract: "Show what is playing.")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let playing = try await connection.device.metadata.playing()
            reporter.success(Format.playing(playing), text: Format.playingText(playing))
        }
    }

    struct ArtworkSave: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "artwork_save",
            abstract: "Save the current artwork to a file."
        )

        @OptionGroup var global: GlobalOptions

        @Option(name: .shortAndLong, help: "Output file; the extension follows the image type by default.")
        var output: String?

        @Option(help: "Requested width in pixels.")
        var width: Int = 512

        @Option(help: "Requested height in pixels; omit to keep the aspect ratio.")
        var height: Int?

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            guard let artwork = try await connection.device.metadata.artwork(width: width, height: height) else {
                throw ATVError.invalidState("no artwork available")
            }
            let path = output ?? "artwork.\(Self.fileExtension(for: artwork.mimetype))"
            try artwork.data.write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            reporter.success(
                [
                    ("file", .string(path)),
                    ("mimetype", .string(artwork.mimetype)),
                    ("width", .int(artwork.width)),
                    ("height", .int(artwork.height)),
                ],
                text: "Saved \(artwork.width)x\(artwork.height) artwork to \(path)"
            )
        }

        static func fileExtension(for mimetype: String) -> String {
            switch mimetype.lowercased() {
            case "image/jpeg", "image/jpg": return "jpg"
            case "image/png": return "png"
            case "image/heic": return "heic"
            default: return "bin"
            }
        }
    }
}
