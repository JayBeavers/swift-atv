import ArgumentParser
import SwiftATV

/// Virtual keyboard text entry.
enum KeyboardCommands {
    static let group = CommandGroup(
        name: "Keyboard",
        subcommands: [FocusState.self, TextGet.self, TextSet.self, TextAppend.self, TextClear.self]
    )

    struct FocusState: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "focus_state",
            abstract: "Show whether a text field has focus."
        )

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let state = await connection.device.keyboard.textFocusState
            reporter.success([("focus_state", .string(Format.token(state)))], text: "\(state)")
        }
    }

    struct TextGet: DeviceCommand {
        static let configuration = CommandConfiguration.atv("text_get", abstract: "Print the focused field's text.")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let text = try await connection.device.keyboard.textGet()
            reporter.success([("text", .optional(text))], text: text ?? "No text field has focus.")
        }
    }

    struct TextSet: DeviceCommand {
        static let configuration = CommandConfiguration.atv("text_set", abstract: "Replace the focused field's text.")

        @OptionGroup var global: GlobalOptions
        @Argument var text: String

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.keyboard.textSet(text)
            reporter.success([("command", .string("text_set"))], text: "")
        }
    }

    struct TextAppend: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "text_append",
            abstract: "Append to the focused field's text."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var text: String

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.keyboard.textAppend(text)
            reporter.success([("command", .string("text_append"))], text: "")
        }
    }

    struct TextClear: DeviceCommand {
        static let configuration = CommandConfiguration.atv("text_clear", abstract: "Clear the focused field.")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.keyboard.textClear()
            reporter.success([("command", .string("text_clear"))], text: "")
        }
    }
}
