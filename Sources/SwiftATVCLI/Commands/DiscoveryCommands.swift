import ArgumentParser
import Foundation
import SwiftATV

/// `scan` and `pair`.
enum DiscoveryCommands {
    static let group = CommandGroup(name: "Discovery and pairing", subcommands: [Scan.self, Pair.self])

    struct Scan: AsyncParsableCommand {
        static let configuration = CommandConfiguration.atv(
            "scan",
            abstract: "Scan the local network for devices; --id limits the scan to those identifiers."
        )

        @OptionGroup var global: GlobalOptions

        func run() async throws {
            let reporter = global.reporter
            try await reporting(reporter) {
                let summary = try await global.scan()
                let selector = DeviceSelector(name: global.name, address: global.address)
                let devices = summary.devices.filter(selector.matches)
                let shown = ATVScanSummary(devices: devices, diagnostics: summary.diagnostics)
                reporter.success(
                    [
                        ("devices", .array(devices.map(Format.device))),
                        ("diagnostics", .array(summary.diagnostics.map(JSONValue.string))),
                    ],
                    text: Format.scanText(shown)
                )
            }
        }
    }

    struct Pair: AsyncParsableCommand {
        static let configuration = CommandConfiguration.atv(
            "pair",
            abstract: "Pair with a device and store the credentials.",
            discussion: """
                Pairs the protocol given with --protocol, or the device's preferred unpaired service. \
                Prompts for the PIN the Apple TV shows unless --pin is given.
                """
        )

        @OptionGroup var global: GlobalOptions

        @Option(help: "PIN shown on the Apple TV, to pair without a prompt.")
        var pin: String?

        @Option(help: "Name this controller shows on the Apple TV.")
        var remoteName: String?

        func validate() throws {
            if global.protocols.count > 1 {
                throw ValidationError("pair takes a single --protocol")
            }
        }

        func run() async throws {
            let reporter = global.reporter
            try await reporting(reporter) {
                let store = global.settingsStore()
                var vault = try store.load()
                let config = try await global.resolveDevice()
                var settings = global.settings(for: config, vault: vault)
                if let remoteName { settings.clientIdentity.name = remoteName }

                let target = try pairingProtocol(config: config, settings: settings)
                let handler = try await ATVClient.pair(config, protocol: target, settings: settings)
                let pairing: PairingResult
                do {
                    pairing = try await complete(handler, deviceName: config.name)
                } catch {
                    await handler.close()
                    throw error
                }
                await handler.close()

                vault.savePairing(pairing, configuration: config, baseSettings: settings)
                try store.save(vault)
                reporter.success(
                    [
                        ("protocol", .string(Format.protocolName(target))),
                        ("identifier", .optional(pairing.service.identifier)),
                        ("settings", .string(store.location)),
                    ],
                    text: "Paired \(target) with \(config.name); credentials saved to \(store.location)."
                )
            }
        }

        private func pairingProtocol(config: AppleTVConfiguration, settings: ATVSettings) throws -> ATVProtocol {
            if let requested = global.protocols.first { return requested }
            guard let service = config.preferredPairingService(settings: settings) else {
                throw CLIError.nothingToPair("\(config.name) has no unpaired service; use --protocol to re-pair")
            }
            return service.protocol
        }

        private func complete(_ handler: any PairingHandler, deviceName: String) async throws -> PairingResult {
            try await handler.begin()
            switch handler.pairingCodeDirection {
            case .deviceProvided:
                let code = try pin ?? Prompt.read("Enter the PIN shown on \(deviceName): ")
                try await handler.pin(code)
            case .clientProvided(let code):
                Prompt.write("Enter this PIN on \(deviceName): \(code)\n")
                _ = try Prompt.read("Press ENTER when done: ")
            }
            return try await handler.finish()
        }
    }
}

/// Interactive prompts, written to standard error so `--json` output stays parseable.
enum Prompt {
    static func write(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    static func read(_ prompt: String) throws -> String {
        write(prompt)
        guard let line = readLine() else {
            throw CLIError.invalidArgument("standard input closed before a PIN was entered")
        }
        return line.trimmingCharacters(in: .whitespaces)
    }
}
