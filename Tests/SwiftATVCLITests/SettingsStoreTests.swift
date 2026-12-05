import Foundation
import SwiftATV
import Testing

@testable import SwiftATVCLI

@Suite("Settings storage and device selection")
struct SettingsStoreTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("swift-atv-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    @Test func missingFileLoadsEmptyVault() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileSettingsStore(url: root.appendingPathComponent("absent.json"))
        #expect(try store.load() == ATVSettingsVault())
    }

    @Test func saveWritesOwnerOnlyFileAndRoundTrips() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("nested/settings.json")
        let store = FileSettingsStore(url: url)

        var settings = ATVSettings()
        settings.setCredentials("secret", for: .companion)
        var vault = ATVSettingsVault()
        vault.saveSettings(settings, for: AppleTVConfiguration(address: "10.0.0.2", name: "Den", identifier: "DEN"))
        try store.save(vault)
        try store.save(vault)

        #expect(try permissions(url) == 0o600)
        #expect(try permissions(url.deletingLastPathComponent()) == 0o700)
        #expect(try store.load() == vault)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers == ["settings.json"])
    }

    @Test func saveTightensExistingFilePermissions() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("settings.json")
        FileManager.default.createFile(
            atPath: url.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o644])
        try FileSettingsStore(url: url).save(ATVSettingsVault())
        #expect(try permissions(url) == 0o600)
    }

    @Test func corruptFileIsASettingsError() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("settings.json")
        try Data("not json".utf8).write(to: url)
        #expect(throws: CLIError.self) { try FileSettingsStore(url: url).load() }
    }

    private let devices = [
        AppleTVConfiguration(address: "10.0.0.2", name: "Den", identifier: "DEN"),
        AppleTVConfiguration(
            address: "10.0.0.3",
            name: "Living Room",
            services: [ServiceInfo(protocol: .mrp, port: 49152, identifier: "LR-MRP")],
            identifier: "LR"
        ),
    ]

    @Test func selectorMatchesIdentifierNameOrAddress() throws {
        #expect(try DeviceSelector(identifiers: ["LR-MRP"]).select(from: devices).name == "Living Room")
        #expect(try DeviceSelector(name: "living room").select(from: devices).identifier == "LR")
        #expect(try DeviceSelector(address: "10.0.0.2").select(from: devices).name == "Den")
        #expect(try DeviceSelector(identifiers: ["X", "DEN"]).select(from: devices).name == "Den")
    }

    @Test func selectorRejectsMissingAndAmbiguousDevices() throws {
        #expect(throws: CLIError.deviceNotFound("name Office")) {
            try DeviceSelector(name: "Office").select(from: devices)
        }
        #expect(throws: CLIError.ambiguousDevice(["Den", "Living Room"])) {
            try DeviceSelector().select(from: devices)
        }
        #expect(throws: CLIError.deviceNotFound("no devices discovered")) {
            try DeviceSelector().select(from: [])
        }
        #expect(try DeviceSelector().select(from: [devices[0]]).name == "Den")
    }
}
