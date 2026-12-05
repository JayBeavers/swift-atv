import ArgumentParser
import Foundation
import SwiftATV

/// `watch` and `wake`.
enum PresenceCommands {
    static let group = CommandGroup(name: "Presence", subcommands: [Watch.self, Wake.self])

    struct Watch: AsyncParsableCommand {
        static let configuration = CommandConfiguration.atv(
            "watch",
            abstract: "Print devices as they appear, change and disappear, until ENTER is pressed.",
            discussion: "--id limits the events to those identifiers."
        )

        @OptionGroup var global: GlobalOptions

        @Option(help: "Seconds a device must stay gone before it is reported as disappeared.")
        var disappearanceDelay: Double = 10

        func validate() throws {
            guard disappearanceDelay >= 0 else { throw ValidationError("--disappearance-delay must not be negative") }
        }

        func run() async throws {
            let reporter = global.reporter
            try await reporting(reporter) {
                #if canImport(Network)
                    let filter = global.identifierFilter
                    let events = ATVClient.watch(
                        identifiers: filter.isEmpty ? nil : Set(filter),
                        disappearanceDelay: disappearanceDelay
                    )
                    await withTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for await event in events { reporter.report(event) }
                        }
                        group.addTask {
                            for await _ in standardInputLines() { return }
                        }
                        await group.next()
                        group.cancelAll()
                    }
                #else
                    throw CLIError.unsupportedPlatform("device discovery needs Apple's Network framework")
                #endif
            }
        }
    }

    struct Wake: AsyncParsableCommand {
        static let configuration = CommandConfiguration.atv(
            "wake",
            abstract: "Wake a device from deep sleep and wait until it answers."
        )

        @OptionGroup var global: GlobalOptions

        @Option(help: "Seconds to keep trying.")
        var timeout: Double = 15

        func validate() throws {
            guard timeout > 0 else { throw ValidationError("--timeout must be positive") }
        }

        func run() async throws {
            let reporter = global.reporter
            try await reporting(reporter) {
                #if canImport(Network)
                    let awake = try await ATVClient.wake(try await global.resolveDevice(), timeout: timeout)
                    reporter.success([("device", Format.device(awake))], text: Format.deviceText(awake))
                #else
                    throw CLIError.unsupportedPlatform("waking a device needs Apple's Network framework")
                #endif
            }
        }
    }
}

#if canImport(Network)
    extension PresenceEvent {
        /// The pyatv-style event name.
        var name: String {
            switch self {
            case .appeared: return "appeared"
            case .updated: return "updated"
            case .disappeared: return "disappeared"
            case .diagnostic: return "diagnostic"
            }
        }

        var fields: JSONFields {
            var fields: JSONFields = [("event", .string(name))]
            if case .diagnostic(let diagnostic) = self {
                fields.append(("diagnostic", .string(diagnostic.description)))
            } else if let config = configuration {
                fields.append(("device", Format.device(config)))
            }
            return fields
        }

        var text: String {
            if case .diagnostic(let diagnostic) = self { return "diagnostic: \(diagnostic)" }
            guard let config = configuration else { return name }
            return "\(name): \(config.name) (\(config.address))"
        }
    }

    extension Reporter {
        func report(_ event: PresenceEvent) {
            success(event.fields, text: event.text)
        }
    }
#endif
