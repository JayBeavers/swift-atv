import ArgumentParser
import Foundation
import SwiftATV

/// Remote-control buttons and playback setters.
enum RemoteCommands {
    static let group = CommandGroup(
        name: "Remote control",
        subcommands: [Remote.self, SetPosition.self, SetShuffle.self, SetRepeat.self]
    )

    struct Remote: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "remote",
            abstract: "Press remote buttons in order, e.g. `remote up up select`."
        )

        @OptionGroup var global: GlobalOptions

        @Option(help: "How to press the arrow, select, menu and home buttons.")
        var action: InputAction = .singleTap

        @Option(help: "Seconds for skip_forward/skip_backward; 0 uses the app's default.")
        var interval: Double = 0

        @Argument(help: "Buttons to press.")
        var buttons: [RemoteButton]

        func validate() throws {
            if buttons.isEmpty { throw ValidationError("name at least one button") }
            if interval < 0 { throw ValidationError("--interval cannot be negative") }
            if action != .singleTap, let button = buttons.first(where: { !$0.takesAction }) {
                throw ValidationError("--action does not apply to \(button.rawValue)")
            }
        }

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            for button in buttons {
                try await button.press(on: connection.device.remoteControl, action: action, interval: interval)
                reporter.success([("command", .string(button.rawValue))], text: "")
            }
        }
    }

    struct SetPosition: DeviceCommand {
        static let configuration = CommandConfiguration.atv("set_position", abstract: "Seek to a position in seconds.")

        @OptionGroup var global: GlobalOptions
        @Argument var seconds: Int

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.remoteControl.setPosition(seconds)
            reporter.success([("command", .string("set_position")), ("position", .int(seconds))], text: "")
        }
    }

    struct SetShuffle: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "set_shuffle",
            abstract: "Set shuffle mode (off, albums, songs)."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var state: ShuffleState

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.remoteControl.setShuffle(state)
            reporter.success(
                [("command", .string("set_shuffle")), ("shuffle", .string(Format.token(state)))], text: "")
        }
    }

    struct SetRepeat: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "set_repeat",
            abstract: "Set repeat mode (off, track, all)."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var state: RepeatState

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.remoteControl.setRepeat(state)
            reporter.success([("command", .string("set_repeat")), ("repeat", .string(Format.token(state)))], text: "")
        }
    }
}

/// A `RemoteControl` button, named as in pyatv.
public enum RemoteButton: String, CaseIterable, Sendable, ExpressibleByArgument {
    case up, down, left, right, select, menu, home, play, pause, stop, next, previous, suspend, screensaver, guide
    case homeHold = "home_hold"
    case topMenu = "top_menu"
    case playPause = "play_pause"
    case volumeUp = "volume_up"
    case volumeDown = "volume_down"
    case wakeUp = "wakeup"
    case skipForward = "skip_forward"
    case skipBackward = "skip_backward"
    case channelUp = "channel_up"
    case channelDown = "channel_down"
    case controlCenter = "control_center"

    public init?(argument: String) {
        self.init(rawValue: argument.lowercased().replacingOccurrences(of: "-", with: "_"))
    }

    /// Whether the button honours `--action`.
    public var takesAction: Bool {
        switch self {
        case .up, .down, .left, .right, .select, .menu, .home: return true
        default: return false
        }
    }

    public func press(on remote: any RemoteControl, action: InputAction, interval: TimeInterval) async throws {
        switch self {
        case .up: try await remote.up(action: action)
        case .down: try await remote.down(action: action)
        case .left: try await remote.left(action: action)
        case .right: try await remote.right(action: action)
        case .select: try await remote.select(action: action)
        case .menu: try await remote.menu(action: action)
        case .home: try await remote.home(action: action)
        case .homeHold: try await remote.homeHold()
        case .topMenu: try await remote.topMenu()
        case .play: try await remote.play()
        case .playPause: try await remote.playPause()
        case .pause: try await remote.pause()
        case .stop: try await remote.stop()
        case .next: try await remote.next()
        case .previous: try await remote.previous()
        case .volumeUp: try await remote.volumeUp()
        case .volumeDown: try await remote.volumeDown()
        case .suspend: try await remote.suspend()
        case .wakeUp: try await remote.wakeUp()
        case .skipForward: try await remote.skipForward(interval: interval)
        case .skipBackward: try await remote.skipBackward(interval: interval)
        case .channelUp: try await remote.channelUp()
        case .channelDown: try await remote.channelDown()
        case .screensaver: try await remote.screensaver()
        case .guide: try await remote.guide()
        case .controlCenter: try await remote.controlCenter()
        }
    }
}

extension InputAction: ExpressibleByArgument {
    public init?(argument: String) {
        switch argument.lowercased() {
        case "single", "single_tap", "tap": self = .singleTap
        case "double", "double_tap": self = .doubleTap
        case "hold": self = .hold
        default: return nil
        }
    }

    public static var allValueStrings: [String] { ["single", "double", "hold"] }

    public var defaultValueDescription: String {
        switch self {
        case .singleTap: return "single"
        case .doubleTap: return "double"
        case .hold: return "hold"
        }
    }
}

extension ShuffleState: ExpressibleByArgument {
    public init?(argument: String) {
        guard let match = Self.allCases.first(where: { Format.token($0) == argument.lowercased() }) else {
            return nil
        }
        self = match
    }

    public static var allValueStrings: [String] { allCases.map(Format.token) }
}

extension RepeatState: ExpressibleByArgument {
    public init?(argument: String) {
        guard let match = Self.allCases.first(where: { Format.token($0) == argument.lowercased() }) else {
            return nil
        }
        self = match
    }

    public static var allValueStrings: [String] { allCases.map(Format.token) }
}
