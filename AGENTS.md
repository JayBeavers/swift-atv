# AGENTS.md

## Project Overview

SwiftATV is a Swift port of [pyatv](https://github.com/postlund/pyatv), a Python library for controlling Apple TV and AirPlay devices. It uses a multi-protocol facade architecture to provide a unified interface across direct MRP, AirPlay-tunneled MRP, and Companion.

## Build & Test

```bash
swift build          # Build the library and the swift-atv tool
swift run swift-atv --help   # Command-line tool (scan/pair/connect reach the LAN)
swift test           # Run all tests (XCTest + Swift Testing)
swift package clean  # Clean build artifacts

# Lint (CI runs the same command with --strict)
swift format lint --recursive Sources Tests
```

No special setup or environment variables needed. Requires Swift 6.3+ and macOS 13+/iOS 16+.

The package uses `swift-tools-version: 6.3` with Swift 6 language mode (`swiftLanguageModes: [.v6]`) and strict concurrency enabled. All public protocol methods in `Interfaces.swift` are typed-throws (`async throws(ATVError)`); NIO, CryptoKit, and SwiftProtobuf errors are wrapped into `ATVError` at the Companion / MRP / ChaCha20Cipher / HAPPairing boundaries. Classes that manage mutable internal state use `@unchecked Sendable` with encapsulated synchronization. The `MessageDispatcher`, `CompanionProtocolHandler`, `MRPProtocolHandler`, `CompanionPower`/`Audio`/`Keyboard`, and `MRPPlayerState` use Swift actors for safe concurrency.

## Architecture

### Key Design Patterns

- **Facade**: `FacadeAppleTV` in `Core/Facade.swift` unifies all protocols behind `AppleTVDevice` and surfaces connection lifecycle events
- **Per-protocol lifecycle**: The facade tracks active and primary protocols separately. Secondary protocol setup/close failures unregister only that protocol; primary or last-active closes emit terminal device events.
- **Relayer**: `Core/Relayer.swift` routes method calls to the highest-priority protocol. Default priority is MRP > AirPlay > Companion, and connected facades use the caller's `ConnectOptions.protocols` order; power puts Companion first, as pyatv's `FacadePower` does, since tunneled MRP reports On while the TV sleeps.
- **Connect setup priority**: `ATVClient.connect` takes `ConnectOptions`, attempts implemented control protocols deterministically by option order (default direct MRP > AirPlay-tunneled MRP > Companion), can derive an AirPlay tunnel attempt on port 7000 from a Companion-only discovery when reusable HAP credentials exist, returns `ConnectResult` with primary/active protocols and enriched attempts, and aggregates enriched per-protocol errors if none connect. Single-protocol options stay strict; `ConnectStrategy.allAllowed` attaches every usable allowed protocol.
- **Setup and runtime timeouts**: `ConnectOptions.requestTimeout` applies to direct MRP and Companion TCP connects and setup request/response exchanges, plus AirPlay HTTP/RTSP setup. `ConnectOptions.runtimeRequestTimeout` applies to post-connect MRP and Companion request/response exchanges.
- **Pairing/settings persistence**: `PairingHandler.finish()` returns `PairingResult`; `ATVSettings.apply(_:)` copies the paired service identifier and credentials into the correct protocol bucket. `ATVSettingsVault` stores settings under any known device identifier and merges alias records without owning the app's storage backend.
- **Preflight policy helpers**: `AppleTVConfiguration.connectability(settings:)`, `connectableProtocols(settings:protocols:)`, `preferredPairingService(...)`, and `ServiceInfo.effectivePairingStatus(settings:)` expose local pairing/connectability policy for apps before opening network sessions. Connectable protocol results follow the supplied protocol order, and AirPlay `.notNeeded` still reports missing credentials when the MRP tunnel cannot connect without reusable HAP credentials.
- **Request waiters**: Direct MRP and AirPlay-tunneled MRP match waiters by request identifier alone, as pyatv does; identifierless crypto-pairing replies match by type. Messages no waiter claims go to the delegate in arrival order. Encryption and the socket write are serialized per connection so frames go out in nonce order. Direct MRP, AirPlay-tunneled MRP, AirPlay TCP, Companion request, and scanner waiters remove owned continuations on task cancellation.
- **State-backed capabilities**: Companion and MRP capability providers report unavailable until setup, protocol events, or successful requests prove optional/stateful surfaces are usable. MRP output-device list and mutation capabilities become available after route state arrives from direct MRP or AirPlay-tunneled MRP. Companion and MRP optional setup failures are exposed with capability diagnostics when a public capability is affected. Relayed state prefers `.available` over `.unavailable` across protocols.
- **Input methods**: `AppleTVDevice.siri` relays Siri button presses to MRP HID (consumer 0x0C/0xCF, verified on tvOS 27) first and Companion `_hidC` last, since tvOS 27 acknowledges Companion's Siri command but ignores it; voice input tries Companion first, as the iPhone remote does: `_siriStart`, `_siA` events of five 20 ms Opus packets (16 kHz mono) no faster than real time, `_siriStop`, and an empty reply to the device's `_siriEndpoint` request; verified on tvOS 27.2.1 against ratv. MRP voice input (register voice device, hold Siri, `SetRecordingState`, `SendVoiceInput`) is the fallback for non-Opus formats; tvOS 27 shows Siri for it but recognizes nothing. OPACK sized integers are signed on Apple's side, so `OPACK.encode` uses 0x30 only up to 127 (and likewise per width); one byte for 128-255 corrupted the `_siA` packet table. `AppleTVDevice.gameControllers` uses MRP game-controller messages SwiftATV defines itself (absent from pyatv). `AppleTVDevice.keyboard` relays across Companion and MRP, preferring the protocol reporting a focused field. The `AudioFormatSettings` plist encoding, recording-state direction, and game-controller field layouts are guesses marked in code.
- **Media commands**: `MediaCommandController` exposes broad MediaRemote command discovery and sending. Direct MRP maps `SupportedCommands` into `MediaCommandInfo`; commands requiring unmodeled queue/session/language payloads stay unsupported.
- **Presence watching**: `ATVClient.watch` (`Core/PresenceWatcher.swift`) keeps one `NWBrowser` per service type running. `PresenceWatcher` resolves each endpoint once (again on TXT change, superseding the older resolve), and `PresenceTracker` merges the live services with `ATVScanner.mergedDevices` and diffs snapshots into `appeared`/`updated`/`disappeared`. A removed endpoint still counts until `disappearanceDelay` passes, so flapping removals are silent. Scan keeps its own fixed-window browse; both share the resolver and merge.
- **Wake**: `ATVClient.wake` (`Core/Wake.swift`) runs `DeviceWaker` rounds about every 2 s: unicast and multicast mDNS ANY queries with the QU bit for the device's service instances plus `_sleep-proxy._udp` (byte-identical to pyatv's `create_service_queries`), a Wake-on-LAN magic packet (broadcast and directed, port 9) when `deviceInfo.macAddress` is known, then TCP knocks on the advertised ports plus pyatv's knock ports. A knock that connects means awake; a SYN to a proxied port is what makes the Sleep Proxy wake the device. A presence watcher follows the device to a new address. `WakeTransport` is injected so tests send nothing.
- **Diagnostic discovery**: `ATVClient.scanWithDiagnostics` preserves discovered devices while exposing non-fatal Bonjour browser/resolver failures and empty TXT records. A device is `deepSleep` when every protocol service reports port 0, as in pyatv. `_sleep-proxy._udp` instances only name a device: their `TT-SS-PP-FF.F` prefix is proxy metrics shared by every Apple TV of a kind, never an identifier, and an awake Apple TV advertises one as a proxy server. Configurations with no protocol service are dropped. Companion TXT contributes only the `rpMd` model; the OS is inferred from the model when no TXT names it.
- **Structured timeouts**: `ATVError.operationTimeout` carries `TimeoutContext` with protocol, operation, request identifier, and duration.
- **Actor-based concurrency**: `MessageDispatcher` uses Swift actors for thread-safe pub-sub messaging
- **Async/await throughout**: All I/O and protocol communication is async

### Module Layout

- `Sources/SwiftATV/` -- Library source
  - `ATVClient.swift` -- Public facade API: `scan`, `scanWithDiagnostics`, `watch`, `wake`, `ConnectOptions`/`ConnectResult`, and `pair`
  - `Constants.swift` -- All enums (`ATVProtocol`, `Capability`, `MediaRemoteCommand`, `DeviceState`, etc.)
  - `Interfaces.swift` -- Swift protocol definitions (`RemoteControl`, `CapabilityProvider`, `MediaCommandController`, `AppleTVDevice`, etc.)
  - `InputInterfaces.swift` -- `SiriController`, `VoiceInputSession`, `GameControllerInput`, `VirtualGameController` and their value types
  - `Configuration.swift` -- `AppleTVConfiguration`, `ServiceInfo`, pairing status, and connectability helpers
  - `DiscoveryIdentifiers.swift` -- Device-scoped Bonjour TXT identifier lookup priority (group-scoped `gid`/`hg` excluded)
  - `Errors.swift` -- `ATVError`, `TimeoutContext`, and `ConnectionAttemptError` (all public API is `throws(ATVError)`)
  - `Settings.swift` -- `ATVSettings`, `ATVSettingsVault`, local `ClientIdentitySettings`, pairing-result apply helper, and protocol-specific credential settings
  - `Support/` -- Binary codecs: OPACK, TLV8, BinaryPlistArchive, ChaCha20-Poly1305, AirPlay HAP session encryption
  - `Core/` -- Relayer, Facade, InputRelaying (keyboard/Siri cross-protocol relaying), Scanner (NWBrowser plus NetService TXT resolution, filtered/unfiltered sleep-proxy discovery, identifier-first merge with any-shared-address fallback across all resolved addresses, one resolve per endpoint, PresenceWatcher continuous browse with debounced presence events, Wake deep-sleep wake, and diagnostics including resolves cut off by the scan deadline), MessageDispatcher
  - `Auth/`
    - `HAPCredentials.swift` -- Long-term key storage/serialization
    - `SRPAuth.swift` -- Ed25519/X25519/HKDF primitives
    - `SRP.swift` -- SRP-6a client matching pyatv's srptools conventions
    - `HAPPairing.swift` -- Stepwise `HAPPairSetupHandler` + `HAPPairVerifyHandler`
  - `Protocols/AirPlay/` -- AirPlay 2 support (HAP pair-setup, pair-verify over `/pair-verify`, encrypted control/event/data channels, RTSP SETUP/RECORD, DataStream MRP tunnel, feedback keepalive)
  - `Protocols/RAOP/` -- RAOP audio streaming (RTSP session with digest auth, ANNOUNCE/SETUP/RECORD, AirPlay 1 and AirPlay 2 stream setup with ChaCha20 audio, timing server, control client with retransmits, PCM and uncompressed ALAC framing, DMAP/artwork/progress metadata, volume). `Core/DeviceStream.swift` puts it and AirPlay `playURL` behind the facade's `StreamController`; `Support/LocalFileServer.swift` serves local files to `playURL`. Stream auth falls back to AirPlay then Companion HAP credentials before transient pairing, which tvOS with access control rejects
  - `Protocols/Companion/` -- Companion protocol (TCP framing, OPACK messages, HID commands, SRP pair-setup, pair-verify, apps, event-driven capability/state store, selected media commands, best-effort touch, Siri button and voice input, power, audio volume, RTI text entry, connection-lost propagation; output-device mutation is intentionally handled by MRP/AirPlay-tunneled MRP)
  - `Protocols/MRP/` -- MRP implementation (checked-in SwiftProtobuf-generated pyatv messages in `Generated/`, source `.proto` files in `Protobuf/`, transport abstraction, direct TCP framing, pair-setup/pair-verify, interfaces, broad media commands, active playback refresh, player-state actor, output-device state and mutation, keyboard focus/text entry, Siri button and voice input, virtual game controllers (SwiftATV-defined `GameController*` protobufs), optional setup diagnostics, connection-lost propagation)
  - `SwiftATV.docc/` -- DocC catalog (landing page + Getting Started)
- `Sources/SwiftATVCLI/` -- `swift-atv` command implementation (pyatv `atvremote`/`atvscript` counterpart), using only SwiftATV's public API
  - `SwiftATVCommand.swift` -- Root command; `groups` lists one `CommandGroup` per file in `Commands/`. Add a command group by adding a file there and appending it to `groups`.
  - `GlobalOptions.swift` -- Shared device-selection/credential/output options, `DeviceSelector`, and the `DeviceCommand` protocol (scan, load stored settings, connect, run, close, report errors)
  - `SettingsStore.swift` -- `ATVSettingsVault` persistence: `~/.swift-atv/settings.json` written 0600 via temp file + rename, or a macOS Keychain generic-password item (`--keychain`)
  - `Output.swift` / `Formatting.swift` -- Insertion-ordered `JSONValue`, the `atvscript`-style `Reporter` envelope (`result`, `datetime`, fields), and snake_case renderings of SwiftATV values
  - `Commands/` -- Discovery (scan/pair), Remote, Metadata, MediaCommand, Power, Audio, App (apps + accounts), Keyboard, Push, Device, Stream (play_url/stream_file), Presence (watch/wake), Input (siri/voice_input/gamepad)
- `Sources/SwiftATVTool/` -- `swift-atv` executable entry point (`@main extension SwiftATVCommand`)
- `Tests/SwiftATVTests/` -- Test suite (XCTest ported from pyatv + Swift Testing for new features)

### Protocol Implementation Status

| Protocol | Status | Notes |
|----------|--------|-------|
| Companion | Implemented | Timeout-bounded connection/setup, pair-setup (SRP-6a), pair-verify, NoOp keepalive, remote, apps, users, selected media commands, event-backed power/audio/media-control/keyboard state, best-effort touch with setup diagnostics, Siri button, connection-lost events, Bonjour identifiers/metadata. Output-device mutation is intentionally MRP/AirPlay-tunneled MRP only |
| MRP | Implemented | Timeout-bounded direct TCP/protobuf connection plus AirPlay 2 DataStream tunnel transport, pair-setup, pair-verify for direct MRP, remote, broad MediaRemote command query/send, actively refreshed metadata, push, power, audio, output-device state/mutation, keyboard focus/text entry, Siri button and voice input, virtual game controllers (voice input and game controllers unverified on a device), optional setup diagnostics, connection-lost events |
| AirPlay | Implemented | AirPlay 2 HAP pair-setup, pair-verify, encrypted control/event/data channels, timeout-bounded HTTP/RTSP setup, MRP tunneling including output-device mutation, and `playURL` over AirPlay 1 `/play` or the AirPlay 2 remote-control play queue (`insertPlayQueueItem`, state pushed on the event channel), which tvOS 18+ requires |
| RAOP | Streaming | `_raop._tcp` discovery, file and PCM audio streaming (PCM or uncompressed ALAC, AirPlay 1 or 2), metadata, volume. No remote control, metadata or push updates; not in the default connect order |

## Code Conventions

- Swift protocols map to Python ABCs (e.g., `RemoteControl`, `AppleTVDevice`)
- `ATVProtocol` avoids collision with Swift's `Protocol` keyword
- The public facade is `ATVClient`; do not add a public type named `SwiftATV`,
  because consumers use `SwiftATV` as the module qualifier.
- All public types conform to `Sendable`
- `ATVProtocol` only contains supported connection/pairing surfaces; do not add compatibility-only protocol cases without implementation
- `ATVSettings.clientIdentity` is the local controller/app identity sent to Apple TV protocols, including the stable Companion Rapport identifier used in `_systemInfo`. Do not copy the target Apple TV's identifiers into it; connect and pair validate against that mistake.
- `Codable` on all settings/config types for JSON persistence
- `AsyncStream` replaces Python callback-based listeners

## Dependencies

- `apple/swift-nio` -- `NIOCore` and `NIOPosix` for TCP protocol connections
- `CryptoKit` -- Ed25519, X25519, ChaCha20-Poly1305, HKDF on Apple platforms
- `apple/swift-crypto` -- Linux-only fallback for CryptoKit-compatible primitives
- `apple/swift-protobuf` -- Runtime serialization for checked-in MRP protobuf Swift sources. `SwiftProtobufPlugin` is not used by consumers.
- `attaswift/BigInt` -- 3072-bit modular exponentiation for SRP-6a pair-setup
- `apple/swift-argument-parser` -- `swift-atv` command-line parsing; linked by `SwiftATVCLI` only, never by the `SwiftATV` library product

## Docs stay in sync with the code (required)

Any change that touches public API, adds a feature, adds/removes a
dependency, or shifts build requirements **must** be reflected in all of the
following in the same change:

- `CHANGELOG.md` — add a bullet under the appropriate heading. New work goes
  under `## [Unreleased]` until the next release section is cut.
- `README.md` — update the Features list, Requirements, Installation
  snippet, Quick Start examples, Protocol status table, Project Structure
  tree, and Testing section as applicable.
- `Sources/SwiftATV/SwiftATV.docc/SwiftATV.md` — keep the overview blurb
  and the `## Topics` lists in sync with the public types that actually
  exist. Every public type should appear under one of the Topics headings.
- `Sources/SwiftATV/SwiftATV.docc/GettingStarted.md` — if the new work
  changes how a caller scans, pairs, or connects, update the walkthrough
  and the code snippets. Snippets must compile against the current API
  (e.g. `ATVSettings` is a struct, so examples use `var settings` and
  `settings.setCredentials(_:for:)`, not `let`).
- `AGENTS.md` (this file) — update the Module Layout, Protocol
  Implementation Status, Dependencies, and any architecture notes.
- The source-level DocC `///` comments on any type you changed.

Release version bumps should update `ATVClient.version` in
`Sources/SwiftATV/ATVClient.swift` and the changelog release heading/compare
links. README and DocC installation snippets intentionally avoid hard-coded
release numbers.

Treat this as a pre-commit checklist, not a polish pass. Docs that drift
from the code are worse than no docs — they silently mislead.

## Test Sources

Most tests are ported from pyatv's test suite (XCTest):
- `ConstantsTests` <- `tests/test_convert.py`
- `ConfigurationTests` <- `tests/test_conf.py` plus connectability ordering.
- `HAPCredentialsTests.swift` -- HAP credential serialization, pyatv legacy
  credential parsing, transient sentinel layout, and Codable coverage.
- `InterfaceTests` <- `tests/test_interface.py`
- `OPACKTests` <- `tests/support/test_opack.py` plus SwiftATV object-reference,
  strict-consumption, and integer-overflow regression coverage.
- `TLV8Tests` <- `tests/auth/test_hap_tlv8.py` plus strict auth-path
  malformed-input regression coverage.
- `ChaCha20Tests` <- `tests/support/test_chacha20.py` plus generic
  `nonceLength` validation coverage.
- `DeviceInfoTests` <- `tests/support/test_device_info.py` plus Companion TXT
  model-only parsing and model-based OS inference.
- `CompanionTests` <- `tests/protocols/companion/test_companion.py`
- `CompanionServiceTests.swift` -- Companion setup resilience when optional
  `_sessionStart` / `_touchStart` requests time out or `_sessionStart` is
  malformed after credentialed pair-verify and required setup succeeds, setup
  diagnostics, `TVRCSessionStart` before a bounded `FetchAttentionState`,
  session/touch/event teardown on close, plus Companion NoOp keepalive.
- `ScannerTests.swift` -- SwiftATV Bonjour TXT pairing requirement parsing,
  Companion identifier extraction, NetService TXT resolver path, scan timeout
  validation, diagnostics, port-0 deep sleep, sleep proxies that neither mark
  deep sleep nor merge devices, identifier-first scan-result merging, grouped-device separation,
  any-shared-address merging across address families, and
  once-per-endpoint resolve bookkeeping.
- `SwiftATVConnectTests.swift` -- connect-path validation for requested,
  malformed-credential, deterministic first-usable priority, service-credential,
  mandatory-credential, Companion credential requirements, all-allowed strategy,
  custom facade routing priority, Companion-derived AirPlay tunnel attempts,
  enriched connect-result metadata, aggregate failures, and client-identity
  collision checks.
- `FacadeEventTests.swift` -- facade connection-closed, connection-lost, and
  per-protocol primary/secondary close behavior plus unsupported metadata
  errors.
- `ErrorsTests.swift` -- structured `ATVError.operationTimeout` context.
- `SettingsTests.swift` -- settings Codable/accessors, settings-vault alias
  merging, and pairing-result persistence helpers.
- `TimingTests.swift` -- shared timeout-to-nanoseconds conversion guards and
  direct Companion/MRP connect-timeout validation.
- `MRPPlayerStateTests` <- `tests/protocols/mrp/test_player_state.py` plus
  SwiftATV MRP framing/message, volume, command-result, varint overflow,
  active metadata refresh, optional setup diagnostics, capability-state gating,
  output-device mutation/state ingestion, and pair-verify-final-response
  coverage.
- `ConsumerCompileTests.swift` -- consumer-style imports proving
  module-qualified types such as `SwiftATV.ATVProtocol`, typed capabilities,
  media command options, settings vaults, enriched connect attempts, scan
  diagnostics, presence events, and wake compile alongside `ATVClient` facade calls.

New work uses Swift Testing (`import Testing`, `@Test`, `@Suite`) — both
frameworks coexist in the same target. Current Swift Testing suites:
- `SRPTests.swift` -- SRP-6a primitives, canned vector generated by running
  pyatv's `srptools` dependency. Regenerate with the Python script in
  `CHANGELOG.md`'s commit history if the SRP math ever changes.
- `HAPPairSetupTests.swift` -- HAP pair-setup state machine (M1/M3/error
  TLV handling + ordering checks). Uses the internal `init(clientIdentifier:,
  srpPrivateKey:)` test seam for determinism.
- `PlayingDescriptionTests.swift` -- `Playing.description` edge cases.
- `CompanionAuthEnvelopeTests.swift` -- Companion pair-setup/pair-verify
  OPACK envelope shape and auth error surfacing.
- `CompanionConnectionTests.swift` -- Companion auth frame routing,
  encrypted-frame AAD, close/drain races, and pending-request drain behavior.
- `CompanionTextInputSessionTests.swift` -- Companion RTI text-input
  binary-plist encoding/decoding for `_tiStart` and `_tiC` payloads.
- `AirPlayTests.swift` -- Swift Testing coverage for AirPlay feature parsing,
  pairing requirement parsing, pairing handler creation, HAP session
  chunking/authentication, and DataStream protobuf payload parsing including the
  ambiguous leading-`0x08` length-prefixed case.
- `RequestWaiterTests.swift` -- Swift Testing coverage for MRP/AirPlay
  identifier waiter matching, ordered delegate delivery, heartbeat retry,
  Companion empty-frame rejection, and cancellation-aware waiter cleanup.
- `PresenceTests.swift` -- `PresenceTracker` event diffing, disappearance
  debounce, deep-sleep and address updates, identifier filtering; and
  `PresenceWatcher` resolve-once, re-resolve on TXT change, superseded-resolve
  and removal cancellation, and stop, driven by injected browse changes and a
  manual resolver.
- `WakeTests.swift` -- mDNS wake query encoding checked byte-for-byte against
  pyatv, query chunking, label limits, Wake-on-LAN magic packets and MAC
  parsing, knock ports; and `DeviceWaker` signal rounds, address following from
  presence events, timeout and cancellation against a fake transport.
- `InputMethodTests.swift` -- MRP keyboard, Siri voice-input and
  game-controller message construction and capability gating, Companion Siri
  `_hidC` payloads, Siri/game-controller capability identifiers, and
  keyboard/Siri relaying order.
- `StreamingTests.swift` -- RAOP parsers and FIFO (pyatv `test_parsers.py`,
  `test_fifo.py`), RTP/sync/timing/retransmit packets, NTP conversion, PCM/ALAC
  framing, ANNOUNCE SDP, DMAP, RTSP digest, AirPlay 2 audio encryption, `/play`
  bodies and retries, play-queue commands and queued playback state, WAV parsing, local file server, and stream facade wiring.
- `TestHelpers.swift` -- shared `Data(hex:)` / `.hex` helpers.

`Tests/SwiftATVCLITests/` (Swift Testing) covers the `swift-atv` tool without a
device:
- `ArgumentParsingTests.swift` -- every command group parses, kebab aliases,
  option validation, connect order, credential overrides, unique command names,
  streaming/presence/input options and gamepad button states, and remote-button dispatch against a recording `RemoteControl`.
- `OutputFormattingTests.swift` -- ordered JSON rendering and escaping, the
  `atvscript` envelope and error codes, `playing`/scan/capability shapes,
  push-update lines, and presence-event lines.
- `SettingsStoreTests.swift` -- 0600 file vault round-trip and permission
  tightening, corrupt-file errors, and device selection.
