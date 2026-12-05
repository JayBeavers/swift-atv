# Changelog

All notable changes to SwiftATV will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Pre-1.0: minor version bumps may contain breaking changes.

## [Unreleased]

### Added

- Siri voice input over Companion, as the iPhone remote sends it:
  `startVoiceInput(format: .opus16kHzMono)` holds Siri with `_siriStart`,
  sends 20 ms Opus packets five to an event no faster than real time, and
  releases with `_siriStop`. It is tried before MRP. The `voice_input` CLI
  command encodes its PCM to Opus on macOS and waits `--answer-wait` seconds
  (default 20) for Siri to answer. Verified on tvOS 27.2.1.
- `ATVClient.watch(identifiers:protocols:disappearanceDelay:)` returns an
  `AsyncStream<PresenceEvent>` that keeps Bonjour browsing running and reports
  `appeared`, `updated` (TXT, address, services or deep-sleep change) and
  `disappeared` per device, plus non-fatal `diagnostic` events. Devices merge
  by the same rules as `scan`. Each endpoint resolves once and again when its
  TXT record changes. A device is reported gone only after all its services
  stay gone for `disappearanceDelay` (default 10 s). Cancelling the iterating
  task stops browsing.

- `ATVClient.wake(_:timeout:)` wakes an Apple TV from deep sleep. Each round
  sends unicast and multicast mDNS queries for the device's services (the same
  bytes pyatv sends to sleeping devices), a Wake-on-LAN magic packet when the
  MAC address is known, and TCP connection attempts to its service ports, which
  make the Bonjour Sleep Proxy wake it. It returns the device's latest
  configuration once a connection succeeds, following it to a new address
  through the presence watcher, and throws `operationTimeout` otherwise.
- `AppleTVDevice.siri` (`SiriController`) presses or holds the Siri button
  over Companion `_hidC` or an MRP HID event, and `startVoiceInput(format:)`
  opens a `VoiceInputSession` over direct or AirPlay-tunneled MRP: it registers
  a voice-input device, holds the Siri button, sets the recording state, and
  streams caller-supplied linear PCM or packetized compressed audio until
  `finish()`. Device-sent recording-state changes arrive on
  `recordingStateStream`. The MRP Siri HID usage, the `AudioFormatSettings`
  plist encoding and the recording-state direction are unverified guesses.
- `AppleTVDevice.gameControllers` (`GameControllerInput`) registers a virtual
  micro or extended gamepad over MRP and sends `GameControllerState` button,
  axis and digitizer snapshots. pyatv has no bodies for these messages, so
  SwiftATV adds `GameControllerMessage`, `RegisterGameControllerMessage`,
  `RegisterGameControllerResponseMessage` and `UnregisterGameControllerMessage`
  protobuf definitions whose field layouts are guesses.
- Direct and AirPlay-tunneled MRP register a `KeyboardController`
  (`MRPKeyboard`): focus state follows `KeyboardMessage` updates and the
  `GetKeyboardSession` reply, and text set/append/clear send `TextInputMessage`.
  MRP field text arrives encrypted, so `textGet()` stays Companion-only.
- New `Capability.siri` (`button`, `voiceInput`) and
  `Capability.gameController` (`register`, `input`) cases. Voice input and game
  controllers report unavailable until a registration succeeds, and carry a
  diagnostic when it fails.
- `StreamController.playURL(_:position:)` plays an HTTP(S) URL on AirPlay video
  receivers, or a local file served over a temporary HTTP server, over AirPlay 1
  or AirPlay 2 with HAP or transient pair-verify, and waits until playback ends.
- RAOP audio streaming: `stream.streamFile(_:metadata:)` streams audio files
  (any AVFoundation-readable format on Apple platforms, matching-format WAV on
  Linux) and `stream.streamPCM(_:format:metadata:)` streams raw PCM chunks.
  Packets are PCM or uncompressed ALAC (`RAOPSettings.audioCodec`), over AirPlay 1
  or AirPlay 2 with ChaCha20-encrypted audio, with timing/control UDP servers,
  retransmits, text/artwork/progress metadata and volume.
- `ATVProtocol.raop`, `RAOPSettings`, `RAOPAudioCodec` and `PCMAudioFormat`.
  Scans browse `_raop._tcp` and merge RAOP services with AirPlay by MAC address.
  Connecting with `.raop` gives volume control over RAOP. `.raop` is not in the
  default protocol order.
- `Capability.stream(.playURL)` and `.stream(.streamFile)` report availability
  from discovered AirPlay features and the RAOP service.
- `swift-atv` command-line tool, modelled on pyatv's `atvremote` and
  `atvscript`: `scan` with diagnostics, interactive `pair`, chained `remote`
  buttons, playback setters, `playing`, `artwork_save`, media commands, power,
  volume and output devices, apps, accounts, keyboard text, `push_updates`,
  `device_info`, and `features`. `--json` prints one `atvscript`-style object
  per result. Credentials are kept in an `ATVSettingsVault` at
  `~/.swift-atv/settings.json` (mode 0600), or in the macOS Keychain with
  `--keychain`. Commands live one group per file in `Sources/SwiftATVCLI/Commands`.
- `swift-atv` streaming, presence and input commands: `play_url` (URL or local
  file, with `--position`), `stream_file` (audio file, or raw PCM from stdin
  with `-`, plus metadata), `watch` (presence events until ENTER), `wake`,
  `siri` (button action), `voice_input` (16 kHz mono PCM from a file or stdin),
  and `gamepad` (press buttons on a virtual micro or extended controller).
  `--protocol raop` is accepted.
- Dependency on `apple/swift-argument-parser` for the command-line tool only;
  the `SwiftATV` library product does not link it.

### Changed

- The `swift-atv` CLI connects with `ConnectStrategy.allAllowed`, as pyatv
  does, so each command finds the protocol it needs (for example `app_list`
  over Companion on a device whose primary protocol is AirPlay-tunneled MRP).
- `ATVScanDiagnosticKind.missingIdentifier` is removed: sleep proxies carry no
  device identifier, so nothing raises it.
- `AppleTVDevice.keyboard` relays across protocols: it reports focused when any
  protocol does, sends text through the protocol reporting a focused field
  first, and falls through on `.notSupported` or `.invalidState`.
- `AppleTVDevice` gains `siri` and `gameControllers` requirements; custom
  conformers must implement them.
- `StreamController.playURL(_:)` is now an extension over the required
  `playURL(_:position:)`, and `StreamController` gains `streamPCM`. Custom
  conformers must implement both.

### Fixed

- MRP playback commands (`play`, `pause`, `play_pause` and the rest of
  `SendCommand`) no longer name the active player. tvOS 27 never answered a
  command addressed to a player, so each timed out after 5 s.
- OPACK encodes negative integers as tag 0x33 with eight two's-complement
  bytes, as ratv does, and reads 0x33 values above `Int64.max` as negative.
  The 0x38-0x3B tags it used before are not OPACK and are no longer read.
- OPACK encodes integers from 128 to 255 with two bytes, and each larger
  width likewise only up to its signed maximum. tvOS reads the sized forms as
  signed, so a one-byte 183 arrived as -73.
- `siri` brings up Siri: button presses go to MRP first. tvOS 27 acknowledges
  Companion's `_hidC` Siri command but does nothing with it, so presses relayed
  to Companion first were lost.
- `play_url` plays video on tvOS 18 and later. AirPlay 2 receivers now get the
  URL through a remote-control stream (`insertPlayQueueItem`), with playback
  state pushed on the event channel. tvOS accepted the old `/play` but only
  showed a spinner, and answered `/playback-info` with 500 or 403. The start
  position is sent as a CMTime, which tvOS honours.
- Power state and power commands prefer Companion whatever the connect order,
  as pyatv's `FacadePower` does: AirPlay-tunneled MRP reported On while the
  Apple TV slept.
- `play_url` and `stream_file` use AirPlay or Companion HAP credentials when no
  RAOP credentials are stored, as the MRP tunnel does. tvOS rejected the
  transient pairing with 470 Connection Authorization Required.
- Scan no longer merges different Apple TVs through their sleep proxies. The
  `70-35-60-63.1` prefix of a `_sleep-proxy._udp` name is proxy metrics shared
  by every Apple TV of a kind, not a device identifier; an awake TV could take
  another's services, name, port and model.
- An awake Apple TV is no longer reported in deep sleep because it advertises a
  sleep proxy. As in pyatv, `deepSleep` now means every protocol service reports
  port 0.
- Scan drops configurations with no protocol service, such as a bare sleep
  proxy or `_device-info._tcp` record, and no longer reports empty TXT records
  for sleep proxies, whose TXT is always empty.
- Companion TXT `rpMac` (a flag) and `rpVr` (the Rapport version) are no longer
  read as the MAC address and OS version; only `rpMd` is used, as in pyatv.
  `DeviceInfo.operatingSystem` is inferred from the model when TXT names no OS,
  through the new `DeviceInfo.operatingSystem(for:)`.
- MRP no longer crashes when a device repeats a command in `SupportedCommands`.
  tvOS 27 sends several entries that decode as `unknown`; the last entry for a
  command now wins, as in pyatv.
- Scan no longer treats AirPlay `gid` or `hg` as device identifiers. Grouped
  devices share these values, so two Apple TVs could merge into one
  configuration and one would drop out of the results. They also no longer
  appear in `AppleTVConfiguration.allIdentifiers`, so a settings vault can't
  match one device's record to another.
- Scan keeps every address a Bonjour service resolves to, IPv4 first, and
  merges services that share any address, as pyatv does. A device whose
  services resolved to different address families (one IPv4, one IPv6
  link-local) no longer splits into two configurations.
- Scan resolves each Bonjour endpoint once per browse instead of starting a new
  resolve for every result on every browse change, and retries only after a
  failed resolve. When the scan ends with a resolve still running, it reports
  that endpoint as a `resolverFailed` diagnostic ("Scan ended before … resolved")
  instead of dropping it silently.
- Direct MRP and AirPlay-tunneled MRP match a reply to its request by
  identifier alone, as pyatv does; only identifierless crypto-pairing replies
  are matched by type. tvOS answers `GetKeyboardSession` with a
  `KeyboardMessage`, so every MRP connect waited out one request timeout.
- MRP messages reach the player state one at a time in arrival order, and a
  reply consumed by a request waiter is no longer processed a second time.
- The MRP heartbeat retries once before closing the connection, as pyatv does.
- Companion setup sends `TVRCSessionStart` after `_sessionStart`, which recent
  tvOS requires before it answers `FetchAttentionState`. The initial power
  fetch uses the setup request timeout and records a `power.state` setup
  diagnostic when it fails, so connect no longer stalls for the runtime timeout.
- Companion close unsubscribes events and sends `_sessionStop` and `_touchStop`.
- MRP, Companion and AirPlay serialize encryption and the socket write, so
  concurrent sends reach the wire in nonce order.
- Companion drops an empty frame other than NoOp once encryption is on, since
  an empty frame carries no authentication tag.
- `TLV8.decode`, `TLV8.decodeEntries` and AirPlay HAP encryption accept `Data`
  slices with a nonzero start index.
- `AirPlaySettings`, `CompanionSettings` and `MrpSettings` redact credentials and
  the AirPlay password from `description`, `debugDescription` and `dump`.
- Direct MRP and AirPlay-tunneled MRP now resolve a request waiter from a reply
  that carries the request identifier but no message type. tvOS answers the
  post-HID `GenericMessage` flush and the `ClientUpdatesConfig` subscription
  this way, so remote keys over the AirPlay tunnel timed out after the Apple TV
  had acted on them.

## [0.4.0] - 2026-04-15

### Added

- `ATVClient.connect` now takes `ConnectOptions` and returns `ConnectResult`
  with the connected device, primary protocol, active protocols, protocol
  setup attempts, and optional setup diagnostics. `ConnectStrategy.allAllowed`
  can attach every usable allowed protocol instead of returning after the
  first success.
- `PairingHandler.finish()` now returns `PairingResult`, and
  `ATVSettings.apply(_:)` / `applying(_:)` persist the paired service
  identifier and credentials into the correct protocol settings bucket.
- `AppleTVConfiguration.connectability(settings:)`,
  `connectableProtocols(settings:protocols:)`, `preferredPairingService(...)`,
  and `ServiceInfo.effectivePairingStatus(settings:)` expose SwiftATV's local
  pairing/connectability policy to consumers. Connectable protocol results are
  returned in the requested protocol order.
- Discovery now scans `_sleep-proxy._udp` during both filtered and unfiltered
  scans and marks
  matching configurations as `deepSleep` when a sleep-proxy record can be
  associated with a device identifier.
- `ClientIdentitySettings.rapportIdentifier` stores the stable local
  Rapport-style identifier sent as Companion `_systemInfo._i`.
- `ATVSettingsVault` provides a pure Codable value container for storing
  `ATVSettings` by any known Apple TV identifier, merging alias records, and
  saving `PairingResult` values without requiring every app to reimplement the
  same credential-vault policy.
- `ConnectCredentialSource` and enriched `ConnectAttempt` /
  `ConnectionAttemptError` metadata now expose the service identifier, derived
  AirPlay-tunnel flag, credential source, and preflight status/diagnostic for
  each connection attempt.
- `ConnectOptions.runtimeRequestTimeout` lets apps tune post-connect MRP and
  Companion command request timeouts separately from setup timeouts.
- `ATVError.operationCancelled` carries the same structured
  `TimeoutContext` shape as operation timeouts when a pending request waiter is
  cancelled by its caller.

### Changed

- `ATVError.operationTimeout` now carries a structured `TimeoutContext`
  containing protocol, operation, request identifier, and duration instead of
  forcing callers to parse operation names from strings.
- MRP output-device mutation now mirrors pyatv by sending both legacy and
  cluster-aware output-context fields, uses AirPlay-tunneled MRP the same as
  direct MRP, and derives output-device capability state from both
  output-device updates and device-info group state.
- Removed the flat `FeatureName` / `FeatureProvider` API in favor of typed
  `Capability` values exposed through `AppleTVDevice.capabilities`.
- Added `AppleTVDevice.mediaCommands` with `MediaRemoteCommand`,
  `MediaCommandInfo`, and `MediaCommandOptions`; MRP maps `SupportedCommands`
  into command availability, while commands needing unmodeled queue, session,
  or language payloads remain explicitly unsupported.
- Relayed capability and media-command state now prefers `.available` over
  higher-priority `.unavailable`, so a lower-priority protocol can expose a
  usable feature that a higher-priority protocol reports as temporarily
  unavailable.
- `ConnectOptions.protocols` now drives facade relayer priority for connected
  devices, not just setup attempt order. For example, requesting
  `[.companion, .mrp]` makes Companion the primary route when both protocols
  are attached.
- Runtime MRP command exchanges and Companion requests now use
  `ConnectOptions.runtimeRequestTimeout` instead of hard-coded transport
  defaults.

### Fixed

- `AppleTVDevice.deviceEvents` now creates its stream atomically and replays a
  pending terminal event to late subscribers instead of risking a stranded
  continuation under concurrent access.
- MRP push updates now follow pyatv-style start/stop semantics: streams do not
  subscribe before `start()`, `start()` publishes the current state, `stop()`
  stops forwarding updates, and cancelled initial delays leave the updater
  inactive.
- MRP heartbeat and AirPlay feedback-task cancellation no longer masquerade as
  transport failure on clean shutdown.
- Companion and MRP state waits now surface caller cancellation as
  `ATVError.operationCancelled` instead of spinning until their state timeout.
- Connection preflight now requires reusable HAP credentials for direct MRP,
  Companion, and Apple TV AirPlay MRP tunnels, so null, transient, or legacy
  credential strings no longer appear connectable.
- HAP pair-verify now rejects non-reusable credentials before starting the
  cryptographic exchange.
- HAP pair-verify no longer exposes derived encryption keys after a failed
  accessory proof.
- HAP pair-verify now lock-protects mutable state and clears stale derived
  keys when a new verify attempt starts.
- HAP pair-setup now lock-protects published credentials and clears stale
  pairing state when a new setup attempt starts.
- MRP and Companion HAP pairing now zero-pad short numeric PINs to four
  digits, matching AirPlay and pyatv.
- MRP and Companion pairing handlers now clear stale begin/paired state when
  a new pairing attempt starts.
- HAP credential classification now treats pyatv's `transient` sentinel as
  transient before reusable-HAP layout checks.
- Companion scanner pairing flags without a `0x` prefix are now parsed as
  hexadecimal, matching pyatv's `rpfl` handling.
- AirPlay TXT parsing now rejects bare feature strings, parses bare status
  flags as hexadecimal, and lets pairing-required flags take precedence over
  `act=2`, matching pyatv's pairing policy.
- HAP credential parsing now preserves empty colon-separated components,
  matching pyatv and allowing sentinel credentials to round-trip.
- AirPlay feature parsing now rejects malformed split masks with empty or
  oversized components, aligning those Bonjour TXT validation cases with pyatv.
- OPACK decoding now reads extended object-reference indexes with pyatv's
  1...4 byte widths, fixing valid Companion payloads that use C3/C4 references.
- Relayer takeover release closures no longer clear a newer overlapping
  takeover, keeping temporary protocol routing stable under nested callers.
- Device info TXT parsing now handles case-insensitive keys and Companion
  `rpMac`, improving scan metadata and client-identity collision checks.
- Device info OS-name lookup now tolerates case differences in Bonjour TXT
  values.
- MRP command option builders now omit non-finite public numeric inputs instead
  of serializing malformed control payloads.
- AirPlay HAP transport now accepts larger inbound encrypted blocks seen on
  Apple TV DataStream channels while still splitting outbound frames into
  1024-byte chunks.
- MRP requests now use the pyatv-compatible protobuf envelope: every outbound
  message carries `uniqueIdentifier` / `noError`, fire-and-forget messages no
  longer carry stray response identifiers, and direct MRP crypto-pairing uses
  identifierless request/response matching, retry/system pairing flags, and the
  pair-setup start state.
- Companion encryption now uses pyatv-compatible 12-byte nonce layout, so
  encrypted Companion sessions continue working after the first frame.
- OPACK now accepts and emits the canonical `0x07` representation for `-1`.
- Malformed AirPlay `Content-Length` values and Companion text-input UID
  indexes now throw protocol errors instead of risking parser traps.
- Non-finite MRP playback timestamps and durations are ignored instead of
  trapping while building now-playing metadata.
- Companion touch timestamps now use a monotonic clock, and swipe coordinates
  are clamped before integer conversion to avoid public-input traps.
- Malformed Companion session identifiers, huge MRP push initial delays, and
  invalid MRP message timestamp inputs now fail or clamp instead of trapping on
  integer conversion/overflow.
- Companion `_sessionStart` responses that omit `_sid` now degrade optional
  session/touch setup instead of failing basic Companion remote-control setup.
- Companion protocol events received before the event consumer attaches are
  now replayed instead of being dropped, preventing stale event-backed
  capabilities immediately after setup.
- AirPlay HTTP/RTSP setup now applies real TCP connect and response timeouts,
  preventing AirPlay services that accept TCP but never send a full response
  from hanging connection fallback.
- Direct MRP and Companion setup now apply `ConnectOptions.requestTimeout` to
  TCP connects and setup request/response exchanges, preventing a reachable
  host with a stalled protocol service from hanging connection fallback.
- AirPlay HTTP/RTSP response timeouts now cover the full response deadline
  instead of resetting after every partial socket read.
- `HAPCredentials.parse(_:)` now matches pyatv's two-component legacy
  credential format (`clientIdentifier:ltsk`), and
  `HAPCredentials.transient` now uses the pyatv-compatible sentinel layout.
- Companion request timeout tasks are cancelled when their request succeeds,
  matching the lower-level Companion and MRP waiter lifecycle and avoiding
  stale sleeper tasks.
- Companion-only metadata now throws `.notSupported("Metadata not available")`
  instead of returning an empty idle `Playing()` value.
- Companion setup now starts `_sessionStart` before best-effort `_touchStart`
  and treats a `_sessionStart` timeout as non-terminal, so basic Companion
  remote control can still connect when optional session setup stalls.
- Companion optional `_sessionStart` and `_touchStart` degradation is now
  surfaced in `ConnectResult.setupDiagnostics` and capability diagnostics for
  affected touch capabilities.
- MRP optional client-update setup now fails connection setup when the
  transport has already closed instead of registering a dead MRP/AirPlay
  connection with only capability diagnostics.
- Companion optional setup now propagates terminal connection loss instead of
  registering a dead Companion service with degraded capability state.
- Companion `_systemInfo` now sends a stable per-client Rapport identifier for
  `_i`, matching pyatv's tvOS 18.4+ connection fix.
- Duplicate sparse service records no longer erase discovered identifiers,
  TXT properties, credentials, or pairing requirements from existing services.
- Sparse `_device-info._tcp` records no longer erase model, OS, version, build,
  or MAC metadata already learned from protocol TXT records.
- MRP and Companion volume state now ignore non-finite protocol values and
  clamp malformed finite values before exposing them through the public audio
  APIs.
- Removing Companion as a secondary protocol now closes the removed Companion
  service instead of only unregistering it from facade relayers.
- MRP, AirPlay, and Companion pairing setup now close partially opened
  connections when handler creation or repeated AirPlay `begin()` calls fail.
- AirPlay MRP tunnel setup now closes partially opened control/event/data
  channels when setup fails before the tunnel is fully registered.
- Companion-only discoveries with reusable HAP credentials can now attempt the
  AirPlay MRP tunnel on the default AirPlay port, matching Apple TVs that only
  advertise `_companion-link._tcp` but still accept AirPlay control traffic.
- Companion connections now send periodic NoOp keepalive frames after setup.
- MRP HID event payloads now match pyatv's 60-byte layout for hardware-level
  key events such as mute.
- MRP playback queue requests now ask for content item assets so artwork can be
  returned with now-playing updates.
- MRP push streams now cancel their player-state bridge task when the consumer
  terminates the stream.
- Direct MRP and AirPlay-tunneled MRP response waiters now match on both
  request identifier and expected response type, preventing same-id wrong-type
  messages from resuming the wrong caller.
- Direct MRP, AirPlay-tunneled MRP, and Companion connections now close their
  underlying channel on fatal receive/decrypt errors and ignore delayed input
  after terminal close.
- Direct MRP, AirPlay-tunneled MRP, AirPlay TCP, Companion frame/request, and
  scanner waiters now remove their owned waiter and cancel timeout work when the
  caller task is cancelled.
- AirPlay `.notNeeded` pairing preflight now reflects MRP-tunnel credential
  requirements, so apps do not report "no pairing needed" while the tunnel is
  blocked by missing credentials.
- AirPlay DataStream MRP parsing now prefers a strict length-prefixed parse
  before falling back to bare protobuf payloads, covering the ambiguous
  leading-`0x08` length case.
- MRP now clears stale now-playing items when playback stops, merges partial
  content-item updates only into the matching item, and only advances elapsed
  position while the device is actually playing.
- MRP audio now tracks the reported volume-control target and capabilities,
  filters output-device volume updates by device identifier, and flushes
  hardware HID key events when required.
- Companion skip commands now send the pyatv-compatible `_skpS` payload with
  the 10-second default interval, and Companion audio volume-up/down
  capabilities now follow the observed volume-control state.

## [0.3.0] - 2026-04-14

### Added

- `ConnectionAttemptError` records every protocol attempted by auto-connect
  when no usable protocol connects.
- AirPlay 2 HAP pair-setup is now available via `ATVClient.pair(...,
  protocol: .airPlay, settings:)`, and AirPlay 2 MRP tunneling can carry MRP
  remote control, metadata, push, power, and audio over the AirPlay data
  stream. Default connection setup tries direct MRP first, then the AirPlay MRP
  tunnel when available, then Companion.
- Removed the unimplemented legacy/audio compatibility surface from public
  protocol enums, settings, scanner service mappings, connect validation,
  tests, and documentation.
- Companion `KeyboardController` now implements text get, clear, append, and
  set using the `_tiStart` / `_tiC` RTI text-input flow, including native UID
  binary-plist payloads for insert and atomic replace operations.

### Changed

- Installation snippets no longer hard-code the current release number, so
  release bumps only update `ATVClient.version` and changelog metadata.
- `FacadeAppleTV` now tracks protocol lifecycle per protocol. A failed or
  closed optional secondary protocol no longer tears down an already usable
  primary connection.
- Companion capability availability is now backed by observed Companion state.
  Media controls, volume, power, apps, accounts, keyboard focus, and touch are
  unavailable until setup, events, or successful requests prove them usable.
- Companion power and audio no longer mutate local state optimistically.
  Power waits for real status when requested, and volume up/down use HID volume
  buttons plus volume events instead of synthetic absolute volume changes.
- MRP capability availability is now more conservative for metadata, push, audio,
  output devices, and power state, and optional startup failures are exposed as
  capability diagnostics instead of being silently swallowed.
- Documentation now describes AirPlay support as the implemented AirPlay 2 MRP
  tunnel instead of as a broader AirPlay media surface.
- `ATVSettings.info` was replaced by `ATVSettings.clientIdentity`, which now
  has stable local controller defaults and is validated so callers do not send
  the Apple TV's own identifiers back as the controller identity.
- `ATVClient.connect` now returns after the first usable protocol connects
  instead of waiting for secondary protocol setup. If all automatic attempts
  fail, the final `connectionFailed` error includes every attempted protocol
  and its underlying error.
- Companion connections now fail fast with `noCredentials` when credentials
  are missing; Companion no longer attempts unauthenticated setup.

### Fixed

- Companion setup no longer fails the whole connection when `_touchStart`
  times out after pair-verify and `_systemInfo` succeed. Touch support is left
  unavailable, while remote control, apps, power, audio, and keyboard
  interfaces continue to register.

## [0.2.2] - 2026-04-13

### Added

- `ATVScanDiagnosticKind.emptyTXTRecord` reports Bonjour services that resolve
  without TXT metadata.

### Fixed

- Live Bonjour scans now resolve `.service` endpoints with `NetService` so TXT
  records are fetched with host and port data instead of relying on
  `NWBrowser.Result.metadata`. Companion services discovered in live scans now
  receive `rpMRtID` / `rpAD` / `rpHN` / `rpFl` / `rpMd` / `rpVr` TXT values,
  and `_device-info._tcp` resolution no longer opens TCP flows to port `0`.

## [0.2.1] - 2026-04-13

### Added

- `ATVClient.scanWithDiagnostics` / `ATVScanner.scanWithDiagnostics` return
  discovered devices together with non-fatal Bonjour browser and resolver
  diagnostics.

### Fixed

- Companion-only Bonjour discoveries now use `rpMRtID`, `rpAD`, `rpHN`, and
  `rpHI` TXT values as device/service identifiers, so
  `AppleTVConfiguration.mainIdentifier` is populated for `_companion-link._tcp`
  services. Companion `rpMd` and `rpVr` TXT metadata now populate device model
  and version information when no higher-priority metadata is present.

## [0.2.0] - 2026-04-13

### Added

- `PairingCodeDirection` and `PairingHandler.pairingCodeDirection`, with
  derived `deviceProvidesPin` and `clientPin` helpers, so pairing UI can
  distinguish device-displayed PIN flows from future client-displayed PIN
  flows without protocol-specific guesses.
- Consumer compile coverage proving `import SwiftATV` consumers can write
  module-qualified type references such as `SwiftATV.ATVProtocol` while using
  the renamed facade.

### Changed

- **Breaking:** Renamed the public facade enum from `SwiftATV` to `ATVClient`.
  This removes the type/module name collision that prevented consumers from
  qualifying public types as `SwiftATV.ATVProtocol`,
  `SwiftATV.AppleTVConfiguration`, and similar names. Facade calls are now
  `ATVClient.scan`, `ATVClient.connect`, and `ATVClient.pair`.
- Checked in the generated MRP protobuf Swift sources under
  `Sources/SwiftATV/Protocols/MRP/Generated/` and removed
  `SwiftProtobufPlugin` from the SwiftATV target. Xcode consumers no longer
  need `-skipPackagePluginValidation` for SwiftATV itself.
- Tightened package dependencies: Apple-platform builds use system
  `CryptoKit`; SwiftCrypto's `Crypto` product is now Linux-only,
  `_CryptoExtras` is removed, and the SwiftATV target depends only on the NIO
  products it imports (`NIOCore` and `NIOPosix`).
- Audited Xcode dependency-scan warnings from SwiftNIO. Remaining warnings come
  from SwiftNIO's own package graph in Xcode builds, not from SwiftATV linking
  redundant umbrella NIO products.

### Fixed

- Xcode app consumers no longer need a DerivedData symlink workaround for a
  missing `Crypto_..._PackageProduct.framework` executable. SwiftATV does not
  link SwiftCrypto's `Crypto` product on Apple platforms.

## [0.1.0] - 2026-04-13

Initial 0.1.0 release. SwiftATV remains pre-1.0, so API changes may still land
before 1.0.

### Changed

- `PairingHandler` now exposes protocol-agnostic `credentials` and
  `serializedCredentials`, so callers no longer have to downcast to
  `CompanionPairingHandler` or `MRPPairingHandler` before persisting HAP keys.
- `SwiftATV.connect` now uses deterministic setup order for implemented control
  protocols (MRP before Companion), falls back past failed unfiltered services,
  honors `ServiceInfo.credentials` when `ATVSettings` does not provide
  credentials, and fails mandatory-pairing services with `.noCredentials`
  before opening protocol sessions.
- Discovery now merges scan results by service identifiers before falling back
  to resolved address and exposes `AppleTVConfiguration.allIdentifiers` /
  `matchesIdentifier(_:)`; `scan(identifiers:)` matches any known service
  identifier.
- `MRPMetadata.playing()` now actively refreshes playback state with an MRP
  playback queue request before returning the current `Playing` value, and
  `FacadeAppleTV.deviceEvents` now reports protocol connection loss.
- `SwiftATV.pair` now validates service pairing state before opening a pairing
  connection and rejects disabled, unsupported, or not-needed services with
  typed errors.
- Raised the supported Swift toolchain baseline to Swift 6.3. CI now runs the
  package build and tests on `macos-26` and `swift:6.3-jammy`, and runs
  `swift format lint --strict` with Swift 6.3 so formatter behavior matches the
  supported toolchain.

### Fixed

- **Companion encrypted E_OPACK frames now authenticate the correct
  header.** The 3-byte frame length in the ChaCha20-Poly1305 AAD must
  be the on-wire ciphertext length (`plaintext + 16-byte tag`), not the
  plaintext length. The old ordering meant every encrypted request after
  pair-verify was authenticated against a different header than the one
  sent to the Apple TV.
- **Companion control messages now match pyatv's request/event split.**
  `_hidC` button presses and `_touchStop` are sent as request/response
  messages with XIDs, `_interest` subscriptions are sent as events, and
  all OPACK events now include an XID. Touch clicks now emit the select
  down/up requests plus the `_hidT` click event used by pyatv.
- **Companion discovery now parses the `rpfl` / `rpFl` pairing flags.**
  The scanner uses pyatv's Companion masks (`0x04` disabled,
  `0x4000` PIN pairing supported) instead of looking for a non-existent
  generic `flags` field.
- **MRP command failures are no longer swallowed.** Direct-MRP remote
  commands now inspect `SendCommandResultMessage.sendError`,
  `handlerReturnStatus`, and nested command-result errors, surfacing a
  `.protocolError` instead of returning success for rejected commands.
- **MRP HID holds now release the button.** Hold actions send a down
  event, wait one second, and then send the matching up event, matching
  pyatv's `_send_hid_key` behavior.
- **Audio volume uses percent at the public API boundary.** Companion
  and MRP now translate `0...100` API values to each protocol's native
  normalized `0...1` wire value, and MRP incoming volume updates are
  exposed as percentages.
- **Pair-verify is now actually functional.** Three bugs in
  `CompanionPairVerifyHandler.verify()` together meant it had never
  worked against a real Apple TV:
  1. It sent `.pvStart` and waited for another `.pvStart` frame, but the
     device replies to all auth `*_Start` frames on the corresponding
     `*_Next` channel. Now handled by
     `CompanionConnection.defaultResponseType(for:)`, which maps
     `.pvStart` → `.pvNext` / `.psStart` → `.psNext` as the default for
     `sendAndReceive`. Matches pyatv's `exchange_auth`.
  2. It sent raw TLV8 bytes on the wire instead of wrapping them in the
     Companion OPACK auth envelope `{_pd, _auTy: 4}` that pyatv's
     `CompanionPairVerifyProcedure` uses.
  3. It also wrongly kept `_auTy: 4` on the PV_Next frame even though
     pyatv drops the auth-type marker after PV_Start.
- **Race conditions in `sendAndReceive` / `sendRequest`.** Both now
  register their response waiter **before** performing the network
  send. Previously a fast device reply (one that landed between the
  send completing and the waiter being installed) could be silently
  dropped, causing spurious timeouts. Installation is synchronous under
  lock/actor isolation so the waiter is guaranteed to exist before any
  bytes hit the wire.
- **Facade routing now falls through only on explicit unsupported methods.**
  Remote-control calls try lower-priority protocol implementations when a
  higher-priority implementation throws `.notSupported`, so direct MRP no
  longer hides Companion-only commands such as channel, guide, and control
  center. Feature reporting now merges lower-priority providers for features
  the higher-priority provider marks unsupported, and public setup of
  unimplemented protocol services now fails fast instead of silently doing
  nothing.
- **Double-waiter guard on `CompanionConnection.waitForFrame`.**
  Attempts to register a second concurrent waiter for the same frame
  type now throw `.invalidState` instead of silently clobbering the
  first continuation.
- **Pair-setup `Name` TLV tag.** `HAPPairSetupHandler.m5(displayName:)`
  was emitting the display-name dictionary under `.flags` (0x13)
  instead of the correct `.name` (0x11). Added `.name` to `TLVTag` and
  fixed `m5` to use it. This only affected callers that passed a
  display name to be shown in the Apple TV's Settings > Users &
  Accounts entry.
- **Stale-timeout waiter theft.** A latent bug in the
  waiter-before-send fix that showed up on pair-setup's three-in-a-row
  `.psNext` waits: if the first call's timeout task had not yet woken
  up by the time the second call installed a new waiter for the same
  frame type, the stale timeout task would clobber the new waiter and
  resume it with `operationTimeout`. Fixed by wrapping each waiter in
  a reference-typed `PendingFrameWaiter` with a UUID identity:
  `handleReceivedData` now cancels the waiter's timeout task on
  delivery, and the timeout task itself performs an identity-checked
  removal so a stale task cannot resume a waiter it doesn't own.
  `Task.sleep` calls in the timeout body now use
  `do { try ... } catch { return }` instead of `try?` so cancellation
  actually stops the task. The same treatment is applied to both
  `sendAndReceive` and `waitForFrame`.
- **`CompanionConnection.close()` / connection-closed did not cancel
  pending frame waiters.** If the connection closed mid-handshake, the
  caller would hang on the waiter's continuation until its 5-second
  timeout fired, instead of unblocking immediately. Both the explicit
  `close()` path and the NIO-side `handleConnectionClosed` now drain
  `frameWaiters`, cancel their timeout tasks, and resume each
  continuation with `.connectionLost`.
- **`close()` resumed waiters *after* awaiting the channel close.**
  An earlier version of the close-cancels-waiters fix removed waiters
  from the dictionary synchronously but only resumed their continuations
  after `try? await ch?.close()`. If the NIO close future was slow or
  stalled, callers stayed suspended even though their dict entry was
  gone — and their now-orphaned timeout task would find nothing to
  resume on wake-up. Fixed by extracting a synchronous
  `drainAndResumeWaiters(error:)` helper that does dict removal and
  continuation resume in one uninterruptible step. `close()` calls it
  before any awaited I/O, guaranteeing waiters cannot be stranded
  behind a stuck channel close.
- **Install-after-close race could strand fresh waiters.** A
  `waitForFrame` / `sendAndReceive` call that started just before
  `close()` but hadn't yet reached its install step could install a
  waiter on a connection that had already drained — the waiter would
  then sit until its full timeout (60 seconds for pair-setup) instead
  of unblocking immediately. Fixed with a sticky `isClosed` flag set
  under the same lock as `drainAndResumeWaiters` and
  `handleConnectionClosed`. The install paths now check `isClosed`
  atomically and refuse to register, resuming the caller with
  `.connectionLost` instead. `connect()` is also blocked after close —
  closure is terminal; callers that need to reconnect should allocate
  a fresh `CompanionConnection`.
- **Peer-close left a dead channel installed.** `handleConnectionClosed`
  flipped `isClosed` and drained waiters but never cleared `channel`,
  so a fire-and-forget `send` (e.g. `CompanionProtocolHandler.sendEvent`)
  could still pass `channel != nil` and attempt a write against the
  dead pipe — surfacing a wrapped NIO error (`.internalError`) instead
  of the terminal `.connectionLost` that waiter-based callers see.
  Fixed by clearing `channel = nil` in `handleConnectionClosed` under
  the same lock, and gating `send()` on `isClosed` so it bails before
  touching any retained channel reference.
- **Pair-verify now validates the accessory identifier.** `HAPPairVerifyHandler`
  checks the signed device identifier against the stored ATV identifier when
  credentials include one, rejecting mismatched devices with
  `.authenticationFailed`.
- **OPACK decoding is now robust against real Companion payloads and
  malformed data.** The decoder now supports pyatv-style object
  references (`0xA0...0xC4`), rejects trailing bytes and missing endless
  container terminators, and handles `Int64.min` without trapping in
  negative integer encode/decode paths. Overlarge OPACK lengths and
  negative magnitudes now throw `.invalidData` instead of risking integer
  overflow.
- **HAP TLV8 auth paths now fail strictly on malformed payloads.** Public
  best-effort `TLV8.decode` remains source-compatible, but pair-setup and
  pair-verify now use strict TLV decoding so truncated auth data cannot be
  silently accepted as a partial dictionary.
- **MRP pair-verify now validates the final device response.** Direct MRP
  no longer enables encryption after the client proof if the Apple TV
  replies with a HAP error TLV. Malformed final TLVs now throw
  `.invalidData`; HAP error TLVs throw `.authenticationFailed`.
- **MRP varint and frame parsing no longer rely on overflowing integer
  arithmetic.** Invalid ten-byte varints with too many high bits now throw,
  and the frame assembler checks `payloadLength <= receiveBuffer.count -
  offset` instead of evaluating `offset + payloadLength`.
- **Public timeout inputs now throw instead of trapping.** Scanner,
  Companion request/wait APIs, and MRP waiters validate timeout values as
  finite, non-negative, and representable in nanoseconds before converting
  to `UInt64`.
- **`ChaCha20Cipher(nonceLength: 8)` no longer crashes.** The generic
  cipher now validates nonce length, supports the documented 8-byte
  counter form by constructing a 12-byte ChaCha20-Poly1305 nonce, and
  throws `.invalidData` for unsupported lengths instead of using `try!`.
- **`SwiftATV.connect` no longer returns an inert facade.** Requested
  protocols must have an enabled matching service, unsupported requested
  protocols throw `.notSupported`, and an unfiltered connection must set up
  at least one supported service before returning. Malformed stored HAP
  credentials now fail fast instead of being silently treated as missing.
- **Connection-owned NIO event loop groups are shut down on close.**
  Companion and MRP connections now track whether they created their own
  `MultiThreadedEventLoopGroup` and shut it down on explicit close or peer
  close, avoiding leaked NIO threads after failed pairing/connect attempts.

Supporting changes that landed with the fixes above:
- `CompanionConnection.defaultResponseType(for:)` — public static
  mapping that exposes the auth-frame asymmetry. Callers who need the
  old symmetric behavior can still pass an explicit `waitType:` override.
- Shared `wrapCompanionAuthEnvelope` / `unwrapCompanionAuthEnvelope`
  helpers at the top of `CompanionPairing.swift`, used by both
  `CompanionPairingHandler` and `CompanionPairVerifyHandler`. The
  auth-type entry is optional so PV_Next can omit `_auTy` while
  PS_Next keeps `_pwTy`.
- `CompanionConnection.handleReceivedData` is now `internal` (was
  `fileprivate`) so the new frame-injection tests can drive it without
  a real NIO channel.
- New regression tests:
  - `CompanionConnectionTests` — pins the frame-type mapping
    (`.psStart → .psNext`, etc.) and exercises the full round-trip via
    `waitForFrame` + injected synthetic frames.
  - `CompanionAuthEnvelopeTests` — pins the exact OPACK envelope bytes
    for PS_Start / PV_Start / PV_Next, and exercises error-TLV surfacing
    through `unwrapCompanionAuthEnvelope`.

### Added

- Device discovery via Bonjour/mDNS (`ATVScanner`, `SwiftATV.scan`).
- Multi-protocol facade (`FacadeAppleTV`) routing commands to the
  highest-priority implementation via `Relayer`.
- **Typed throws** on all public protocol requirements
  (`async throws(ATVError)`). NIO and CryptoKit errors are wrapped into
  `ATVError` at the Companion / ChaCha20Cipher / HAPPairing boundaries
  (~20 wrap sites). Consumers get exhaustive `catch` matching.
- **Full Companion protocol** implementation:
  - TCP frame connection with ChaCha20-Poly1305 encryption.
  - **HAP SRP-6a pair-setup** end-to-end. `SwiftATV.pair` drives the full
    6-step handshake; `CompanionPairingHandler` surfaces credentials via
    `handler.credentials` after `finish()`, and the caller is responsible
    for persisting them into `ATVSettings.protocols.companion.credentials`.
    The `CompanionPairingHandler.begin` / `.finish` methods wrap each
    inner TLV in the Companion OPACK envelope `{_pd: tlv8, _pwTy: 1}` and
    send over `PS_Start` / `PS_Next` with the asymmetric framing pyatv's
    `CompanionProtocol.exchange_auth` uses.
  - HAP pair-verify exchange and credential persistence.
  - Remote control, apps, user accounts, power, audio, keyboard, touch,
    features.
- `HAPPairSetupHandler` state machine (`Auth/HAPPairing.swift`) with the
  stepwise API `m1()` → `m3(fromResponse:pin:)` → `m5(fromResponse:)` →
  `finish(fromResponse:)`. Verifies the accessory's Ed25519 signature in M6
  (a divergence from pyatv, which has an explicit `TODO: verify signature`
  in `hap_srp.py::step4`).
- `SRPClient` (`Auth/SRP.swift`) implementing SRP-6a against the RFC 5054
  Appendix A 3072-bit group with SHA-512. Byte-level compatible with pyatv's
  `srptools` dependency — the padding conventions are subtly non-standard
  (`u` is computed on `PAD(A) || PAD(B)` but `M1` and `K` use minimal
  big-endian bytes). Verified against a canned pyatv-produced vector.
- HAP authentication primitives: TLV8 codec, Ed25519/X25519 + HKDF-SHA512,
  ChaCha20-Poly1305 with fixed-nonce entry points shared between the
  pair-setup and pair-verify handlers.
- OPACK binary serialization codec.
- Direct MRP implementation:
  - SwiftProtobuf generation from pyatv's MRP `.proto` files via
    `SwiftProtobufPlugin`.
  - Varint-framed TCP connection, protobuf extension dispatch, request/response
    waiters, HAP pair-verify, and ChaCha20-Poly1305 encryption using the
    8-byte nonce variant.
  - MRP HAP pair-setup through `MRPPairingHandler`, surfaced by
    `SwiftATV.pair(..., protocol: .mrp)`.
  - Remote control, metadata, push updates, power, audio/output-device
    controls, and feature availability registered into `FacadeAppleTV` with
    MRP priority over Companion.
  - `MRPPlayerState` actor for active client/player tracking, now-playing
    metadata, app/artwork IDs, shuffle/repeat state, and supported-command
    feature mapping.
- Swift 6 language mode with strict concurrency. `CompanionPower`,
  `CompanionAudio`, `CompanionKeyboard`, `MRPPlayerState`,
  `CompanionProtocolHandler`, and `MessageDispatcher` are actors;
  `CompanionConnection`, `FacadeAppleTV`, `ChaCha20Cipher`, and the HAP
  handlers use `@unchecked Sendable` with `NSLock`/`withLock` at NIO/crypto
  boundaries (documented inline).
- Linux CI coverage. `.github/workflows/ci.yml` runs `swift build` +
  `swift test` on `macos-26` and the `swift:6.3-jammy` container on
  `ubuntu-24.04`, plus a Swift 6.3 `swift format lint --strict` job.
- DocC catalog (`Sources/SwiftATV/SwiftATV.docc/`) with a landing page and
  Getting Started article.
- `.spi.yml` for Swift Package Index hosting.
- Test suite coverage for pyatv ports and SwiftATV-specific integration logic
  (codecs, crypto,
  configuration, relayer, settings, interfaces, device info, Companion
  feature availability, MRP framing/message/player-state behavior, scanner
  pairing flags and timeout validation, MRP volume/command-result and
  pair-verify-final-response behavior, connect-path validation, OPACK object
  references/malformed-data handling, TLV8 strict auth decoding, and timeout
  conversion behavior), plus Swift Testing coverage for SRP-6a, HAP pair-setup,
  `Playing.description`, Companion auth envelopes, and Companion connection
  race handling.

### Dependencies

- `apple/swift-nio` — TCP/UDP for protocol connections.
- `apple/swift-nio-ssl` — TLS support.
- `apple/swift-crypto` — Ed25519, X25519, ChaCha20-Poly1305, HKDF.
- `apple/swift-protobuf` — Generates and serializes direct-MRP protobuf
  messages from pyatv's `.proto` definitions.
- `attaswift/BigInt` — 3072-bit modular exponentiation for SRP-6a
  pair-setup. swift-crypto has no primitives for this.

### Known limitations

- Direct MRP and Companion are functional for control-oriented workflows.

[Unreleased]: https://github.com/jakejarvis/swift-atv/compare/0.4.0...HEAD
[0.4.0]: https://github.com/jakejarvis/swift-atv/compare/0.3.0...0.4.0
[0.3.0]: https://github.com/jakejarvis/swift-atv/compare/0.2.2...0.3.0
[0.2.2]: https://github.com/jakejarvis/swift-atv/compare/0.2.1...0.2.2
[0.2.1]: https://github.com/jakejarvis/swift-atv/compare/0.2.0...0.2.1
[0.2.0]: https://github.com/jakejarvis/swift-atv/compare/0.1.0...0.2.0
[0.1.0]: https://github.com/jakejarvis/swift-atv/releases/tag/0.1.0
