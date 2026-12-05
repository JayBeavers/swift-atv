import ArgumentParser
import Foundation
import SwiftATV

/// `siri`, `voice_input` and `gamepad`.
enum InputCommands {
    static let group = CommandGroup(
        name: "Siri and game controllers", subcommands: [Siri.self, VoiceInput.self, Gamepad.self])

    struct Siri: DeviceCommand {
        static let configuration = CommandConfiguration.atv("siri", abstract: "Press or hold the Siri button.")

        @OptionGroup var global: GlobalOptions

        @Option(help: "single, double or hold.")
        var action: InputAction = .hold

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.siri.siri(action: action)
            reporter.success([("command", .string("siri"))], text: "")
        }
    }

    struct VoiceInput: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "voice_input",
            abstract: "Ask Siri by streaming 16 kHz mono 16-bit little-endian PCM from a file or standard input ('-')."
        )

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Raw PCM file, or '-' for standard input.")
        var path: String

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let session = try await connection.device.siri.startVoiceInput(format: .pcm16kHzMono)
            // 20 ms of 16 kHz 16-bit mono audio per chunk.
            let chunks = path == "-" ? standardInputChunks(size: 640) : try fileChunks(path, size: 640)
            do {
                for await chunk in chunks { try await session.send(chunk) }
            } catch {
                try? await session.finish()
                throw error
            }
            try await session.finish()
            reporter.success([("command", .string("voice_input"))], text: "")
        }
    }

    struct Gamepad: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "gamepad",
            abstract: "Register a virtual game controller and press buttons on it in order.",
            discussion: "Buttons: a, b, x, y, menu, up, down, left, right, l1, r1, l2, r2."
        )

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Buttons to press in order.")
        var buttons: [GamepadButton]

        @Option(help: "micro or extended.")
        var profile: GameControllerProfile = .extendedGamepad

        @Option(help: "Seconds to hold each button.")
        var hold: Double = 0.1

        func validate() throws {
            guard hold >= 0 else { throw ValidationError("--hold must not be negative") }
            if profile == .microGamepad, let button = buttons.first(where: { !$0.onMicroGamepad }) {
                throw ValidationError("\(button.rawValue) is not on a micro gamepad")
            }
        }

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let controller = try await connection.device.gameControllers.register(
                GameControllerDescriptor(name: "swift-atv", profile: profile)
            )
            do {
                for button in buttons {
                    try await controller.send(button.pressedState)
                    try await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
                    try await controller.send(GameControllerState())
                }
            } catch {
                try? await controller.unregister()
                throw error
            }
            try await controller.unregister()
            reporter.success([("command", .string("gamepad"))], text: "")
        }
    }
}

/// A file's bytes in chunks of `size`.
func fileChunks(_ path: String, size: Int) throws -> AsyncStream<Data> {
    let data = try Data(contentsOf: fileURL(path))
    return AsyncStream { continuation in
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + size, data.endIndex)
            continuation.yield(data[offset..<end])
            offset = end
        }
        continuation.finish()
    }
}

public enum GamepadButton: String, CaseIterable, Sendable, ExpressibleByArgument {
    case a, b, x, y, menu, up, down, left, right, l1, r1, l2, r2

    var onMicroGamepad: Bool {
        switch self {
        case .a, .x, .menu, .up, .down, .left, .right: return true
        default: return false
        }
    }

    /// Controller state with only this button fully pressed.
    public var pressedState: GameControllerState {
        var state = GameControllerState()
        switch self {
        case .a: state.buttonA = 1
        case .b: state.buttonB = 1
        case .x: state.buttonX = 1
        case .y: state.buttonY = 1
        case .menu: state.buttonMenu = 1
        case .up: state.dpadY = 1
        case .down: state.dpadY = -1
        case .left: state.dpadX = -1
        case .right: state.dpadX = 1
        case .l1: state.leftShoulder = 1
        case .r1: state.rightShoulder = 1
        case .l2: state.leftTrigger = 1
        case .r2: state.rightTrigger = 1
        }
        return state
    }
}

extension GameControllerProfile: ExpressibleByArgument {
    public init?(argument: String) {
        switch argument.lowercased() {
        case "micro": self = .microGamepad
        case "extended": self = .extendedGamepad
        default: return nil
        }
    }

    public static var allValueStrings: [String] { ["micro", "extended"] }
}
