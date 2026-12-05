import Foundation

// MARK: - Message construction

extension MRPMessages {
    /// Siri button HID usage: consumer page "Voice Command" (0x0C/0xCF), verified on tvOS 27.
    static let siriUsagePage: UInt16 = 0x0C
    static let siriUsage: UInt16 = 0xCF

    /// Encode `format` as `AudioFormatSettings` plist data.
    ///
    /// Unverified guess: a binary plist of AVFoundation audio-settings keys.
    static func audioFormatSettings(_ format: VoiceInputFormat) throws(ATVError) -> Data {
        try validate(format)
        if let data = format.settingsPlistData {
            return data
        }
        var settings: [String: Any] = [
            "AVFormatIDKey": Int(format.formatID),
            "AVSampleRateKey": format.sampleRate,
            "AVNumberOfChannelsKey": format.channelCount,
        ]
        if format.isLinearPCM {
            settings["AVLinearPCMBitDepthKey"] = format.bitsPerChannel
            settings["AVLinearPCMIsFloatKey"] = false
            settings["AVLinearPCMIsBigEndianKey"] = false
            settings["AVLinearPCMIsNonInterleaved"] = false
        }
        do {
            return try PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0)
        } catch {
            throw ATVError.invalidData("Cannot encode voice input format: \(error)")
        }
    }

    static func validate(_ format: VoiceInputFormat) throws(ATVError) {
        guard format.sampleRate.isFinite, format.sampleRate > 0 else {
            throw ATVError.invalidData("Voice input sample rate must be positive")
        }
        guard format.channelCount > 0, format.framesPerPacket > 0 else {
            throw ATVError.invalidData("Voice input channel count and frames per packet must be positive")
        }
        if format.isLinearPCM, format.bitsPerChannel <= 0 || format.bitsPerChannel % 8 != 0 {
            throw ATVError.invalidData("Linear PCM voice input needs a whole-byte bit depth")
        }
    }

    static func registerVoiceInputDevice(settings: Data) -> ProtocolMessageMessage {
        var audioFormat = AudioFormatSettings()
        audioFormat.formatSettingsPlistData = settings
        var descriptor = VoiceInputDeviceDescriptor()
        descriptor.defaultFormat = audioFormat
        descriptor.supportedFormats = [audioFormat]
        var inner = RegisterVoiceInputDeviceMessage()
        inner.deviceDescriptor = descriptor

        var message = base(.registerVoiceInputDeviceMessage)
        message.registerVoiceInputDeviceMessage = inner
        return message
    }

    static func setRecordingState(_ recording: Bool) -> ProtocolMessageMessage {
        var inner = SetRecordingStateMessage()
        inner.state = recording ? .recording : .notRecording

        var message = base(.setRecordingStateMessage)
        message.setRecordingStateMessage = inner
        return message
    }

    /// Build a voice-input block and return it with the number of frames it carries.
    static func sendVoiceInput(
        _ audio: Data,
        format: VoiceInputFormat,
        settings: Data,
        packetDescriptions: [VoiceInputPacketDescription],
        sampleTime: Double
    ) throws(ATVError) -> (message: ProtocolMessageMessage, frames: Int) {
        var buffer = AudioBuffer()
        buffer.formatSettings.formatSettingsPlistData = settings
        buffer.contents = audio
        let frames: Int
        if format.isLinearPCM {
            let bytesPerFrame = format.bytesPerFrame
            guard audio.count % bytesPerFrame == 0 else {
                throw ATVError.invalidData("Linear PCM buffer is not a whole number of frames")
            }
            frames = audio.count / bytesPerFrame
            buffer.packetCount = Int64(frames)
            buffer.packetCapacity = Int64(frames)
            buffer.maximumPacketSize = Int64(bytesPerFrame)
        } else {
            frames = try compressedFrames(audio, format: format, packetDescriptions: packetDescriptions)
            buffer.packetCount = Int64(packetDescriptions.count)
            buffer.packetCapacity = Int64(packetDescriptions.count)
            buffer.maximumPacketSize = Int64(packetDescriptions.map(\.dataByteSize).max() ?? 0)
            buffer.packetDescriptions = packetDescriptions.map { description in
                var packet = AudioStreamPacketDescription()
                packet.startOffset = description.startOffset
                packet.variableFramesInPacket = description.variableFramesInPacket
                packet.dataByteSize = description.dataByteSize
                return packet
            }
        }

        var time = AudioTime()
        time.timestamp = sampleTime
        time.sampleRate = format.sampleRate
        var block = AudioDataBlock()
        block.buffer = buffer
        block.time = time
        var inner = SendVoiceInputMessage()
        inner.dataBlock = block

        var message = base(.sendVoiceInputMessage)
        message.sendVoiceInputMessage = inner
        return (message, frames)
    }

    private static func compressedFrames(
        _ audio: Data,
        format: VoiceInputFormat,
        packetDescriptions: [VoiceInputPacketDescription]
    ) throws(ATVError) -> Int {
        guard !packetDescriptions.isEmpty else {
            throw ATVError.invalidData("Compressed voice input needs packet descriptions")
        }
        var frames = 0
        for packet in packetDescriptions {
            let end = packet.startOffset + Int64(packet.dataByteSize)
            guard packet.startOffset >= 0, end <= Int64(audio.count) else {
                throw ATVError.invalidData("Voice input packet description exceeds the buffer")
            }
            frames += packet.variableFramesInPacket > 0 ? Int(packet.variableFramesInPacket) : format.framesPerPacket
        }
        return frames
    }

    static func textInput(_ text: String, action: ActionType.Enum, now: Date = Date()) -> ProtocolMessageMessage {
        var inner = TextInputMessage()
        inner.timestamp = now.timeIntervalSince1970
        inner.text = text
        inner.actionType = action

        var message = base(.textInputMessage)
        message.textInputMessage = inner
        return message
    }

    static func registerGameController(_ descriptor: GameControllerDescriptor) -> ProtocolMessageMessage {
        var properties = GameControllerProperties()
        properties.name = descriptor.name
        properties.vendorName = descriptor.vendorName
        properties.profile = descriptor.profile == .microGamepad ? .microGamepad : .extendedGamepad
        var inner = RegisterGameControllerMessage()
        inner.properties = properties

        var message = base(.registerGameControllerMessage)
        message.registerGameControllerMessage = inner
        return message
    }

    static func gameController(
        id: UInt64,
        profile: GameControllerProfile,
        state: GameControllerState
    ) throws(ATVError) -> ProtocolMessageMessage {
        let state = try validated(state, profile: profile)
        var buttons = GameControllerButtons()
        buttons.dpadX = state.dpadX
        buttons.dpadY = state.dpadY
        buttons.buttonA = state.buttonA
        buttons.buttonX = state.buttonX
        buttons.buttonMenu = state.buttonMenu
        if profile == .extendedGamepad {
            buttons.buttonB = state.buttonB
            buttons.buttonY = state.buttonY
            buttons.leftShoulder = state.leftShoulder
            buttons.rightShoulder = state.rightShoulder
            buttons.leftTrigger = state.leftTrigger
            buttons.rightTrigger = state.rightTrigger
            buttons.leftThumbstickX = state.leftThumbstickX
            buttons.leftThumbstickY = state.leftThumbstickY
            buttons.rightThumbstickX = state.rightThumbstickX
            buttons.rightThumbstickY = state.rightThumbstickY
        }
        var inner = GameControllerMessage()
        inner.controllerID = id
        inner.buttons = buttons
        if let touch = state.digitizer {
            var digitizer = GameControllerDigitizer()
            digitizer.x = touch.x
            digitizer.y = touch.y
            digitizer.touchDown = touch.touchDown
            inner.digitizer = digitizer
        }

        var message = base(.gameControllerMessage)
        message.gameControllerMessage = inner
        return message
    }

    static func unregisterGameController(id: UInt64) -> ProtocolMessageMessage {
        var inner = UnregisterGameControllerMessage()
        inner.controllerID = id

        var message = base(.unregisterGameControllerMessage)
        message.unregisterGameControllerMessage = inner
        return message
    }

    /// Reject non-finite values and extended elements on a micro gamepad; clamp the rest.
    static func validated(
        _ state: GameControllerState,
        profile: GameControllerProfile
    ) throws(ATVError) -> GameControllerState {
        let axes: [WritableKeyPath<GameControllerState, Float>] = [
            \.dpadX, \.dpadY, \.leftThumbstickX, \.leftThumbstickY, \.rightThumbstickX, \.rightThumbstickY,
        ]
        let pressures: [WritableKeyPath<GameControllerState, Float>] = [
            \.buttonA, \.buttonB, \.buttonX, \.buttonY, \.buttonMenu,
            \.leftShoulder, \.rightShoulder, \.leftTrigger, \.rightTrigger,
        ]
        let extendedOnly: [WritableKeyPath<GameControllerState, Float>] = [
            \.buttonB, \.buttonY, \.leftShoulder, \.rightShoulder, \.leftTrigger, \.rightTrigger,
            \.leftThumbstickX, \.leftThumbstickY, \.rightThumbstickX, \.rightThumbstickY,
        ]
        var result = state
        for path in axes + pressures where !state[keyPath: path].isFinite {
            throw ATVError.invalidData("Game controller values must be finite")
        }
        if profile == .microGamepad, extendedOnly.contains(where: { state[keyPath: $0] != 0 }) {
            throw ATVError.invalidData("Micro gamepads only have a d-pad, A, X, Menu and a digitizer")
        }
        for path in axes {
            result[keyPath: path] = min(max(state[keyPath: path], -1), 1)
        }
        for path in pressures {
            result[keyPath: path] = min(max(state[keyPath: path], 0), 1)
        }
        if let touch = state.digitizer {
            guard touch.x.isFinite, touch.y.isFinite else {
                throw ATVError.invalidData("Game controller values must be finite")
            }
            result.digitizer = GameControllerTouch(
                x: min(max(touch.x, -1), 1),
                y: min(max(touch.y, -1), 1),
                touchDown: touch.touchDown
            )
        }
        return result
    }
}

// MARK: - State

/// Keyboard, voice-input and game-controller state learned from MRP traffic.
final class MRPInputStateStore: @unchecked Sendable {
    private let lock = NSLock()
    private var _focusState: KeyboardFocusState = .unknown
    private var _voiceInputRegistered = false
    private var _voiceSessionOpen = false
    private var _gameControllerRegistered = false
    private var controllerIDs: Set<UInt64> = []
    private var diagnostics: [Capability: CapabilityInfo] = [:]
    private var focusContinuations: [UUID: AsyncStream<KeyboardFocusState>.Continuation] = [:]
    private var recordingContinuations: [UUID: AsyncStream<VoiceRecordingState>.Continuation] = [:]

    var focusState: KeyboardFocusState { lock.withLock { _focusState } }

    func update(message: ProtocolMessageMessage) {
        switch message.type {
        case .keyboardMessage:
            guard let state = message.keyboardMessage.state.focusState else { return }
            setFocusState(state)
        case .setRecordingStateMessage:
            publishRecordingState(message.setRecordingStateMessage.state.swiftState)
        default:
            return
        }
    }

    func setFocusState(_ state: KeyboardFocusState) {
        let targets = lock.withLock {
            _focusState = state
            diagnostics[.keyboard(.focusState)] = nil
            return Array(focusContinuations.values)
        }
        targets.forEach { $0.yield(state) }
    }

    func focusStateStream() -> AsyncStream<KeyboardFocusState> {
        AsyncStream { continuation in
            let id = UUID()
            lock.withLock { focusContinuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.focusContinuations.removeValue(forKey: id) }
            }
        }
    }

    func recordingStateStream() -> AsyncStream<VoiceRecordingState> {
        AsyncStream { continuation in
            let id = UUID()
            lock.withLock { recordingContinuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.recordingContinuations.removeValue(forKey: id) }
            }
        }
    }

    private func publishRecordingState(_ state: VoiceRecordingState) {
        let targets = lock.withLock { Array(recordingContinuations.values) }
        targets.forEach { $0.yield(state) }
    }

    /// Claim the single voice session slot; `false` if one is already open.
    func openVoiceSession() -> Bool {
        lock.withLock {
            guard !_voiceSessionOpen else { return false }
            _voiceSessionOpen = true
            return true
        }
    }

    func closeVoiceSession() {
        lock.withLock { _voiceSessionOpen = false }
    }

    func markVoiceInputRegistered() {
        lock.withLock {
            _voiceInputRegistered = true
            diagnostics[.siri(.voiceInput)] = nil
        }
    }

    func addController(_ id: UInt64) {
        lock.withLock {
            _gameControllerRegistered = true
            controllerIDs.insert(id)
            diagnostics[.gameController(.register)] = nil
        }
    }

    func removeController(_ id: UInt64) -> Bool {
        lock.withLock { controllerIDs.remove(id) != nil }
    }

    func hasController(_ id: UInt64) -> Bool {
        lock.withLock { controllerIDs.contains(id) }
    }

    func recordFailure(_ message: String, capability: Capability) {
        lock.withLock {
            diagnostics[capability] = CapabilityInfo(state: .unavailable, options: ["diagnostic": message])
        }
    }

    func capabilityInfo(_ capability: Capability) -> CapabilityInfo? {
        lock.withLock {
            if let diagnostic = diagnostics[capability] {
                return diagnostic
            }
            switch capability {
            case .siri(.button):
                return CapabilityInfo(state: .available)
            case .siri(.voiceInput):
                return CapabilityInfo(state: _voiceInputRegistered ? .available : .unavailable)
            case .gameController(.register):
                return CapabilityInfo(state: _gameControllerRegistered ? .available : .unavailable)
            case .gameController(.input):
                return CapabilityInfo(state: controllerIDs.isEmpty ? .unavailable : .available)
            case .keyboard(.focusState):
                return CapabilityInfo(state: _focusState == .unknown ? .unavailable : .available)
            case .keyboard(.textGet):
                return CapabilityInfo(
                    state: .unsupported,
                    options: ["diagnostic": "MRP keyboard text is encrypted"]
                )
            case .keyboard(.textClear), .keyboard(.textAppend), .keyboard(.textSet):
                return CapabilityInfo(state: _focusState == .focused ? .available : .unavailable)
            default:
                return nil
            }
        }
    }
}

extension KeyboardState.Enum {
    var focusState: KeyboardFocusState? {
        switch self {
        case .unknown, .response: return nil
        case .notEditing, .didEndEditing: return .unfocused
        case .didBeginEditing, .editing, .textDidChange: return .focused
        }
    }
}

extension SetRecordingStateMessage.RecordingState {
    var swiftState: VoiceRecordingState {
        switch self {
        case .unknown: return .unknown
        case .recording: return .recording
        case .notRecording: return .notRecording
        }
    }
}

// MARK: - Keyboard

/// Keyboard controller backed by MRP `KeyboardMessage` focus updates and `TextInputMessage`.
///
/// The focused field's text arrives encrypted, so `textGet()` is unsupported.
public final class MRPKeyboard: @unchecked Sendable, KeyboardController {
    private let `protocol`: MRPProtocolHandler
    private let store: MRPInputStateStore

    init(protocol: MRPProtocolHandler, store: MRPInputStateStore) {
        self.protocol = `protocol`
        self.store = store
    }

    public var textFocusState: KeyboardFocusState { get async { store.focusState } }
    public var focusStateStream: AsyncStream<KeyboardFocusState> { store.focusStateStream() }

    public func textGet() async throws(ATVError) -> String? {
        throw ATVError.notSupported("MRP keyboard text is encrypted")
    }

    public func textClear() async throws(ATVError) { try await sendText("", action: .clearAction) }
    public func textAppend(_ text: String) async throws(ATVError) { try await sendText(text, action: .insert) }
    public func textSet(_ text: String) async throws(ATVError) { try await sendText(text, action: .set) }

    private func sendText(_ text: String, action: ActionType.Enum) async throws(ATVError) {
        guard store.focusState == .focused else {
            throw ATVError.invalidState("No text field is focused")
        }
        try await `protocol`.send(MRPMessages.textInput(text, action: action))
    }
}

// MARK: - Siri

/// Siri button and voice input over MRP.
public final class MRPSiri: @unchecked Sendable, SiriController {
    private let `protocol`: MRPProtocolHandler
    private let store: MRPInputStateStore

    init(protocol: MRPProtocolHandler, store: MRPInputStateStore) {
        self.protocol = `protocol`
        self.store = store
    }

    public func siri(action: InputAction) async throws(ATVError) {
        try await `protocol`.sendHID(usagePage: MRPMessages.siriUsagePage, usage: MRPMessages.siriUsage, action: action)
    }

    public func setSiriButton(pressed: Bool) async throws(ATVError) {
        try await `protocol`.send(
            MRPMessages.hidEvent(usagePage: MRPMessages.siriUsagePage, usage: MRPMessages.siriUsage, down: pressed)
        )
    }

    public func startVoiceInput(format: VoiceInputFormat) async throws(ATVError) -> any VoiceInputSession {
        let settings = try MRPMessages.audioFormatSettings(format)
        guard store.openVoiceSession() else {
            throw ATVError.invalidState("A voice input session is already open")
        }
        var pressed = false
        do {
            try await register(settings: settings)
            try await setSiriButton(pressed: true)
            pressed = true
            try await `protocol`.send(MRPMessages.setRecordingState(true))
        } catch let error {
            store.closeVoiceSession()
            if pressed {
                try? await setSiriButton(pressed: false)
            }
            throw error
        }
        return MRPVoiceInputSession(siri: self, store: store, format: format, settings: settings)
    }

    private func register(settings: Data) async throws(ATVError) {
        let response: ProtocolMessageMessage
        do {
            response = try await `protocol`.exchange(
                MRPMessages.registerVoiceInputDevice(settings: settings),
                responseType: .registerVoiceInputDeviceResponseMessage
            )
        } catch let error {
            store.recordFailure("Voice input registration failed: \(error)", capability: .siri(.voiceInput))
            throw error
        }
        let errorCode = response.registerVoiceInputDeviceResponseMessage.errorCode
        guard errorCode == 0 else {
            let message = "Voice input registration failed with errorCode=\(errorCode)"
            store.recordFailure(message, capability: .siri(.voiceInput))
            throw ATVError.protocolError(message)
        }
        store.markVoiceInputRegistered()
    }

    fileprivate func send(_ message: ProtocolMessageMessage) async throws(ATVError) {
        try await `protocol`.send(message)
    }
}

/// An open MRP voice-input session; frames are timestamped by running sample count.
public final class MRPVoiceInputSession: @unchecked Sendable, VoiceInputSession {
    public let format: VoiceInputFormat
    private let siri: MRPSiri
    private let store: MRPInputStateStore
    private let settings: Data
    private let lock = NSLock()
    private var sampleTime: Double = 0
    private var finished = false

    fileprivate init(siri: MRPSiri, store: MRPInputStateStore, format: VoiceInputFormat, settings: Data) {
        self.siri = siri
        self.store = store
        self.format = format
        self.settings = settings
    }

    public var recordingStateStream: AsyncStream<VoiceRecordingState> { store.recordingStateStream() }

    public func send(_ audio: Data, packetDescriptions: [VoiceInputPacketDescription]) async throws(ATVError) {
        let (isFinished, time) = lock.withLock { (finished, sampleTime) }
        guard !isFinished else {
            throw ATVError.invalidState("Voice input session is finished")
        }
        let built = try MRPMessages.sendVoiceInput(
            audio,
            format: format,
            settings: settings,
            packetDescriptions: packetDescriptions,
            sampleTime: time
        )
        try await siri.send(built.message)
        lock.withLock { sampleTime += Double(built.frames) }
    }

    public func finish() async throws(ATVError) {
        let wasFinished = lock.withLock {
            defer { finished = true }
            return finished
        }
        guard !wasFinished else { return }
        store.closeVoiceSession()
        do {
            try await siri.send(MRPMessages.setRecordingState(false))
        } catch let error {
            try? await siri.setSiriButton(pressed: false)
            throw error
        }
        try await siri.setSiriButton(pressed: false)
    }
}

// MARK: - Game controllers

/// Virtual game controllers over MRP. Message layouts are unverified guesses.
public final class MRPGameControllers: @unchecked Sendable, GameControllerInput {
    private let `protocol`: MRPProtocolHandler
    private let store: MRPInputStateStore

    init(protocol: MRPProtocolHandler, store: MRPInputStateStore) {
        self.protocol = `protocol`
        self.store = store
    }

    public func register(_ descriptor: GameControllerDescriptor) async throws(ATVError) -> any VirtualGameController {
        let response: ProtocolMessageMessage
        do {
            response = try await `protocol`.exchange(
                MRPMessages.registerGameController(descriptor),
                responseType: .registerGameControllerResponseMessage
            )
        } catch let error {
            store.recordFailure("Game controller registration failed: \(error)", capability: .gameController(.register))
            throw error
        }
        let result = response.registerGameControllerResponseMessage
        guard result.errorCode == 0 else {
            let message = "Game controller registration failed with errorCode=\(result.errorCode)"
            store.recordFailure(message, capability: .gameController(.register))
            throw ATVError.protocolError(message)
        }
        store.addController(result.controllerID)
        return MRPVirtualGameController(
            protocol: `protocol`,
            store: store,
            controllerID: result.controllerID,
            descriptor: descriptor
        )
    }
}

/// A virtual game controller registered over MRP.
public final class MRPVirtualGameController: @unchecked Sendable, VirtualGameController {
    public let controllerID: UInt64
    public let descriptor: GameControllerDescriptor
    private let `protocol`: MRPProtocolHandler
    private let store: MRPInputStateStore

    init(
        protocol: MRPProtocolHandler,
        store: MRPInputStateStore,
        controllerID: UInt64,
        descriptor: GameControllerDescriptor
    ) {
        self.protocol = `protocol`
        self.store = store
        self.controllerID = controllerID
        self.descriptor = descriptor
    }

    public func send(_ state: GameControllerState) async throws(ATVError) {
        guard store.hasController(controllerID) else {
            throw ATVError.invalidState("Game controller \(controllerID) is not registered")
        }
        try await `protocol`.send(
            MRPMessages.gameController(id: controllerID, profile: descriptor.profile, state: state)
        )
    }

    public func unregister() async throws(ATVError) {
        guard store.removeController(controllerID) else { return }
        try await `protocol`.send(MRPMessages.unregisterGameController(id: controllerID))
    }
}
