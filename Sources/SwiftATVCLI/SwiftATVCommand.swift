import ArgumentParser
import SwiftATV

/// Root of the `swift-atv` tool, modelled on pyatv's `atvremote` and `atvscript`.
///
/// Each file in `Commands/` declares one command group; add a new group by
/// appending it to `groups`.
public struct SwiftATVCommand: AsyncParsableCommand {
    public static let groups: [CommandGroup] = [
        DiscoveryCommands.group,
        RemoteCommands.group,
        MetadataCommands.group,
        MediaCommandCommands.group,
        PowerCommands.group,
        AudioCommands.group,
        AppCommands.group,
        KeyboardCommands.group,
        PushCommands.group,
        DeviceCommands.group,
        StreamCommands.group,
        PresenceCommands.group,
        InputCommands.group,
    ]

    public static let configuration = CommandConfiguration(
        commandName: "swift-atv",
        abstract: "Discover, pair with and control Apple TV devices.",
        discussion: """
            Device selection (--id, --name, --address) and --json are accepted after any command.
            Pairing credentials are kept in ~/.swift-atv/settings.json (mode 0600), \
            or in the Keychain with --keychain on macOS.
            """,
        version: ATVClient.version,
        groupedSubcommands: groups
    )

    public init() {}
}
