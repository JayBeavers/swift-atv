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
        #expect(options.strategy == .allAllowed)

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

    @Test func streamCommandsParseURLsPathsAndPCMFormat() throws {
        let play = try parse(
            ["play_url", "https://example.com/a.mp4", "--position", "12.5"], as: StreamCommands.PlayURL.self)
        #expect(play.position == 12.5)
        #expect(mediaURL(from: play.url).scheme == "https")
        #expect(mediaURL(from: "~/Movies/a.mp4").isFileURL)
        #expect(mediaURL(from: "/tmp/a.mp4").path == "/tmp/a.mp4")
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["play-url", "x", "--position", "-1"]) }

        let stream = try parse(
            ["stream-file", "-", "--sample-rate", "48000", "--title", "Song"], as: StreamCommands.StreamFile.self)
        #expect(stream.path == "-")
        #expect(stream.sampleRate == 48_000)
        #expect(try stream.mediaMetadata()?.title == "Song")
        let bare = try parse(["stream_file", "song.m4a"], as: StreamCommands.StreamFile.self)
        #expect(try bare.mediaMetadata() == nil)
    }

    @Test func presenceCommandsParseTimeouts() throws {
        let watch = try parse(["watch", "--disappearance-delay", "3", "--json"], as: PresenceCommands.Watch.self)
        #expect(watch.disappearanceDelay == 3)
        let wake = try parse(["wake", "--name", "Den", "--timeout", "30"], as: PresenceCommands.Wake.self)
        #expect(wake.timeout == 30)
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["wake", "--timeout", "0"]) }
    }

    @Test func inputCommandsParseActionsButtonsAndProfiles() throws {
        let siri = try parse(["siri"], as: InputCommands.Siri.self)
        #expect(siri.action == .hold)
        let voice = try parse(["voice-input", "-"], as: InputCommands.VoiceInput.self)
        #expect(voice.path == "-")

        let pad = try parse(["gamepad", "a", "up", "r2", "--hold", "0.2"], as: InputCommands.Gamepad.self)
        #expect(pad.buttons == [.a, .up, .r2])
        #expect(pad.profile == .extendedGamepad)
        #expect(throws: (any Error).self) {
            try SwiftATVCommand.parseAsRoot(["gamepad", "b", "--profile", "micro"])
        }
        #expect(throws: (any Error).self) { try SwiftATVCommand.parseAsRoot(["gamepad"]) }
        #expect(ATVProtocol(argument: "RAOP") == .raop)
    }

    @Test func gamepadButtonsPressOnlyTheirOwnControl() {
        #expect(GamepadButton.a.pressedState.buttonA == 1)
        #expect(GamepadButton.down.pressedState.dpadY == -1)
        #expect(GamepadButton.left.pressedState.dpadX == -1)
        #expect(GamepadButton.r2.pressedState.rightTrigger == 1)
        for button in GamepadButton.allCases {
            var state = button.pressedState
            state.buttonA = 0
            state.buttonB = 0
            state.buttonX = 0
            state.buttonY = 0
            state.buttonMenu = 0
            state.dpadX = 0
            state.dpadY = 0
            state.leftShoulder = 0
            state.rightShoulder = 0
            state.leftTrigger = 0
            state.rightTrigger = 0
            #expect(state == GameControllerState())
        }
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
