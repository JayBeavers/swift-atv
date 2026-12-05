import ArgumentParser
import SwiftATV

/// Apps and user accounts.
enum AppCommands {
    static let group = CommandGroup(
        name: "Apps and accounts",
        subcommands: [AppList.self, LaunchApp.self, AccountList.self, SwitchAccount.self]
    )

    struct AppList: DeviceCommand {
        static let configuration = CommandConfiguration.atv("app_list", abstract: "List installed apps.")

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let apps = try await connection.device.apps.appList()
            reporter.success(
                [("apps", .array(apps.map(Format.app)))],
                text: apps.map(\.description).joined(separator: "\n")
            )
        }
    }

    struct LaunchApp: DeviceCommand {
        static let configuration = CommandConfiguration.atv("launch_app", abstract: "Launch an app by bundle ID.")

        @OptionGroup var global: GlobalOptions
        @Argument var bundleID: String

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.apps.launchApp(bundleID: bundleID)
            reporter.success([("command", .string("launch_app")), ("app_id", .string(bundleID))], text: "")
        }
    }

    struct AccountList: DeviceCommand {
        static let configuration = CommandConfiguration(
            commandName: "account_list",
            abstract: "List user accounts.",
            aliases: ["account-list", "accounts"]
        )

        @OptionGroup var global: GlobalOptions

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            let accounts = try await connection.device.userAccounts.accountList()
            reporter.success(
                [("accounts", .array(accounts.map(Format.account)))],
                text: accounts.map(\.description).joined(separator: "\n")
            )
        }
    }

    struct SwitchAccount: DeviceCommand {
        static let configuration = CommandConfiguration.atv(
            "switch_account",
            abstract: "Switch to a user account by identifier."
        )

        @OptionGroup var global: GlobalOptions
        @Argument var accountID: String

        func run(on connection: ConnectResult, reporter: Reporter) async throws {
            try await connection.device.userAccounts.switchAccount(accountID)
            reporter.success([("command", .string("switch_account")), ("account_id", .string(accountID))], text: "")
        }
    }
}
