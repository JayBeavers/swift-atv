import ArgumentParser
import Foundation
import SwiftATV

/// MediaRemote command discovery and sending.
enum MediaCommandCommands {
    static let group = CommandGroup(
        name: "Media commands",
        subcommands: [ListMediaCommands.self, SendMediaCommand.self]
    )

    struct ListMediaCommands: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "media_commands",
            abstract: "List MediaRemote commands the current app supports."
        )

        @OptionGroup var global: GlobalOptions

        @Flag(help: "Include unsupported commands.")
        var all = false

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let commands = connection.device.mediaCommands.allCommands(includeUnsupported: all)
            let text = commands.sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue): \($0.value.state)\($0.value.active ? " (active)" : "")" }
                .joined(separator: "\n")
            reporter.success([("media_commands", Format.mediaCommands(commands))], text: text)
        }
    }

    struct SendMediaCommand: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "media_command",
            abstract: "Send a MediaRemote command, e.g. `media_command skip_forward --interval 30`."
        )

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Command name (camelCase or snake_case).")
        var command: MediaRemoteCommand

        @Option(help: "Playback position in seconds.")
        var position: Double?

        @Option(help: "Skip interval in seconds.")
        var interval: Double?

        @Option(help: "Playback rate.")
        var rate: Float?

        @Option(help: "Rating.")
        var rating: Float?

        @Flag(help: "Send the negative variant (dislike, remove).")
        var negative = false

        @Option(help: "Shuffle mode (off, albums, songs).")
        var shuffle: ShuffleState?

        @Option(name: .customLong("repeat"), help: "Repeat mode (off, track, all).")
        var repeatState: RepeatState?

        var options: MediaCommandOptions {
            MediaCommandOptions(
                playbackPosition: position,
                skipInterval: interval,
                playbackRate: rate,
                rating: rating,
                negative: negative ? true : nil,
                shuffle: shuffle,
                repeatState: repeatState
            )
        }

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.mediaCommands.send(command, options: options)
            reporter.success([("command", .string(command.rawValue))], text: "")
        }
    }
}

extension MediaRemoteCommand: ExpressibleByArgument {
    public init?(argument: String) {
        let camel = argument.split(separator: "_").enumerated()
            .map { $0.offset == 0 ? String($0.element) : $0.element.prefix(1).uppercased() + $0.element.dropFirst() }
            .joined()
        let match = Self.allCases.first { $0.rawValue.caseInsensitiveCompare(camel) == .orderedSame }
        guard let match else { return nil }
        self = match
    }
}
