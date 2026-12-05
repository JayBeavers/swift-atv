import ArgumentParser
import Foundation
import SwiftATV

extension ATVProtocol: ExpressibleByArgument {
    public init?(argument: String) {
        switch argument.lowercased() {
        case "mrp": self = .mrp
        case "airplay": self = .airPlay
        case "companion": self = .companion
        case "raop": self = .raop
        default: return nil
        }
    }

    public static var allValueStrings: [String] { ["mrp", "airplay", "companion", "raop"] }
}

/// Device selection, credentials, storage and output options shared by every command.
public struct GlobalOptions: ParsableArguments {
    @Option(
        name: [.customShort("i"), .customLong("id")],
        help: "Device identifier; repeat or comma-separate to match any of several."
    )
    public var identifiers: [String] = []

    @Option(name: .shortAndLong, help: "Device name (case-insensitive).")
    public var name: String?

    @Option(help: "Device IP address.")
    public var address: String?

    @Option(
        name: .customLong("protocol"),
        help: "Protocol to connect or pair with; repeat to set the connect order."
    )
    public var protocols: [ATVProtocol] = []

    @Option(name: [.customShort("t"), .long], help: "Seconds to scan for devices.")
    public var scanTimeout: Double = 3

    @Option(help: "Seconds to wait for each protocol request.")
    public var requestTimeout: Double = defaultProtocolRequestTimeout

    @Option(help: "MRP credentials, overriding the stored ones.")
    public var mrpCredentials: String?

    @Option(help: "AirPlay credentials, overriding the stored ones.")
    public var airplayCredentials: String?

    @Option(help: "Companion credentials, overriding the stored ones.")
    public var companionCredentials: String?

    @Option(help: "AirPlay password.")
    public var airplayPassword: String?

    @Option(name: .customLong("settings"), help: "Settings vault file (default: ~/.swift-atv/settings.json).")
    public var settingsPath: String?

    @Flag(help: "Keep the settings vault in the macOS Keychain instead of a file.")
    public var keychain = false

    @Flag(help: "Print one atvscript-style JSON object per result.")
    public var json = false

    public init() {}

    public func validate() throws {
        guard scanTimeout > 0 else { throw ValidationError("--scan-timeout must be positive") }
        guard requestTimeout > 0 else { throw ValidationError("--request-timeout must be positive") }
        if keychain && settingsPath != nil {
            throw ValidationError("--keychain and --settings are mutually exclusive")
        }
        #if !(canImport(Security) && os(macOS))
            if keychain { throw ValidationError("--keychain is only available on macOS") }
        #endif
    }

    /// Identifiers from `--id`, with comma-separated values split.
    public var identifierFilter: [String] {
        identifiers
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public var reporter: Reporter { Reporter(json: json) }

    public func settingsStore() -> any SettingsStore {
        #if canImport(Security) && os(macOS)
            if keychain { return KeychainSettingsStore() }
        #endif
        if let settingsPath {
            let expanded = (settingsPath as NSString).expandingTildeInPath
            return FileSettingsStore(url: URL(fileURLWithPath: expanded))
        }
        return FileSettingsStore(url: FileSettingsStore.defaultURL)
    }

    /// Stored settings for `config` with any credential options applied on top.
    public func settings(for config: AppleTVConfiguration, vault: ATVSettingsVault) -> ATVSettings {
        var settings = vault.settings(for: config)
        if let mrpCredentials { settings.setCredentials(mrpCredentials, for: .mrp) }
        if let airplayCredentials { settings.setCredentials(airplayCredentials, for: .airPlay) }
        if let companionCredentials { settings.setCredentials(companionCredentials, for: .companion) }
        if let airplayPassword { settings.protocols.airplay.password = airplayPassword }
        return settings
    }

    /// Every usable protocol is attached, as in pyatv, so each command finds the one it needs.
    public var connectOptions: ConnectOptions {
        ConnectOptions(
            protocols: protocols.isEmpty ? ConnectOptions.defaultProtocolOrder : protocols,
            strategy: .allAllowed,
            requestTimeout: requestTimeout,
            runtimeRequestTimeout: requestTimeout
        )
    }

    /// Scan for devices, filtering by the given identifiers when any are set.
    public func scan() async throws -> ATVScanSummary {
        #if canImport(Network)
            let filter = identifierFilter
            let result = try await ATVClient.scanWithDiagnostics(
                timeout: scanTimeout,
                identifiers: filter.isEmpty ? nil : Set(filter)
            )
            return ATVScanSummary(devices: result.devices, diagnostics: result.diagnostics.map(\.description))
        #else
            throw CLIError.unsupportedPlatform("device discovery needs Apple's Network framework")
        #endif
    }

    /// Scan and pick the one device the selection options describe.
    public func resolveDevice() async throws -> AppleTVConfiguration {
        try DeviceSelector(identifiers: identifierFilter, name: name, address: address)
            .select(from: try await scan().devices)
    }

    /// Connect to the selected device, run `body`, then close the connection.
    public func withDevice(
        _ body: (ConnectResult, AppleTVConfiguration) async throws -> Void
    ) async throws {
        let config = try await resolveDevice()
        let settings = settings(for: config, vault: try settingsStore().load())
        let result = try await ATVClient.connect(config, options: connectOptions, settings: settings)
        do {
            try await body(result, config)
        } catch {
            await result.device.close()
            throw error
        }
        await result.device.close()
    }
}

/// Discovered devices plus non-fatal scan diagnostics, rendered as text.
public struct ATVScanSummary: Sendable {
    public let devices: [AppleTVConfiguration]
    public let diagnostics: [String]

    public init(devices: [AppleTVConfiguration], diagnostics: [String] = []) {
        self.devices = devices
        self.diagnostics = diagnostics
    }
}

/// Picks one scanned device from `--id`, `--name` and `--address`.
public struct DeviceSelector: Sendable, Equatable {
    public var identifiers: [String]
    public var name: String?
    public var address: String?

    public init(identifiers: [String] = [], name: String? = nil, address: String? = nil) {
        self.identifiers = identifiers
        self.name = name
        self.address = address
    }

    public var hasFilter: Bool { !identifiers.isEmpty || name != nil || address != nil }

    public func matches(_ config: AppleTVConfiguration) -> Bool {
        if !identifiers.isEmpty && !identifiers.contains(where: config.matchesIdentifier) { return false }
        if let name, config.name.caseInsensitiveCompare(name) != .orderedSame { return false }
        if let address, config.address != address { return false }
        return true
    }

    /// The first match when a filter is set; the only device when none is.
    public func select(from devices: [AppleTVConfiguration]) throws -> AppleTVConfiguration {
        let matching = devices.filter(matches)
        guard let first = matching.first else {
            throw CLIError.deviceNotFound(hasFilter ? describe() : "no devices discovered")
        }
        if !hasFilter && matching.count > 1 {
            throw CLIError.ambiguousDevice(matching.map(\.name))
        }
        return first
    }

    private func describe() -> String {
        var parts: [String] = []
        if !identifiers.isEmpty { parts.append("id \(identifiers.joined(separator: ","))") }
        if let name { parts.append("name \(name)") }
        if let address { parts.append("address \(address)") }
        return parts.joined(separator: ", ")
    }
}

/// A command that needs a connected device.
public protocol DeviceCommand: AsyncParsableCommand {
    var global: GlobalOptions { get }
    func run(on connection: ConnectResult, reporter: Reporter) async throws
}

extension DeviceCommand {
    public mutating func run() async throws {
        let command = self
        let reporter = global.reporter
        try await reporting(reporter) {
            try await command.global.withDevice { connection, _ in
                try await command.run(on: connection, reporter: reporter)
            }
        }
    }
}

/// Run `body`, reporting any error through `reporter` and exiting non-zero.
public func reporting(_ reporter: Reporter, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let exit as ExitCode {
        throw exit
    } catch {
        reporter.failure(error)
        throw ExitCode.failure
    }
}

extension CommandConfiguration {
    /// A pyatv-named (snake_case) command that also answers to its kebab-case spelling.
    static func atv(_ name: String, abstract: String, discussion: String = "") -> CommandConfiguration {
        let kebab = name.replacingOccurrences(of: "_", with: "-")
        return CommandConfiguration(
            commandName: name,
            abstract: abstract,
            discussion: discussion,
            aliases: kebab == name ? [] : [kebab]
        )
    }
}
