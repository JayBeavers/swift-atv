import ArgumentParser
import SwiftATV

/// Volume and output devices.
enum AudioCommands {
    static let group = CommandGroup(
        name: "Audio",
        subcommands: [
            Volume.self, SetVolume.self, OutputDevices.self,
            AddOutputDevices.self, RemoveOutputDevices.self, SetOutputDevices.self,
        ]
    )

    struct Volume: DeviceCommand {
        static let configuration = CommandConfiguration.atv("volume", abstract: "Show the volume (0-100).")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let volume = await connection.device.audio.volume
            reporter.success([("volume", .double(Double(volume)))], text: "\(volume)")
        }
    }

    struct SetVolume: DeviceCommand {
        static let configuration = CommandConfiguration.atv("set_volume", abstract: "Set the volume (0-100).")

        @OptionGroup var global: GlobalOptions
        @Argument var level: Float

        func validate() throws {
            guard (0...100).contains(level) else { throw ValidationError("volume must be between 0 and 100") }
        }

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.audio.setVolume(level)
            reporter.success([("command", .string("set_volume")), ("volume", .double(Double(level)))], text: "")
        }
    }

    struct OutputDevices: DeviceCommand {
        static let configuration = CommandConfiguration.atv("output_devices", abstract: "List output devices.")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let devices = await connection.device.audio.outputDevices
            reporter.success(
                [("output_devices", .array(devices.map(Format.outputDevice)))],
                text: devices.map(\.description).joined(separator: "\n")
            )
        }
    }

    struct AddOutputDevices: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "add_output_devices",
            abstract: "Add output devices by identifier."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var identifiers: [String]

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.audio.addOutputDevices(identifiers)
            reporter.success([("command", .string("add_output_devices"))], text: "")
        }
    }

    struct RemoveOutputDevices: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "remove_output_devices",
            abstract: "Remove output devices by identifier."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var identifiers: [String]

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.audio.removeOutputDevices(identifiers)
            reporter.success([("command", .string("remove_output_devices"))], text: "")
        }
    }

    struct SetOutputDevices: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "set_output_devices",
            abstract: "Replace the output devices with these identifiers."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var identifiers: [String]

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.audio.setOutputDevices(identifiers)
            reporter.success([("command", .string("set_output_devices"))], text: "")
        }
    }
}
