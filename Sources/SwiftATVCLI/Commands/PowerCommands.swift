import ArgumentParser
import SwiftATV

/// `power_state`, `turn_on` and `turn_off`.
enum PowerCommands {
    static let group = CommandGroup(name: "Power", subcommands: [PowerStateCommand.self, TurnOn.self, TurnOff.self])

    struct PowerStateCommand: DeviceCommand {
        static let configuration = CommandConfiguration.atv("power_state", abstract: "Show the power state.")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let state = await connection.device.power.powerState
            reporter.success([("power_state", .string(Format.token(state)))], text: "\(state)")
        }
    }

    struct TurnOn: DeviceCommand {
        static let configuration = CommandConfiguration.atv("turn_on", abstract: "Wake the device.")

        @OptionGroup var global: GlobalOptions

        @Flag(help: "Wait until the device reports it is on.")
        var wait = false

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.power.turnOn(awaitNewState: wait)
            reporter.success([("command", .string("turn_on"))], text: "")
        }
    }

    struct TurnOff: DeviceCommand {
        static let configuration = CommandConfiguration.atv("turn_off", abstract: "Put the device to sleep.")

        @OptionGroup var global: GlobalOptions

        @Flag(help: "Wait until the device reports it is off.")
        var wait = false

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.power.turnOff(awaitNewState: wait)
            reporter.success([("command", .string("turn_off"))], text: "")
        }
    }
}
