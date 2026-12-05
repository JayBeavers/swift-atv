import ArgumentParser
import SwiftATV

/// `device_info` and `features`.
enum DeviceCommands {
    static let group = CommandGroup(name: "Device", subcommands: [DeviceInfoCommand.self, Features.self])

    struct DeviceInfoCommand: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "device_info",
            abstract: "Show device model, software and connected protocols."
        )

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let info = connection.device.deviceInfo
            let active = connection.activeProtocols.map(\.description).joined(separator: ", ")
            reporter.success(
                [("device_info", Format.deviceInfo(info))] + Format.connection(connection),
                text: "\(info)\nProtocols: \(active) (primary \(connection.primaryProtocol))"
            )
        }
    }

    struct Features: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "features",
            abstract: "List capabilities and whether each is available."
        )

        @OptionGroup var global: GlobalOptions

        @Flag(help: "Include unsupported capabilities.")
        var all = false

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let capabilities = connection.device.capabilities.allCapabilities(includeUnsupported: all)
            reporter.success(
                [("features", Format.capabilities(capabilities))],
                text: Format.capabilitiesText(capabilities)
            )
        }
    }
}
