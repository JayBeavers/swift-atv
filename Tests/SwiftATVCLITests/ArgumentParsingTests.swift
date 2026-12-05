import ArgumentParser
import Foundation
import SwiftATV
import Testing

@testable import SwiftATVCLI

@Suite("Argument parsing")
struct ArgumentParsingTests {
    private func parse<T: ParsableCommand>(_ arguments: [String], as type: T.Type) throws -> T {
        let command = try SwiftATVCommand.parseAsRoot(arguments)
        return try #require(command as? T)
    }

    @Test func remoteChainsButtonsWithGlobalOptions() throws {
        let remote = try parse(
            ["remote", "up", "play-pause", "SELECT", "--id", "aa,bb", "-i", "cc", "--json"],
            as: RemoteCommands.Remote.self
        )
        #expect(remote.buttons == [.up, .playPause, .select])
        #expect(remote.global.identifierFilter == ["aa", "bb", "cc"])
        #expect(remote.global.json)
        #expect(remote.action == .singleTap)
    }

    @Test func remoteActionAppliesOnlyToNavigationButtons() throws {
        let remote = try parse(["remote", "home", "--action", "hold"], as: RemoteCommands.Remote.self)
        #expect(remote.action == .hold)
        #expect(throws: (any Error).self) {
            try SwiftATVCommand.parseAsRoot(["remote", "play", "--action", "double"])
        }
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["remote"]) }
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["remote", "jump"]) }
    }

    @Test func everyRemoteButtonParsesFromItsPyatvName() {
        for button in RemoteButton.allCases {
            #expect(RemoteButton(argument: button.rawValue) == button)
            #expect(RemoteButton(argument: button.rawValue.replacingOccurrences(of: "_", with: "-")) == button)
        }
    }

    @Test func kebabAliasesResolveToPyatvCommands() throws {
        let volume = try parse(["set-volume", "42.5"], as: AudioCommands.SetVolume.self)
        #expect(volume.level == 42.5)
        _ = try parse(["accounts"], as: AppCommands.AccountList.self)
        _ = try parse(["push_updates"], as: PushCommands.PushUpdates.self)
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["set_volume", "101"]) }
    }

    @Test func protocolOptionsSetConnectOrder() throws {
        let playing = try parse(
            ["playing", "--protocol", "airplay", "--protocol", "MRP", "--request-timeout", "2"],
            as: MetadataCommands.PlayingCommand.self
        )
        let options = playing.global.connectOptions
        #expect(options.protocols == [.airPlay, .mrp])
        #expect(options.requestTimeout == 2)
        #expect(options.runtimeRequestTimeout == 2)

        let defaults = try parse(["playing"], as: MetadataCommands.PlayingCommand.self)
        #expect(defaults.global.connectOptions.protocols == ConnectOptions.defaultProtocolOrder)
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["playing", "--protocol", "dmap"]) }
    }

    @Test func pairTakesOneProtocolAndAnOptionalPin() throws {
        let pair = try parse(["pair", "--protocol", "companion", "--pin", "1234"], as: DiscoveryCommands.Pair.self)
        #expect(pair.global.protocols == [.companion])
        #expect(pair.pin == "1234")
        #expect(throws: (any Error).self) {
            try SwiftATVCommand.parseAsRoot(["pair", "--protocol", "mrp", "--protocol", "airplay"])
        }
    }

    @Test func globalOptionValidation() {
        #expect(throws: (any Error).self) {
            try SwiftATVCommand.parseAsRoot(["playing", "--keychain", "--settings", "/tmp/x.json"])
        }
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["scan", "--scan-timeout", "0"]) }
    }

    @Test func mediaCommandAcceptsSnakeAndCamelCase() throws {
        let command = try parse(
            ["media_command", "skip_forward", "--interval", "30", "--repeat", "track", "--negative"],
            as: MediaCommandCommands.SendMediaCommand.self
        )
        #expect(command.command == .skipForward)
        #expect(command.options.skipInterval == 30)
        #expect(command.options.repeatState == .track)
        #expect(command.options.negative == true)
        #expect(MediaRemoteCommand(argument: "togglePlayPause") == .togglePlayPause)
        #expect(MediaRemoteCommand(argument: "fast_forward_15_seconds") == .fastForward15Seconds)
        #expect(MediaRemoteCommand(argument: "nope") == nil)
    }

    @Test func settersParseEnumTokens() throws {
        let shuffle = try parse(["set_shuffle", "albums"], as: RemoteCommands.SetShuffle.self)
        #expect(shuffle.state == .albums)
        let repeatCommand = try parse(["set_repeat", "all"], as: RemoteCommands.SetRepeat.self)
        #expect(repeatCommand.state == .all)
        let position = try parse(["set_position", "90"], as: RemoteCommands.SetPosition.self)
        #expect(position.seconds == 90)
    }

    @Test func settingsStoreFollowsOptions() throws {
        let custom = try parse(["playing", "--settings", "/tmp/atv.json"], as: MetadataCommands.PlayingCommand.self)
        #expect(custom.global.settingsStore().location == "/tmp/atv.json")
        let defaults = try parse(["playing"], as: MetadataCommands.PlayingCommand.self)
        #expect(defaults.global.settingsStore().location == FileSettingsStore.defaultURL.path)
        #expect(FileSettingsStore.defaultURL.path.hasSuffix("/.swift-atv/settings.json"))
    }

    @Test func credentialOptionsOverrideStoredSettings() throws {
        let config = AppleTVConfiguration(address: "10.0.0.2", name: "Den", identifier: "DEN")
        var stored = ATVSettings()
        stored.setCredentials("stored-mrp", for: .mrp)
        stored.setCredentials("stored-companion", for: .companion)
        var vault = ATVSettingsVault()
        vault.saveSettings(stored, for: config)

        let command = try parse(
            ["playing", "--mrp-credentials", "cli-mrp", "--airplay-password", "pw"],
            as: MetadataCommands.PlayingCommand.self
        )
        let settings = command.global.settings(for: config, vault: vault)
        #expect(settings.credentials(for: .mrp) == "cli-mrp")
        #expect(settings.credentials(for: .companion) == "stored-companion")
        #expect(settings.protocols.airplay.password == "pw")
        #expect(settings.clientIdentity == stored.clientIdentity)
    }

    @Test func everyGroupedCommandHasAUniqueName() {
        let names = SwiftATVCommand.groups.flatMap(\.subcommands).flatMap { command in
            [command.configuration.commandName ?? ""] + command.configuration.aliases
        }
        #expect(Set(names).count == names.count)
    }
}

@Suite("Remote buttons")
struct RemoteButtonTests {
    @Test func buttonsCallTheMatchingRemoteMethod() async throws {
        let remote = RecordingRemote()
        try await RemoteButton.up.press(on: remote, action: .doubleTap, interval: 0)
        try await RemoteButton.playPause.press(on: remote, action: .singleTap, interval: 0)
        try await RemoteButton.skipForward.press(on: remote, action: .singleTap, interval: 15)
        try await RemoteButton.wakeUp.press(on: remote, action: .singleTap, interval: 0)
        #expect(remote.calls == ["up(Double Tap)", "playPause", "skipForward(15.0)", "wakeUp"])
    }
}

private final class RecordingRemote: RemoteControl, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var calls: [String] { lock.withLock { recorded } }

    private func record(_ call: String) { lock.withLock { recorded.append(call) } }

    func up(action: InputAction) async throws(ATVError) { record("up(\(action))") }
    func down(action: InputAction) async throws(ATVError) { record("down(\(action))") }
    func left(action: InputAction) async throws(ATVError) { record("left(\(action))") }
    func right(action: InputAction) async throws(ATVError) { record("right(\(action))") }
    func play() async throws(ATVError) { record("play") }
    func playPause() async throws(ATVError) { record("playPause") }
    func pause() async throws(ATVError) { record("pause") }
    func stop() async throws(ATVError) { record("stop") }
    func next() async throws(ATVError) { record("next") }
    func previous() async throws(ATVError) { record("previous") }
    func select(action: InputAction) async throws(ATVError) { record("select(\(action))") }
    func menu(action: InputAction) async throws(ATVError) { record("menu(\(action))") }
    func volumeUp() async throws(ATVError) { record("volumeUp") }
    func volumeDown() async throws(ATVError) { record("volumeDown") }
    func home(action: InputAction) async throws(ATVError) { record("home(\(action))") }
    func homeHold() async throws(ATVError) { record("homeHold") }
    func topMenu() async throws(ATVError) { record("topMenu") }
    func suspend() async throws(ATVError) { record("suspend") }
    func wakeUp() async throws(ATVError) { record("wakeUp") }
    func skipForward(interval: TimeInterval) async throws(ATVError) { record("skipForward(\(interval))") }
    func skipBackward(interval: TimeInterval) async throws(ATVError) { record("skipBackward(\(interval))") }
    func setPosition(_ position: Int) async throws(ATVError) { record("setPosition(\(position))") }
    func setShuffle(_ state: ShuffleState) async throws(ATVError) { record("setShuffle(\(state))") }
    func setRepeat(_ state: RepeatState) async throws(ATVError) { record("setRepeat(\(state))") }
    func channelUp() async throws(ATVError) { record("channelUp") }
    func channelDown() async throws(ATVError) { record("channelDown") }
    func screensaver() async throws(ATVError) { record("screensaver") }
    func guide() async throws(ATVError) { record("guide") }
    func controlCenter() async throws(ATVError) { record("controlCenter") }
}
