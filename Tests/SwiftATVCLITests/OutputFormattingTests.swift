import Foundation
import SwiftATV
import Testing

@testable import SwiftATVCLI

@Suite("JSON output")
struct OutputFormattingTests {
    private static let date = Date(timeIntervalSince1970: 1_586_191_864.758)
    private static let utc = TimeZone(identifier: "UTC")!

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var all: [String] { lock.withLock { stored } }
        func append(_ line: String) { lock.withLock { stored.append(line) } }
    }

    private func reporter(json: Bool) -> (Reporter, Lines) {
        let lines = Lines()
        let reporter = Reporter(json: json, sink: OutputSink { lines.append($0) }, now: { Self.date })
        return (reporter, lines)
    }

    private func object(_ line: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    @Test func rendersOrderedCompactJSON() {
        let value = JSONValue.object([
            ("b", .int(1)),
            ("a", .array([.bool(true), .null, .double(20), .double(.nan)])),
            ("text", .string("quote\" back\\ line\n tab\t bell\u{07} ∆")),
        ])
        #expect(
            value.description
                == #"{"b": 1, "a": [true, null, 20.0, null], "text": "quote\" back\\ line\n tab\t bell\u0007 ∆"}"#
        )
    }

    @Test func timestampIsISO8601WithOffset() {
        #expect(Reporter.timestamp(Self.date, timeZone: Self.utc) == "2020-04-06T16:51:04.758Z")
        let plusTwo = TimeZone(secondsFromGMT: 7200)!
        #expect(Reporter.timestamp(Self.date, timeZone: plusTwo) == "2020-04-06T18:51:04.758+02:00")
    }

    @Test func successEnvelopeLeadsWithResultAndDatetime() throws {
        let (reporter, lines) = reporter(json: true)
        reporter.success([("command", .string("menu"))], text: "ignored")
        let line = try #require(lines.all.first)
        #expect(line.hasPrefix(#"{"result": "success", "datetime": ""#))
        #expect(line.hasSuffix(#", "command": "menu"}"#))
        let parsed = try object(line)
        #expect(parsed["command"] as? String == "menu")
    }

    @Test func textModePrintsTextOnlyWhenNonEmpty() {
        let (reporter, lines) = reporter(json: false)
        reporter.success([("command", .string("menu"))], text: "")
        reporter.success([], text: "Playing")
        #expect(lines.all == ["Playing"])
    }

    @Test func failuresCarryAtvscriptErrorCodes() throws {
        let (reporter, lines) = reporter(json: true)
        reporter.failure(CLIError.deviceNotFound("id abc"))
        reporter.failure(ATVError.notSupported("touch"))
        reporter.failure(ATVError.connectionLost("reset"))
        let parsed = try lines.all.map(object)
        #expect(parsed.map { $0["result"] as? String } == ["failure", "failure", "failure"])
        #expect(parsed[0]["error"] as? String == "device_not_found")
        #expect(parsed[0]["exception"] as? String == "Device not found: id abc")
        #expect(parsed[1]["error"] as? String == "unsupported_command")
        #expect(parsed[2]["error"] == nil)
        #expect(parsed[2]["exception"] as? String == "Connection lost: reset")
    }

    @Test func playingUsesAtvscriptKeys() {
        let playing = Playing(
            mediaType: .music,
            deviceState: .paused,
            title: "Song",
            totalTime: 395,
            position: 1,
            shuffle: .off,
            repeatState: .all,
            hash: "h",
            app: App(name: "Music", identifier: "com.apple.TVMusic")
        )
        let rendered = JSONValue.object(Format.playing(playing)).description
        #expect(rendered.hasPrefix(#"{"hash": "h", "media_type": "music", "device_state": "paused", "title": "Song""#))
        #expect(rendered.contains(#""total_time": 395, "position": 1, "shuffle": "off", "repeat": "all""#))
        #expect(rendered.hasSuffix(#""app": "Music", "app_id": "com.apple.TVMusic"}"#))
        #expect(Format.playingText(playing).contains("Position: 1/395s"))
    }

    @Test func scanDeviceShape() throws {
        let config = AppleTVConfiguration(
            address: "10.0.10.81",
            name: "Living Room",
            services: [
                ServiceInfo(protocol: .mrp, port: 49152, identifier: "MRP-ID", pairingRequirement: .notNeeded),
                ServiceInfo(protocol: .airPlay, port: 7000, identifier: "AA:BB", pairingRequirement: .mandatory),
            ],
            deviceInfo: DeviceInfo(operatingSystem: .tvOS, version: "17.1", model: .gen4K, modelString: "AppleTV6,2")
        )
        let parsed = try object(JSONValue.object([("devices", .array([Format.device(config)]))]).description)
        let device = try #require((parsed["devices"] as? [[String: Any]])?.first)
        #expect(device["identifier"] as? String == "MRP-ID")
        #expect(device["all_identifiers"] as? [String] == ["AA:BB", "MRP-ID"])
        let info = try #require(device["device_info"] as? [String: Any])
        #expect(info["model"] as? String == "AppleTV6,2")
        #expect(info["model_str"] as? String == "Apple TV 4K")
        #expect(info["operating_system"] as? String == "tvos")
        #expect(info["mac"] is NSNull)
        let services = try #require(device["services"] as? [[String: Any]])
        #expect(services.map { $0["protocol"] as? String } == ["mrp", "airplay"])
        #expect(services.map { $0["pairing"] as? String } == ["not_needed", "mandatory"])
        #expect(Format.scanText(ATVScanSummary(devices: [])) == "No devices found.")
    }

    @Test func capabilitiesSortAndCarryDiagnostics() {
        let rendered = Format.capabilities([
            .remote(.up): CapabilityInfo(state: .available),
            .apps(.list): CapabilityInfo(state: .unavailable, options: ["diagnostic": "timeout"]),
        ]).description
        #expect(
            rendered
                == #"{"apps.list": {"state": "unavailable", "options": {"diagnostic": "timeout"}}, "remote.up": {"state": "available"}}"#
        )
    }

    @Test func pushEventsMatchAtvscriptLines() throws {
        let (reporter, lines) = reporter(json: true)
        reporter.report(.power(.on))
        reporter.report(.volume(20))
        reporter.report(.outputDevices([OutputDevice(identifier: "X", name: "Living room", volume: 50)]))
        reporter.report(.focus(.unfocused))
        reporter.report(.finished)
        reporter.report(.connectionLost("reset by peer"))
        let parsed = try lines.all.map(object)
        #expect(parsed[0]["power_state"] as? String == "on")
        #expect(parsed[1]["volume"] as? Double == 20)
        #expect((parsed[2]["output_devices"] as? [[String: Any]])?.first?["name"] as? String == "Living room")
        #expect(parsed[3]["focus_state"] as? String == "unfocused")
        #expect(parsed[4]["push_updates"] as? String == "finished")
        #expect(parsed[4]["result"] as? String == "success")
        #expect(parsed[5]["result"] as? String == "failure")
        #expect(parsed[5]["connection"] as? String == "lost")
        #expect(parsed[5]["exception"] as? String == "reset by peer")
        #expect(PushEvent.connectionClosed.isFailure)
        #expect(!PushEvent.finished.isFailure)
    }

    #if canImport(Network)
        @Test func presenceEventsCarryEventNameAndDevice() throws {
            let config = AppleTVConfiguration(
                address: "10.0.10.81",
                name: "Den",
                services: [ServiceInfo(protocol: .companion, port: 49153, identifier: "DEN-ID")]
            )
            let (reporter, lines) = reporter(json: true)
            reporter.report(PresenceEvent.appeared(config))
            reporter.report(PresenceEvent.disappeared(config))
            let parsed = try lines.all.map(object)
            #expect(parsed.map { $0["event"] as? String } == ["appeared", "disappeared"])
            #expect((parsed[0]["device"] as? [String: Any])?["identifier"] as? String == "DEN-ID")
            #expect(PresenceEvent.updated(config, previous: config).text == "updated: Den (10.0.10.81)")
        }
    #endif

    @Test func artworkExtensionFollowsMimetype() {
        #expect(MetadataCommands.ArtworkSave.fileExtension(for: "image/jpeg") == "jpg")
        #expect(MetadataCommands.ArtworkSave.fileExtension(for: "image/PNG") == "png")
        #expect(MetadataCommands.ArtworkSave.fileExtension(for: "application/octet-stream") == "bin")
    }
}
