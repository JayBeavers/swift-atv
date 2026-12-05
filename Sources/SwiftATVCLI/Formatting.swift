import Foundation
import SwiftATV

/// JSON and text renderings of SwiftATV values, using `atvscript`'s snake_case keys.
public enum Format {
    /// Lowercase snake_case enum name, as `atvscript` prints enum values.
    public static func token(_ value: CustomStringConvertible) -> String {
        value.description.lowercased().replacingOccurrences(of: " ", with: "_")
    }

    public static func protocolName(_ value: ATVProtocol) -> String {
        value.description.lowercased()
    }

    // MARK: Scan

    public static func device(_ config: AppleTVConfiguration) -> JSONValue {
        .object([
            ("name", .string(config.name)),
            ("address", .string(config.address)),
            ("identifier", .optional(config.mainIdentifier)),
            ("all_identifiers", .array(config.allIdentifiers.sorted().map(JSONValue.string))),
            ("deep_sleep", .bool(config.deepSleep)),
            ("device_info", deviceInfo(config.deviceInfo)),
            ("services", .array(config.services.map(service))),
        ])
    }

    public static func service(_ service: ServiceInfo) -> JSONValue {
        .object([
            ("protocol", .string(protocolName(service.protocol))),
            ("port", .int(service.port)),
            ("identifier", .optional(service.identifier)),
            ("pairing", .string(token(service.pairingRequirement))),
            ("enabled", .bool(service.enabled)),
        ])
    }

    public static func deviceInfo(_ info: DeviceInfo) -> JSONValue {
        .object([
            ("mac", .optional(info.macAddress)),
            ("model", .optional(info.modelString)),
            ("model_str", .string(info.model.description)),
            ("operating_system", .string(token(info.operatingSystem))),
            ("version", .optional(info.version)),
            ("build_number", .optional(info.buildNumber)),
        ])
    }

    public static func scanText(_ summary: ATVScanSummary) -> String {
        var blocks = summary.devices.map(deviceText)
        if blocks.isEmpty { blocks.append("No devices found.") }
        if !summary.diagnostics.isEmpty {
            blocks.append((["Diagnostics:"] + summary.diagnostics.map { " - \($0)" }).joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    public static func deviceText(_ config: AppleTVConfiguration) -> String {
        let info = config.deviceInfo
        let software = [info.operatingSystem.description, info.version].compactMap { $0 }.joined(separator: " ")
        var lines = [
            "       Name: \(config.name)",
            "   Model/SW: \(info.model) \(software)",
            "    Address: \(config.address)",
            "        MAC: \(info.macAddress ?? "None")",
            " Deep Sleep: \(config.deepSleep)",
            "Identifiers:",
        ]
        lines += config.allIdentifiers.sorted().map { " - \($0)" }
        lines.append("Services:")
        lines += config.services.map { service in
            " - Protocol: \(service.protocol), Port: \(service.port), Pairing: \(service.pairingRequirement)"
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Playing

    public static func playing(_ playing: Playing) -> JSONFields {
        [
            ("hash", .optional(playing.hash)),
            ("media_type", .string(token(playing.mediaType))),
            ("device_state", .string(token(playing.deviceState))),
            ("title", .optional(playing.title)),
            ("artist", .optional(playing.artist)),
            ("album", .optional(playing.album)),
            ("genre", .optional(playing.genre)),
            ("total_time", .optional(playing.totalTime)),
            ("position", .optional(playing.position)),
            ("shuffle", playing.shuffle.map { .string(token($0)) } ?? .null),
            ("repeat", playing.repeatState.map { .string(token($0)) } ?? .null),
            ("series_name", .optional(playing.seriesName)),
            ("season_number", .optional(playing.seasonNumber)),
            ("episode_number", .optional(playing.episodeNumber)),
            ("content_identifier", .optional(playing.contentIdentifier)),
            ("itunes_store_identifier", .optional(playing.iTunesStoreIdentifier)),
            ("app", .optional(playing.app?.name)),
            ("app_id", .optional(playing.app?.identifier)),
        ]
    }

    public static func playingText(_ playing: Playing) -> String {
        var lines = [
            "  Media type: \(playing.mediaType)",
            "Device state: \(playing.deviceState)",
        ]
        func add(_ label: String, _ value: CustomStringConvertible?) {
            guard let value else { return }
            lines.append("\(String(repeating: " ", count: max(0, 12 - label.count)))\(label): \(value)")
        }
        add("Title", playing.title)
        add("Artist", playing.artist)
        add("Album", playing.album)
        add("Genre", playing.genre)
        add("Series", playing.seriesName)
        add("Season", playing.seasonNumber)
        add("Episode", playing.episodeNumber)
        switch (playing.position, playing.totalTime) {
        case (let position?, let total?): add("Position", "\(position)/\(total)s")
        case (let position?, nil): add("Position", "\(position)s")
        case (nil, let total?): add("Total time", "\(total)s")
        case (nil, nil): break
        }
        add("Shuffle", playing.shuffle)
        add("Repeat", playing.repeatState)
        add("App", playing.app)
        return lines.joined(separator: "\n")
    }

    // MARK: Lists

    public static func app(_ app: App) -> JSONValue {
        .object([("name", .optional(app.name)), ("identifier", .string(app.identifier))])
    }

    public static func account(_ account: UserAccount) -> JSONValue {
        .object([("name", .optional(account.name)), ("identifier", .string(account.identifier))])
    }

    public static func outputDevice(_ device: OutputDevice) -> JSONValue {
        .object([
            ("name", .optional(device.name)),
            ("identifier", .string(device.identifier)),
            ("volume", .double(Double(device.volume))),
        ])
    }

    public static func capabilities(_ capabilities: [Capability: CapabilityInfo]) -> JSONValue {
        .object(
            capabilities
                .sorted { $0.key.identifier < $1.key.identifier }
                .map { capability, info in (capability.identifier, capabilityInfo(info)) }
        )
    }

    public static func capabilityInfo(_ info: CapabilityInfo) -> JSONValue {
        var fields: JSONFields = [("state", .string(token(info.state)))]
        if !info.options.isEmpty {
            fields.append(
                ("options", .object(info.options.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })))
        }
        return .object(fields)
    }

    public static func capabilitiesText(_ capabilities: [Capability: CapabilityInfo]) -> String {
        capabilities
            .sorted { $0.key.identifier < $1.key.identifier }
            .map { capability, info in
                let diagnostic = info.options["diagnostic"].map { " (\($0))" } ?? ""
                return "\(capability.identifier): \(info.state)\(diagnostic)"
            }
            .joined(separator: "\n")
    }

    public static func mediaCommands(_ commands: [MediaRemoteCommand: MediaCommandInfo]) -> JSONValue {
        .object(
            commands
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { command, info in (command.rawValue, mediaCommandInfo(info)) }
        )
    }

    public static func mediaCommandInfo(_ info: MediaCommandInfo) -> JSONValue {
        var fields: JSONFields = [
            ("state", .string(token(info.state))),
            ("active", .bool(info.active)),
        ]
        if let title = info.localizedTitle { fields.append(("localized_title", .string(title))) }
        if !info.supportedRates.isEmpty {
            fields.append(("supported_rates", .array(info.supportedRates.map { .double(Double($0)) })))
        }
        if !info.preferredIntervals.isEmpty {
            fields.append(("preferred_intervals", .array(info.preferredIntervals.map(JSONValue.double))))
        }
        if let diagnostic = info.diagnostic { fields.append(("diagnostic", .string(diagnostic))) }
        return .object(fields)
    }

    public static func connection(_ connection: ConnectResult) -> JSONFields {
        [
            ("primary_protocol", .string(protocolName(connection.primaryProtocol))),
            ("active_protocols", .array(connection.activeProtocols.map { .string(protocolName($0)) })),
        ]
    }
}
