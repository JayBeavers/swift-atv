# SwiftATV

A Swift library for discovering, pairing with, and controlling Apple TV and AirPlay devices. Port of the Python [pyatv](https://github.com/postlund/pyatv) library to idiomatic Swift.

## Features

- **Device Discovery** -- Scan the local network for Apple TV, HomePod, and AirPlay devices using Bonjour/mDNS, including live TXT resolution, Companion-only identifiers, port-0 deep-sleep detection, and optional scan diagnostics
- **Wake from Deep Sleep** -- `ATVClient.wake(_:)` wakes a sleeping Apple TV through the Bonjour Sleep Proxy (mDNS queries and TCP knocks) with a Wake-on-LAN fallback, and waits until it accepts connections
- **Presence Watching** -- `ATVClient.watch()` keeps Bonjour browsing running and streams debounced `appeared`, `updated` and `disappeared` events per device
- **Pairing** -- Full HAP SRP-6a pair-setup (PIN entry) and pair-verify over Companion, direct MRP, and AirPlay 2 links, with protocol-agnostic pairing code direction metadata and pairing results
- **Credential Persistence** -- Pairing results can be applied directly to `ATVSettings`, and `ATVSettingsVault` stores settings by any known Apple TV identifier
- **Connect Metadata** -- `ConnectOptions` and `ConnectResult` expose protocol order, setup/runtime timeouts, primary protocol, active protocols, enriched per-protocol attempts, and setup diagnostics
- **Timeout-Bounded Requests** -- Connection setup and post-connect command exchanges apply structured timeouts and cancellation cleanup
- **Preflight Helpers** -- Query effective pairing status, connectable protocols, and the preferred pairing service before opening network connections, including AirPlay MRP tunnel credential requirements
- **Remote Control** -- Send navigation, playback, and media commands (play, pause, menu, home, volume, etc.)
- **Metadata and Push Updates** -- Refresh now-playing metadata on demand, read artwork/current app, and subscribe to direct or tunneled MRP push updates
- **Connection Events** -- Observe primary connection loss and explicit-close events from the unified device facade
- **App Management** -- List installed apps and launch them by bundle ID
- **User Accounts** -- List and switch between user profiles
- **Power Control** -- Turn devices on/off and monitor power state
- **Audio Control** -- Adjust volume when protocol state confirms volume control, and manage output devices over direct or AirPlay-tunneled MRP
- **Touch/Gesture Input** -- Send swipe, tap, and click gestures when Companion touch setup is available
- **Virtual Keyboard Input** -- Read, clear, append, and replace text in focused Apple TV text fields over Companion; clear, append, and replace over direct or AirPlay-tunneled MRP
- **Siri** -- Press or hold the Siri button over MRP (Companion as a fallback), and ask Siri by streaming 16 kHz mono Opus over Companion, as the iPhone remote does (verified on tvOS 27), or PCM over MRP (not heard on tvOS 27)
- **Virtual Game Controllers** -- Register a micro or extended gamepad over MRP and send button, axis, and digitizer state (message layouts unverified on a device)
- **Encrypted Communication** -- ChaCha20-Poly1305 over Companion, MRP, and AirPlay 2 HAP-encrypted links
- **Local Client Identity** -- Configure the controller/app identity sent during pairing and protocol setup with `ATVSettings.clientIdentity`, including the stable Companion Rapport identifier
- **State-backed Capabilities** -- Typed capability availability reflects protocol state and diagnostics instead of assuming every connected interface is ready
- **Broad Media Commands** -- Query and send supported MediaRemote commands through `mediaCommands`
- **Typed throws** -- Every public method is `async throws(ATVError)` so you get exhaustive error matching, including structured timeout context
- **Streaming** -- Play URLs and local files over AirPlay, and stream audio files or raw PCM over RAOP (PCM or ALAC, AirPlay 1 or 2) with metadata, artwork, progress and volume
- **Command-Line Tool** -- `swift-atv`, modelled on pyatv's `atvremote` and `atvscript`: scan, pair, remote control, metadata, power, audio, apps, accounts, keyboard, push updates, streaming, presence watching, wake, Siri, and game controllers, with `atvscript`-style JSON output and a file or Keychain credential vault
- **Multi-Protocol** -- Unified facade across direct MRP, AirPlay-tunneled MRP, and Companion, including Companion-derived AirPlay tunnel attempts for Apple TV discoveries with only Companion advertised

## Requirements

- Swift 6.3+
- macOS 13+ / iOS 16+ / tvOS 16+
- The `swift-atv` command-line tool discovers devices with Apple's Network framework, so it runs on macOS; it builds on Linux but cannot scan there

## Installation

### Swift Package Manager

Add SwiftATV to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/jakejarvis/swift-atv.git", branch: "main"),
]
```

> SwiftATV is pre-1.0; API may change in minor releases. For production apps,
> replace `branch: "main"` with a tagged release version or exact revision and
> review the [CHANGELOG](CHANGELOG.md) before upgrading.

Then add it as a dependency to your target:

```swift
.target(
    name: "YourApp",
    dependencies: [
        .product(name: "SwiftATV", package: "swift-atv"),
    ]
),
```

### Xcode App Consumers

Xcode apps can add SwiftATV through **Package Dependencies** or use the same
package URL from an Xcode-managed project. SwiftATV checks in the generated MRP
protobuf Swift sources, so app consumers do not need to approve or skip the
SwiftProtobuf package plugin for SwiftATV itself.

```bash
xcodebuild -project YourApp.xcodeproj -scheme YourScheme -destination 'platform=macOS' test
```

No `Crypto_..._PackageProduct` DerivedData symlink workaround is expected on
Apple platforms: SwiftATV uses system `CryptoKit` there and only depends on
SwiftCrypto's `Crypto` product for Linux builds.

Some Xcode versions still emit dependency-scan warnings from SwiftNIO targets
such as `NIOCore`, `NIOPosix`, `Atomics`, and related internal helper modules.
SwiftATV's manifest only links the NIO products it imports directly, so those
warnings are upstream package graph noise rather than a SwiftATV dependency on
unused umbrella products.

The top-level facade is `ATVClient`, so module-qualified type references remain
available in consumers:

```swift
import SwiftATV

let protocolName: SwiftATV.ATVProtocol = .mrp
let devices = try await ATVClient.scan(protocols: [protocolName])
```

## Quick Start

### Discover Devices

```swift
import SwiftATV

let devices = try await ATVClient.scan(timeout: 5.0)

for device in devices {
    print("\(device.name) at \(device.address)")
    print("  Identifier: \(device.mainIdentifier ?? "unknown")")
    print("  Model: \(device.deviceInfo.model)")
    print("  Services: \(device.services.map(\.protocol))")
}
```

Use `ATVClient.scanWithDiagnostics` when a caller needs to distinguish a clean
"no devices found" scan from non-fatal Bonjour browser, resolver, or empty-TXT
failures. As in pyatv, a device is marked `deepSleep` when every protocol
service it advertises reports port 0:

```swift
let result = try await ATVClient.scanWithDiagnostics(timeout: 5.0)
for diagnostic in result.diagnostics {
    print("\(diagnostic.serviceType): \(diagnostic.message)")
}
```

A single scan window can miss a device that answers late. `ATVClient.watch`
keeps browsing and reports changes instead. It merges devices by the same rules
as `scan`, resolves each endpoint once and again when its TXT record changes,
and reports a device gone only after all its services stay gone for
`disappearanceDelay` seconds (default 10), since Bonjour removals flap:

```swift
for await event in ATVClient.watch() {
    switch event {
    case .appeared(let device): print("+ \(device.name) at \(device.address)")
    case .updated(let device, _): print("~ \(device.name) deepSleep=\(device.deepSleep)")
    case .disappeared(let device): print("- \(device.name)")
    case .diagnostic(let diagnostic): print("! \(diagnostic)")
    }
}
```

Cancel the iterating task to stop browsing.

A scan marks a sleeping Apple TV with `deepSleep`. `ATVClient.wake` wakes it the
way an iOS device does: it queries the device's services over mDNS and opens
TCP connections to its service ports, which makes the Bonjour Sleep Proxy wake
it. When `deviceInfo.macAddress` is known it also sends a Wake-on-LAN magic
packet. It repeats this about every two seconds until a connection succeeds or
the timeout passes, following the device to a new address if it moves:

```swift
if device.deepSleep {
    device = try await ATVClient.wake(device, timeout: 15)
}
let connection = try await ATVClient.connect(device)
```

### Connect and Control

```swift
// Connect to a discovered device
let connection = try await ATVClient.connect(device)
let atv = connection.device

print("Connected with \(connection.primaryProtocol)")

// Remote control
try await atv.remoteControl.home()
try await atv.remoteControl.select()
try await atv.remoteControl.play()
try await atv.remoteControl.volumeUp()

// Navigate
try await atv.remoteControl.up()
try await atv.remoteControl.down()
try await atv.remoteControl.left()
try await atv.remoteControl.right()

// Apps
let apps = try await atv.apps.appList()
try await atv.apps.launchApp(bundleID: "com.apple.TVMovies")

// Power
try await atv.power.turnOff()

// Keyboard text entry, when a text field is focused on the Apple TV
if atv.capabilities.isAvailable(.keyboard(.textSet)) {
    try await atv.keyboard.textSet("Movie title")
}

// Siri: hold the button, or ask with 20 ms Opus packets (16 kHz mono) over Companion
try await atv.siri.siri(action: .hold)
let voice = try await atv.siri.startVoiceInput(format: .opus16kHzMono)
for packet in opusPackets {
    try await voice.send(packet, packetDescriptions: [VoiceInputPacketDescription(startOffset: 0, dataByteSize: UInt32(packet.count))])
}
try await voice.finish()  // keep the connection open while Siri answers

// Virtual game controller over MRP
let pad = try await atv.gameControllers.register(
    GameControllerDescriptor(name: "Pad", profile: .extendedGamepad)
)
var state = GameControllerState()
state.buttonA = 1
try await pad.send(state)
try await pad.unregister()

// Clean up
await atv.close()
```

### Pair with a Device

```swift
var vault = try keychain.loadSettingsVault() ?? ATVSettingsVault()
var settings = vault.settings(for: device)
settings.clientIdentity.name = "Clicker"

let handler = try await ATVClient.pair(
    device,
    protocol: .companion,
    settings: settings
)

// Start the handshake. Current Companion and MRP flows display a PIN on screen.
try await handler.begin()

// Build the right UI from the protocol-agnostic pairing direction.
switch handler.pairingCodeDirection {
case .deviceProvided:
    print("Enter the PIN shown on \(device.name).")
    try await handler.pin(userEnteredPIN)
case .clientProvided(let pin):
    print("Enter this PIN on \(device.name): \(pin)")
}

// Complete pair-setup and persist the result into the matching protocol bucket.
let pairing = try await handler.finish()
vault.savePairing(pairing, configuration: device, baseSettings: settings)
try keychain.store(vault)

await handler.close()
```

Use `.mrp` instead of `.companion` to pair against the direct Media Remote
Protocol service. Use `.airPlay` to pair for AirPlay 2 HAP credentials used by
the MRP tunnel. `settings.apply(pairing)` copies the paired service identifier
and HAP credentials into the correct protocol settings; `vault.savePairing`
does the same before storing the settings under every known device identifier.

`ATVClient.connect` tries enabled services in the `ConnectOptions.protocols`
order and returns `ConnectResult` when a usable protocol connects. The default
order is direct MRP, then the AirPlay 2 MRP tunnel, then Companion. Pass
`ConnectOptions(protocols: [.mrp])` for strict direct MRP,
`ConnectOptions(protocols: [.companion, .mrp], strategy: .allAllowed)` when
Companion should be the primary facade route, or
`ConnectOptions(strategy: .allAllowed)` when you want SwiftATV to attach every
usable allowed protocol before returning. The tunnel uses AirPlay credentials
first, then Companion credentials when AirPlay credentials are absent.
When discovery only returns Companion but reusable HAP credentials are
available, SwiftATV can still try the AirPlay MRP tunnel on the default AirPlay
port.
`ConnectOptions(requestTimeout:)` bounds direct MRP and Companion TCP setup,
setup request/response exchanges, and AirPlay HTTP/RTSP setup.
`ConnectOptions(runtimeRequestTimeout:)` bounds post-connect MRP and Companion
command request/response exchanges.
Companion always requires credentials. When both settings and a service contain
credentials for the same protocol, `ATVSettings` wins. When auto-connect
exhausts all options, the thrown `ATVError.connectionFailed` contains
`ConnectionAttemptError` entries for every attempted protocol, including
service identifier, credential source, derived AirPlay-tunnel flag, and
preflight status.

Use `device.connectableProtocols(settings:)`,
`device.preferredPairingService(settings:)`, and
`service.effectivePairingStatus(settings:)` to apply SwiftATV's protocol policy
before starting pairing or connect UI. `connectableProtocols` defaults to
`ConnectOptions.defaultProtocolOrder`; pass `protocols:` to use the same order
as a custom connect button or fallback strategy. AirPlay services that Bonjour
reports as not needing pairing can still report missing credentials when the
MRP tunnel needs reusable HAP credentials.

### Check Capability Availability

Not every protocol implements every capability. Availability can change after
protocol events or a successful request. Companion media controls, volume,
power, apps, accounts, and keyboard focus start unavailable until the Apple TV
reports or proves that state; Companion touch can also be unavailable even when
the rest of Companion setup succeeds. Output-device list and mutation capabilities
become available when MRP or AirPlay-tunneled MRP reports route state.

```swift
if atv.capabilities.isAvailable(.keyboard(.textSet)) {
    try await atv.keyboard.textSet("Movie title")
}

// Check multiple capabilities at once
if atv.capabilities.inState(
    [.available],
    capabilities: .mediaCommand(.play), .mediaCommand(.pause), .mediaCommand(.nextTrack)
) {
    // Full playback control is available
}

if atv.capabilities.isAvailable(.audio(.setOutputDevices)) {
    let speakers = await atv.audio.outputDevices
    try await atv.audio.setOutputDevices(speakers.map(\.identifier))
}

let playInfo = atv.mediaCommands.commandInfo(.play)
if playInfo.state == .available {
    try await atv.mediaCommands.send(.play)
}
```

## Command-Line Tool

The package ships a `swift-atv` executable built on the library's public API,
modelled on pyatv's `atvremote` and `atvscript`. Commands keep pyatv's
snake_case names and also accept kebab-case (`play_pause` or `play-pause`).

```bash
swift build -c release --product swift-atv
cp "$(swift build -c release --show-bin-path)/swift-atv" /usr/local/bin/

swift-atv scan                                  # all devices, plus scan diagnostics
swift-atv pair --name "Living Room" --protocol companion
swift-atv pair --name "Living Room" --protocol airplay
swift-atv remote --name "Living Room" up up select
swift-atv remote --id 6D797FD3-3538-427E-A47B-A32FC6CF3A69 home --action double
swift-atv playing --name "Living Room" --json
swift-atv push_updates --name "Living Room" --json
swift-atv play_url --name "Living Room" https://example.com/movie.mp4
swift-atv stream_file --name "Living Room" ~/Music/song.m4a
swift-atv watch --json                          # appeared/updated/disappeared until ENTER
swift-atv wake --name "Living Room"
swift-atv gamepad --name "Living Room" a up up
```

| Group | Commands |
|-------|----------|
| Discovery and pairing | `scan`, `pair` |
| Remote control | `remote <button>...` (up, down, left, right, select, menu, home, home_hold, top_menu, play, play_pause, pause, stop, next, previous, volume_up, volume_down, suspend, wakeup, skip_forward, skip_backward, channel_up, channel_down, screensaver, guide, control_center), `set_position`, `set_shuffle`, `set_repeat` |
| Metadata | `playing`, `artwork_save` |
| Media commands | `media_commands`, `media_command <command>` |
| Power | `power_state`, `turn_on`, `turn_off` |
| Audio | `volume`, `set_volume`, `output_devices`, `add_output_devices`, `remove_output_devices`, `set_output_devices` |
| Apps and accounts | `app_list`, `launch_app`, `account_list` (`accounts`), `switch_account` |
| Keyboard | `focus_state`, `text_get`, `text_set`, `text_append`, `text_clear` |
| Push updates | `push_updates` |
| Device | `device_info`, `features` |
| Streaming | `play_url <url\|path>`, `stream_file <path\|->` (`-` reads raw PCM from stdin; `--sample-rate`, `--channels`, `--bytes-per-channel`, `--title`, `--artist`, `--album`, `--artwork`) |
| Presence | `watch`, `wake` |
| Siri and game controllers | `siri`, `voice_input <path\|->` (16 kHz mono 16-bit PCM, sent as Opus over Companion on macOS; `--answer-wait`), `gamepad <button>...` (`--profile micro\|extended`, `--hold`) |

Every command takes the same device and output options: `--id`/`-i`
(repeatable or comma-separated), `--name`, `--address`, `--protocol`
(`mrp`, `airplay`, `companion`, `raop`; repeatable; sets the connect order, or the protocol to pair), `--scan-timeout`,
`--request-timeout`, `--mrp-credentials`/`--airplay-credentials`/`--companion-credentials`,
`--airplay-password`, `--settings`, `--keychain`, and `--json`. Without a
device filter, a command connects only when the scan finds exactly one device.
The CLI attaches every usable protocol, so each command uses the one that
supports it.

`pair` stores credentials in an `ATVSettingsVault` at
`~/.swift-atv/settings.json`, written with mode 0600 in a 0700 directory, and
later commands read them from there. `--settings <file>` picks another file;
on macOS `--keychain` keeps the vault in a login-Keychain item instead.

`--json` prints one object per result, in `atvscript`'s format: `result`
(`success` or `failure`), an ISO 8601 `datetime`, then the command's fields.
Failures add `exception` and, where `atvscript` defines one, `error`
(`device_not_found` or `unsupported_command`). `push_updates` prints the power
state first, then one line per update until ENTER is pressed, and exits
non-zero with `"connection": "closed"` or `"lost"` if the connection drops.
Argument errors are reported by the parser as text, not JSON.

## Architecture

SwiftATV uses a **multi-protocol facade** architecture, routing each command to the highest-priority protocol that supports it:

```
             ┌─────────────────────┐
             │   AppleTVDevice     │  (unified interface)
             │   ├─ remoteControl  │
             │   ├─ apps           │
             │   ├─ power          │
             │   ├─ audio          │
             │   ├─ keyboard       │
             │   ├─ touch          │
             │   ├─ siri           │
             │   ├─ gameControllers│
             │   ├─ capabilities   │
             │   └─ mediaCommands  │
             └──────────┬──────────┘
                        │
                   ┌────┴────┐
                   │ Relayer │  (priority routing)
                   └────┬────┘
                        │
              ┌───────┼───────┐
              │       │       │
             MRP   AirPlay Companion
           (high)          (low)
```

**Relayer priority order**: by default MRP > AirPlay > Companion; connected
facades use the `ConnectOptions.protocols` order supplied to `ATVClient.connect`,
except power, which prefers Companion as pyatv does.
Connection setup is driven by `ConnectOptions`: by default it returns after
the first usable protocol connects, trying direct MRP first,
AirPlay-tunneled MRP next, then Companion. `ConnectStrategy.allAllowed`
continues attaching lower-priority protocols and returns metadata for every
attempt. Companion-only discoveries with reusable HAP credentials can still
attempt AirPlay-tunneled MRP on the default AirPlay port. If a non-primary
protocol later closes or fails optional setup, the
facade unregisters that protocol without emitting a terminal device-close
event. A primary or last-active protocol close still emits `connectionLost`.

### Protocols

| Protocol | Purpose | Status |
|----------|---------|--------|
| **MRP** | Media Remote Protocol: direct protobuf TCP connection with timeout-bounded setup/runtime requests, pair-setup/pair-verify, remote control, metadata, push updates, power, audio, output-device mutation, keyboard focus and text entry, Siri button and voice input, virtual game controllers | Implemented; game controllers unverified on a device, Siri voice input not heard on tvOS 27 |
| **Companion** | Modern control, apps, keyboard text input/focus, best-effort touch, Siri button and voice input, NoOp keepalive, timeout-bounded setup/runtime requests, full pair-setup (SRP-6a), and pair-verify | Implemented, except output-device mutation |
| **AirPlay** | AirPlay 2 HAP pairing and MRP remote-control tunnel, including timeout-bounded HTTP/RTSP setup and MRP output-device mutation; `playURL` for URLs and local files (AirPlay 2 play queue, as tvOS 18+ requires) | Tunnel and play URL implemented |
| **RAOP** | Audio streaming over RTSP/RTP: PCM or uncompressed ALAC, AirPlay 1 or AirPlay 2 encrypted audio, timing/control UDP, metadata, artwork, progress and volume | Streaming and volume implemented; no remote control or push updates |

## Project Structure

```
Sources/SwiftATV/
├── ATVClient.swift              # Public API: scan(), scanWithDiagnostics(), watch(), wake(), ConnectOptions/Result, pair()
├── Constants.swift              # Enums (ATVProtocol, Capability, MediaRemoteCommand, etc.)
├── Errors.swift                 # ATVError, TimeoutContext, ConnectionAttemptError + wrap() factory
├── Interfaces.swift             # Swift protocols (all throws(ATVError))
├── InputInterfaces.swift        # Siri, voice-input and game-controller protocols and value types
├── Configuration.swift          # AppleTVConfiguration, ServiceInfo, connectability helpers
├── Settings.swift               # Local client identity, settings vault, pairing apply helper, per-protocol settings
├── DeviceInfo.swift             # Device model/OS lookup tables
├── DiscoveryIdentifiers.swift   # Bonjour TXT identifier lookup priority
├── SwiftATV.docc/               # DocC catalog
├── Support/
│   ├── BinaryPlistArchive.swift # Binary plist writer with native UID support
│   ├── OPACK.swift             # OPACK binary serialization codec
│   ├── TLV8.swift              # TLV8 encoding for HAP auth
│   ├── ChaCha20Cipher.swift    # ChaCha20-Poly1305 encryption
│   ├── HAPSession.swift        # AirPlay 2 HAP transport encryption
│   └── LocalFileServer.swift   # Temporary HTTP server for playURL of local files
├── Core/
│   ├── Relayer.swift           # Priority-based protocol routing, using facade protocol order
│   ├── Facade.swift            # FacadeAppleTV unified implementation
│   ├── InputRelaying.swift     # Keyboard and Siri relaying across protocols
│   ├── DeviceStream.swift      # StreamController and RAOP volume behind the facade
│   ├── MessageDispatcher.swift # Generic actor-based pub-sub
│   ├── Scanner.swift           # Bonjour/mDNS discovery, TXT resolution, sleep-proxy discovery
│   ├── PresenceWatcher.swift   # Continuous browse, debounced presence events
│   └── Wake.swift              # Deep-sleep wake: mDNS queries, TCP knocks, Wake-on-LAN
├── Auth/
│   ├── HAPCredentials.swift    # Credential storage/serialization
│   ├── SRPAuth.swift           # Ed25519/X25519 + HKDF primitives
│   ├── SRP.swift               # SRP-6a client (pyatv/srptools compatible)
│   └── HAPPairing.swift        # HAPPairSetupHandler + HAPPairVerifyHandler
└── Protocols/
    ├── AirPlay/                # AirPlay 2 HAP pairing + MRP tunnel transport
    │   ├── AirPlayHTTP.swift
    │   ├── AirPlayTCPConnection.swift
    │   ├── AirPlayChannels.swift
    │   ├── AirPlayMRPTunnelTransport.swift
    │   ├── AirPlayPairing.swift
    │   ├── AirPlayPlayer.swift   # AirPlay 2 play queue, or AirPlay 1 /play and /playback-info polling
    │   ├── AirPlayStreamAuth.swift # HAP/transient verify for streaming
    │   └── AirPlaySupport.swift
    ├── Companion/              # Full Companion protocol implementation
    │   ├── CompanionConnection.swift
    │   ├── CompanionProtocol.swift
    │   ├── CompanionTextInputSession.swift # RTI text-input archive codec
    │   ├── CompanionPairing.swift     # OPACK-wrapped PS_Start/PS_Next flow
    │   ├── CompanionInterfaces.swift
    │   ├── CompanionSiri.swift        # Siri button over _hidC
    │   └── CompanionService.swift
    ├── RAOP/                   # RAOP audio streaming
    │   ├── RTSPSession.swift     # RTSP/HTTP requests and digest auth
    │   ├── RAOPStreamClient.swift # Setup, pacing loop, metadata, volume
    │   ├── RAOPStreamProtocols.swift # AirPlay 1/2 stream setup and packet sealing
    │   ├── RAOPUDP.swift         # Timing server and control client
    │   ├── RAOPPackets.swift     # RTP, sync, timing and retransmit packets
    │   ├── RAOPAudioEncoding.swift # PCM/ALAC framing and ANNOUNCE SDP
    │   ├── RAOPAudioSource.swift # PCM stream, WAV and AVFoundation sources
    │   └── RAOPParsers.swift     # TXT parsing, volume, DMAP metadata
    └── MRP/
        ├── Protobuf/           # pyatv MRP .proto definitions, excluded from compilation
        ├── Generated/          # checked-in SwiftProtobuf output
        ├── MRPProtocol.swift    # Transport abstraction, TCP framing, protobuf dispatch
        ├── MRPMessages.swift    # Outbound MRP message builders, including output context changes
        ├── MRPPlayerState.swift # Now-playing state actor
        ├── MRPInterfaces.swift  # Remote, metadata, push, power, audio, capabilities, media commands
        ├── MRPInput.swift       # Keyboard, Siri/voice input, game controllers
        ├── MRPPairing.swift     # MRP HAP pair-setup flow
        └── MRPService.swift     # MRP lifecycle and facade registration

Sources/SwiftATVCLI/             # swift-atv commands, built on the public API only
├── SwiftATVCommand.swift        # Root command and the list of command groups
├── GlobalOptions.swift          # Device selection, connect options, DeviceCommand
├── SettingsStore.swift          # File (0600) and macOS Keychain settings vaults
├── Output.swift                 # Ordered JSON values and the atvscript-style reporter
├── Formatting.swift             # JSON/text renderings of SwiftATV values
├── CLIError.swift               # Tool errors and atvscript error codes
└── Commands/                    # One file per command group

Sources/SwiftATVTool/            # swift-atv executable entry point
```

To add a command group, add a file under `Sources/SwiftATVCLI/Commands/`
declaring a `CommandGroup` and append it to `SwiftATVCommand.groups`.
Commands that need a connected device conform to `DeviceCommand`, which
handles scanning, stored credentials, connecting, closing, and error reporting.

## Testing

```bash
swift test
```

The test suite covers pyatv ports and SwiftATV-specific integration logic across
XCTest and Swift Testing:

**Ported from pyatv** (XCTest) — all enum raw values, OPACK encode/decode for
every type, TLV8 chunk splitting/reassembly, ChaCha20-Poly1305 (12-byte and
8-byte nonce), configuration/service merging, `Playing` state equality,
device model lookups, settings Codable round-trips, relayer priority and
takeover, Companion capability availability, HAP credential serialization,
MRP varint framing, MRP protobuf message construction, MRP player-state
metadata and active metadata refresh, MRP volume/command-result handling,
MRP output-device mutation/state updates, MRP optional setup diagnostics and capability gating,
Bonjour pairing flag parsing, Companion Bonjour identifiers, live TXT
resolution, scan diagnostics, port-0 deep-sleep detection, identity
merging, deterministic first-usable connect, all-allowed multi-protocol
connect, connect-result metadata, aggregate connection errors, credential
selection including AirPlay tunnel ordering, facade routing from custom
protocol order, pairing-result settings persistence, settings-vault alias
merging, preflight connectability helpers, structured timeout and cancellation
context, direct protocol setup timeouts, runtime request timeout plumbing,
pyatv-compatible HAP credential parsing,
unsupported metadata errors, Companion touch-start timeout resilience, facade
device events including secondary-protocol close isolation, timeout conversion,
strict TLV8 auth decoding,
OPACK object-reference/malformed-data handling, consumer-style module-qualified
imports, pairing code direction, and `MessageDispatcher` actor behavior.

**SwiftATV additions** (Swift Testing) — SRP-6a client verified against a
canned pyatv vector (rejects `B == 0`, rejects `u == 0`, verifies server M2,
and matches A/M1/K byte-for-byte), HAP pair-setup state machine (M1 encoding,
M3 output against canned M2, error-TLV surfacing, state ordering),
`Playing.description` edge cases, Companion auth envelopes, Companion encrypted
frame AAD, Companion connection race handling, Companion RTI text-input
binary-plist encoding/decoding, AirPlay feature/pairing parsing, HAP transport
encryption, AirPlay DataStream MRP frame extraction, cancellation-aware
request waiter cleanup, presence-watcher event diffing, disappearance
debounce and re-resolve on TXT change with injected browse results, mDNS wake
query bytes checked against pyatv, Wake-on-LAN magic packets, wake retry,
address-following, timeout and cancellation with a fake transport, and input
methods (MRP keyboard, Siri voice-input and game-controller message
construction, capability gating, Companion Siri, and keyboard/Siri relaying), and streaming: RAOP TXT parsing, RTP/sync/timing/
retransmit packets, NTP conversion, PCM and ALAC framing, ANNOUNCE SDP, DMAP
metadata, RTSP requests and digest auth, AirPlay 2 audio packet encryption,
`/play` bodies and status handling, `/playback-info` parsing, play-queue
commands and playback-state events, WAV parsing, and
the local file server with byte ranges.

**`swift-atv` tool** (Swift Testing, `SwiftATVCLITests`) — argument parsing
for every command group, option validation, connect order and credential
overrides, remote-button dispatch, `atvscript`-style JSON rendering and error
codes, push-update lines, device selection, and the 0600 settings file.

CI runs the full suite on `macos-26` (Swift 6.3) and `swift:6.3-jammy`
on `ubuntu-24.04`, plus a Swift 6.3 `swift format lint --strict` job on
macOS.

## Credits

This project is a Swift port of [pyatv](https://github.com/postlund/pyatv) by [Pierre Ståhl](https://github.com/postlund). The original Python library's architecture, protocol implementations, and test cases served as the reference for this port.

## License

MIT License. See [LICENSE](LICENSE) for details.
