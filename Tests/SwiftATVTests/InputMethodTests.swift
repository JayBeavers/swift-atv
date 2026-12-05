import Foundation
import SwiftProtobuf
import Testing

@testable import SwiftATV

/// MRP transport that records traffic and answers requests from a per-type script.
private final class ScriptedMRPTransport: MRPTransport, @unchecked Sendable {
    typealias Responder = @Sendable (ProtocolMessageMessage) -> Result<ProtocolMessageMessage, ATVError>

    private let lock = NSLock()
    private var _sent: [ProtocolMessageMessage] = []
    private let responders: [ProtocolMessageMessage.TypeEnum: Responder]

    weak var delegate: MRPConnectionDelegate?

    init(responders: [ProtocolMessageMessage.TypeEnum: Responder] = [:]) {
        self.responders = responders
    }

    var sent: [ProtocolMessageMessage] { lock.withLock { _sent } }
    var messageStream: AsyncStream<ProtocolMessageMessage> { AsyncStream { $0.finish() } }

    func sent(_ type: ProtocolMessageMessage.TypeEnum) -> [ProtocolMessageMessage] {
        sent.filter { $0.type == type }
    }

    func connect() async throws(ATVError) {}
    func enableEncryption(outputKey: Data, inputKey: Data) {}
    func close() async {}

    func send(_ message: ProtocolMessageMessage) async throws(ATVError) {
        lock.withLock { _sent.append(message) }
    }

    func sendAndReceive(
        _ message: ProtocolMessageMessage,
        responseType: ProtocolMessageMessage.TypeEnum?,
        timeout: TimeInterval
    ) async throws(ATVError) -> ProtocolMessageMessage {
        lock.withLock { _sent.append(message) }
        if let responder = responders[message.type] {
            return try responder(message).get()
        }
        var response = ProtocolMessageMessage()
        response.type = responseType ?? message.type
        return response
    }
}

private func makeService(
    _ transport: ScriptedMRPTransport
) async throws -> MRPService {
    let service = MRPService(
        transport: transport,
        settings: ATVSettings(),
        authenticationMode: .alreadySecure,
        heartbeatMode: .disabled
    )
    try await service.setup()
    return service
}

private func keyboardMessage(_ state: KeyboardState.Enum) -> ProtocolMessageMessage {
    var message = ProtocolMessageMessage()
    message.type = .keyboardMessage
    var keyboard = KeyboardMessage()
    keyboard.state = state
    message.keyboardMessage = keyboard
    return message
}

private func hidPayload(_ message: ProtocolMessageMessage) -> (page: UInt16, usage: UInt16, down: Bool) {
    let bytes = [UInt8](message.sendHideventMessage.hidEventData)
    let page = UInt16(bytes[43]) << 8 | UInt16(bytes[44])
    let usage = UInt16(bytes[45]) << 8 | UInt16(bytes[46])
    return (page, usage, bytes[48] == 1)
}

@Suite("MRP input message construction")
struct MRPInputMessageTests {
    @Test func textInputUsesActionTypes() {
        let date = Date(timeIntervalSince1970: 1_000)
        let set = MRPMessages.textInput("hi", action: .set, now: date)
        #expect(set.type == .textInputMessage)
        #expect(set.textInputMessage.text == "hi")
        #expect(set.textInputMessage.actionType == .set)
        #expect(set.textInputMessage.timestamp == 1_000)
        #expect(MRPMessages.textInput("", action: .clearAction).textInputMessage.actionType == .clearAction)
    }

    @Test func voiceFormatEncodesAVSettingsPlist() throws {
        let data = try MRPMessages.audioFormatSettings(.pcm16kHzMono)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        #expect(plist["AVFormatIDKey"] as? Int == Int(VoiceInputFormat.linearPCMFormatID))
        #expect(plist["AVSampleRateKey"] as? Double == 16_000)
        #expect(plist["AVNumberOfChannelsKey"] as? Int == 1)
        #expect(plist["AVLinearPCMBitDepthKey"] as? Int == 16)
    }

    @Test func voiceFormatOverrideAndValidation() throws {
        var format = VoiceInputFormat.pcm16kHzMono
        format.settingsPlistData = Data([1, 2, 3])
        #expect(try MRPMessages.audioFormatSettings(format) == Data([1, 2, 3]))

        format.bitsPerChannel = 12
        #expect(throws: ATVError.self) { try MRPMessages.audioFormatSettings(format) }
        #expect(throws: ATVError.self) {
            try MRPMessages.audioFormatSettings(VoiceInputFormat(formatID: 0, sampleRate: .nan, channelCount: 1))
        }
    }

    @Test func registerVoiceInputDeviceCarriesFormat() {
        let message = MRPMessages.registerVoiceInputDevice(settings: Data([9]))
        #expect(message.type == .registerVoiceInputDeviceMessage)
        let descriptor = message.registerVoiceInputDeviceMessage.deviceDescriptor
        #expect(descriptor.defaultFormat.formatSettingsPlistData == Data([9]))
        #expect(descriptor.supportedFormats.map(\.formatSettingsPlistData) == [Data([9])])
    }

    @Test func linearPCMVoiceBlockCountsFrames() throws {
        let built = try MRPMessages.sendVoiceInput(
            Data(count: 640),
            format: .pcm16kHzMono,
            settings: Data([7]),
            packetDescriptions: [],
            sampleTime: 320
        )
        #expect(built.frames == 320)
        let block = built.message.sendVoiceInputMessage.dataBlock
        #expect(block.buffer.packetCount == 320)
        #expect(block.buffer.maximumPacketSize == 2)
        #expect(block.buffer.contents.count == 640)
        #expect(block.buffer.formatSettings.formatSettingsPlistData == Data([7]))
        #expect(block.time.timestamp == 320)
        #expect(block.time.sampleRate == 16_000)

        #expect(throws: ATVError.self) {
            try MRPMessages.sendVoiceInput(
                Data(count: 3), format: .pcm16kHzMono, settings: Data(), packetDescriptions: [], sampleTime: 0)
        }
    }

    @Test func compressedVoiceBlockNeedsPacketDescriptions() throws {
        let opus = VoiceInputFormat(
            formatID: VoiceInputFormat.opusFormatID, sampleRate: 16_000, channelCount: 1, framesPerPacket: 320)
        let packets = [
            VoiceInputPacketDescription(startOffset: 0, dataByteSize: 10),
            VoiceInputPacketDescription(startOffset: 10, variableFramesInPacket: 160, dataByteSize: 20),
        ]
        let built = try MRPMessages.sendVoiceInput(
            Data(count: 30), format: opus, settings: Data(), packetDescriptions: packets, sampleTime: 0)
        #expect(built.frames == 480)
        #expect(built.message.sendVoiceInputMessage.dataBlock.buffer.packetDescriptions.count == 2)
        #expect(built.message.sendVoiceInputMessage.dataBlock.buffer.maximumPacketSize == 20)

        #expect(throws: ATVError.self) {
            try MRPMessages.sendVoiceInput(
                Data(count: 30), format: opus, settings: Data(), packetDescriptions: [], sampleTime: 0)
        }
        #expect(throws: ATVError.self) {
            try MRPMessages.sendVoiceInput(
                Data(count: 5), format: opus, settings: Data(), packetDescriptions: packets, sampleTime: 0)
        }
    }

    @Test func gameControllerMessagesRoundTrip() throws {
        let register = MRPMessages.registerGameController(
            GameControllerDescriptor(name: "Pad", profile: .extendedGamepad))
        #expect(register.registerGameControllerMessage.properties.profile == .extendedGamepad)
        #expect(register.registerGameControllerMessage.properties.name == "Pad")

        var state = GameControllerState()
        state.buttonA = 1
        state.leftThumbstickX = -2
        state.rightTrigger = 0.5
        let message = try MRPMessages.gameController(id: 7, profile: .extendedGamepad, state: state)
        let decoded = try ProtocolMessageMessage(
            serializedBytes: try message.serializedBytes() as [UInt8],
            extensions: mrpProtocolExtensionMap
        )
        #expect(decoded.type == .gameControllerMessage)
        #expect(decoded.gameControllerMessage.controllerID == 7)
        #expect(decoded.gameControllerMessage.buttons.buttonA == 1)
        #expect(decoded.gameControllerMessage.buttons.leftThumbstickX == -1)
        #expect(decoded.gameControllerMessage.buttons.rightTrigger == 0.5)

        #expect(MRPMessages.unregisterGameController(id: 7).unregisterGameControllerMessage.controllerID == 7)
    }

    @Test func microGamepadRejectsExtendedElements() throws {
        var state = GameControllerState()
        state.dpadX = 1
        state.digitizer = GameControllerTouch(x: 3, y: 0, touchDown: true)
        let message = try MRPMessages.gameController(id: 1, profile: .microGamepad, state: state)
        #expect(message.gameControllerMessage.digitizer.x == 1)
        #expect(message.gameControllerMessage.buttons.hasButtonB == false)

        state.buttonB = 1
        #expect(throws: ATVError.self) { try MRPMessages.gameController(id: 1, profile: .microGamepad, state: state) }
        var bad = GameControllerState()
        bad.buttonA = .infinity
        #expect(throws: ATVError.self) { try MRPMessages.gameController(id: 1, profile: .extendedGamepad, state: bad) }
    }
}

@Suite("MRP input interfaces")
struct MRPInputInterfaceTests {
    @Test func keyboardFollowsKeyboardMessagesAndGatesCapabilities() async throws {
        let transport = ScriptedMRPTransport(responders: [
            .getKeyboardSessionMessage: { _ in .success(keyboardMessage(.notEditing)) }
        ])
        let service = try await makeService(transport)
        let keyboard = try #require(service.keyboard)
        let capabilities = try #require(service.capabilities)

        #expect(await keyboard.textFocusState == .unfocused)
        #expect(capabilities.capabilityInfo(.keyboard(.focusState)).state == .available)
        #expect(capabilities.capabilityInfo(.keyboard(.textSet)).state == .unavailable)
        #expect(capabilities.capabilityInfo(.keyboard(.textGet)).state == .unsupported)
        await #expect(throws: ATVError.self) { try await keyboard.textSet("x") }

        await transport.delegate?.connectionDidReceiveMessage(keyboardMessage(.didBeginEditing))
        #expect(await keyboard.textFocusState == .focused)
        #expect(capabilities.capabilityInfo(.keyboard(.textSet)).state == .available)
        try await keyboard.textAppend("abc")
        #expect(transport.sent(.textInputMessage).last?.textInputMessage.actionType == .insert)
        await #expect(throws: ATVError.self) { _ = try await keyboard.textGet() }
    }

    @Test func keyboardSessionFailureIsDiagnosed() async throws {
        let transport = ScriptedMRPTransport(responders: [
            .getKeyboardSessionMessage: { _ in .failure(ATVError.protocolError("nope")) }
        ])
        let service = try await makeService(transport)
        let info = try #require(service.capabilities).capabilityInfo(.keyboard(.focusState))
        #expect(info.state == .unavailable)
        #expect(info.options["diagnostic"]?.contains("keyboard session") == true)
    }

    @Test func siriButtonSendsHeldHIDUsage() async throws {
        let transport = ScriptedMRPTransport()
        let service = try await makeService(transport)
        let siri = try #require(service.siri)
        #expect(try #require(service.capabilities).capabilityInfo(.siri(.button)).state == .available)

        try await siri.setSiriButton(pressed: true)
        try await siri.setSiriButton(pressed: false)
        let events = transport.sent(.sendHidEventMessage).map(hidPayload)
        #expect(events.count == 2)
        #expect(events[0] == (MRPMessages.siriUsagePage, MRPMessages.siriUsage, true))
        #expect(events[1] == (MRPMessages.siriUsagePage, MRPMessages.siriUsage, false))
    }

    @Test func voiceSessionRegistersHoldsAndStreams() async throws {
        let transport = ScriptedMRPTransport(responders: [
            .registerVoiceInputDeviceMessage: { request in
                var response = request
                response.type = .registerVoiceInputDeviceResponseMessage
                var inner = RegisterVoiceInputDeviceResponseMessage()
                inner.deviceID = 4
                response.registerVoiceInputDeviceResponseMessage = inner
                return .success(response)
            }
        ])
        let service = try await makeService(transport)
        let siri = try #require(service.siri)
        let capabilities = try #require(service.capabilities)
        #expect(capabilities.capabilityInfo(.siri(.voiceInput)).state == .unavailable)

        let session = try await siri.startVoiceInput()
        #expect(capabilities.capabilityInfo(.siri(.voiceInput)).state == .available)
        await #expect(throws: ATVError.self) { _ = try await siri.startVoiceInput() }

        var states = session.recordingStateStream.makeAsyncIterator()
        var deviceState = ProtocolMessageMessage()
        deviceState.type = .setRecordingStateMessage
        deviceState.setRecordingStateMessage.state = .notRecording
        await transport.delegate?.connectionDidReceiveMessage(deviceState)
        #expect(await states.next() == .notRecording)

        try await session.send(Data(count: 320))
        try await session.send(Data(count: 320))
        try await session.finish()
        try await session.finish()
        await #expect(throws: ATVError.self) { try await session.send(Data(count: 2)) }

        let blocks = transport.sent(.sendVoiceInputMessage).map(\.sendVoiceInputMessage.dataBlock)
        #expect(blocks.map(\.time.timestamp) == [0, 160])
        let recording = transport.sent(.setRecordingStateMessage).map(\.setRecordingStateMessage.state)
        #expect(recording == [.recording, .notRecording])
        #expect(transport.sent(.sendHidEventMessage).map { hidPayload($0).down } == [true, false])

        _ = try await siri.startVoiceInput()
    }

    @Test func voiceRegistrationErrorIsDiagnosed() async throws {
        let transport = ScriptedMRPTransport(responders: [
            .registerVoiceInputDeviceMessage: { _ in
                var response = ProtocolMessageMessage()
                response.type = .registerVoiceInputDeviceResponseMessage
                response.registerVoiceInputDeviceResponseMessage.errorCode = 22
                return .success(response)
            }
        ])
        let service = try await makeService(transport)
        await #expect(throws: ATVError.self) { _ = try await service.siri?.startVoiceInput() }
        let info = try #require(service.capabilities).capabilityInfo(.siri(.voiceInput))
        #expect(info.state == .unavailable)
        #expect(info.options["diagnostic"]?.contains("errorCode=22") == true)
        #expect(transport.sent(.sendHidEventMessage).isEmpty)
    }

    @Test func gameControllerRegistrationGatesInput() async throws {
        let transport = ScriptedMRPTransport(responders: [
            .registerGameControllerMessage: { _ in
                var response = ProtocolMessageMessage()
                response.type = .registerGameControllerResponseMessage
                response.registerGameControllerResponseMessage.controllerID = 42
                return .success(response)
            }
        ])
        let service = try await makeService(transport)
        let controllers = try #require(service.gameControllers)
        let capabilities = try #require(service.capabilities)
        #expect(capabilities.capabilityInfo(.gameController(.input)).state == .unavailable)

        let pad = try await controllers.register(GameControllerDescriptor(name: "Pad", profile: .extendedGamepad))
        #expect(pad.controllerID == 42)
        #expect(capabilities.capabilityInfo(.gameController(.register)).state == .available)
        #expect(capabilities.capabilityInfo(.gameController(.input)).state == .available)

        var state = GameControllerState()
        state.buttonY = 1
        try await pad.send(state)
        #expect(transport.sent(.gameControllerMessage).last?.gameControllerMessage.buttons.buttonY == 1)

        try await pad.unregister()
        #expect(transport.sent(.unregisterGameControllerMessage).count == 1)
        #expect(capabilities.capabilityInfo(.gameController(.input)).state == .unavailable)
        await #expect(throws: ATVError.self) { try await pad.send(state) }
    }
}

@Suite("Companion Siri and input relaying")
struct CompanionSiriAndRelayingTests {
    @Test func companionSiriButtonUsesHIDCommandTen() throws {
        let down = try OPACK.decode(OPACK.encode(CompanionSiri.buttonContent(pressed: true)))
        let up = CompanionSiri.buttonContent(pressed: false)
        #expect(down["_hidC"]?.intValue == 10)
        #expect(down["_hBtS"]?.intValue == 1)
        #expect(up["_hBtS"]?.intValue == 2)
        #expect(CompanionCapabilities().capabilityInfo(.siri(.button)).state == .available)
        #expect(CompanionCapabilities().capabilityInfo(.siri(.voiceInput)).state == .available)
        #expect(CompanionCapabilities(isConnected: false).capabilityInfo(.siri(.button)).state == .unavailable)
    }

    @Test func capabilityIdentifiersRoundTrip() throws {
        for capability in SiriCapability.allCases.map(Capability.siri)
            + GameControllerCapability.allCases.map(Capability.gameController)
        {
            #expect(try Capability(identifier: capability.identifier) == capability)
            #expect(Capability.allCases.contains(capability))
        }
        #expect(Capability.siri(.voiceInput).identifier == "siri.voiceInput")
    }

    @Test func companionSiriAudioMatchesTheIPhoneEncoding() {
        // ratv's encoding of the same two packets, which tvOS 27 answers.
        let expected: [UInt8] = [
            0xE3, 0x0B, 0x75, 0x48, 0x01, 0x02, 0x48, 0x03, 0x0C, 0x36, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F,
            0x0D, 0xD2, 0xE2, 0x09, 0x0B, 0x0A, 0x08, 0xE2, 0x09, 0x0A, 0x0A, 0x0B,
        ]
        let content = CompanionVoiceInputSession.audioContent([Data([0x48, 1, 2]), Data([0x48, 3])])
        #expect(Array(OPACK.encode(content)) == expected)
        #expect(
            Array(OPACK.encode(CompanionSiri.siriContent))
                == Array(
                    OPACK.encode(
                        .dictionary([
                            ("_vtDurMs", .uint(0)), ("_vtTwoShotSec", .uint(0)),
                        ]))))
    }

    @Test func companionSiriAudioSplitsPacketsByDescription() throws {
        let audio = Data([1, 2, 3, 4, 5])
        let packets = try CompanionVoiceInputSession.split(
            audio,
            [
                VoiceInputPacketDescription(startOffset: 0, dataByteSize: 2),
                VoiceInputPacketDescription(startOffset: 2, dataByteSize: 3),
            ]
        )
        #expect(packets == [Data([1, 2]), Data([3, 4, 5])])
        #expect(throws: ATVError.self) { try CompanionVoiceInputSession.split(audio, []) }
        #expect(throws: ATVError.self) {
            try CompanionVoiceInputSession.split(audio, [VoiceInputPacketDescription(startOffset: 4, dataByteSize: 2)])
        }
    }

    @Test func siriEndpointReplyIsAnEmptyResponse() {
        let reply = CompanionProtocolHandler.emptyResponse(identifier: "_siriEndpoint", xid: .uint(42))
        #expect(reply["_i"]?.stringValue == "_siriEndpoint")
        #expect(reply["_t"]?.intValue == Int64(CompanionMessageType.response.rawValue))
        #expect(reply["_x"]?.intValue == 42)
    }

    @Test func siriButtonPutsCompanionLastAndVoiceFallsThrough() async throws {
        let relayer = Relayer<SiriController>(priorities: [.companion, .mrp])
        let mrp = FakeSiri(name: "mrp", supportsVoice: true)
        let companion = FakeSiri(name: "companion", supportsVoice: false)
        relayer.register(companion, for: .companion)
        relayer.register(mrp, for: .mrp)
        let siri = RelayingSiri(relayer: relayer)

        try await siri.siri(action: .singleTap)
        #expect(mrp.calls == ["siri"])
        #expect(companion.calls.isEmpty)

        _ = try await siri.startVoiceInput()
        #expect(mrp.calls == ["siri", "voice"])
    }

    @Test func voiceInputPrefersCompanion() async throws {
        let relayer = Relayer<SiriController>(priorities: [.mrp, .companion])
        let mrp = FakeSiri(name: "mrp", supportsVoice: true)
        let companion = FakeSiri(name: "companion", supportsVoice: true)
        relayer.register(mrp, for: .mrp)
        relayer.register(companion, for: .companion)

        _ = try await RelayingSiri(relayer: relayer).startVoiceInput()
        #expect(companion.calls == ["voice"])
        #expect(mrp.calls.isEmpty)
    }

    @Test func siriButtonFallsBackToCompanionAlone() async throws {
        let relayer = Relayer<SiriController>()
        let companion = FakeSiri(name: "companion", supportsVoice: false)
        relayer.register(companion, for: .companion)

        try await RelayingSiri(relayer: relayer).siri(action: .singleTap)
        #expect(companion.calls == ["siri"])
    }

    @Test func keyboardPrefersFocusedProtocol() async throws {
        let relayer = Relayer<KeyboardController>()
        let mrp = FakeKeyboard(state: .unfocused)
        let companion = FakeKeyboard(state: .focused)
        relayer.register(mrp, for: .mrp)
        relayer.register(companion, for: .companion)
        let keyboard = RelayingKeyboard(relayer: relayer)

        #expect(await keyboard.textFocusState == .focused)
        try await keyboard.textSet("x")
        #expect(companion.calls == ["set x"])
        #expect(mrp.calls.isEmpty)
    }
}

private final class FakeSiri: SiriController, @unchecked Sendable {
    let name: String
    let supportsVoice: Bool
    private let lock = NSLock()
    private var _calls: [String] = []

    init(name: String, supportsVoice: Bool) {
        self.name = name
        self.supportsVoice = supportsVoice
    }

    var calls: [String] { lock.withLock { _calls } }

    func siri(action: InputAction) async throws(ATVError) { lock.withLock { _calls.append("siri") } }
    func setSiriButton(pressed: Bool) async throws(ATVError) { lock.withLock { _calls.append("button") } }

    func startVoiceInput(format: VoiceInputFormat) async throws(ATVError) -> any VoiceInputSession {
        guard supportsVoice else { throw ATVError.notSupported(name) }
        lock.withLock { _calls.append("voice") }
        return FakeVoiceSession(format: format)
    }
}

private struct FakeVoiceSession: VoiceInputSession {
    let format: VoiceInputFormat
    var recordingStateStream: AsyncStream<VoiceRecordingState> { AsyncStream { $0.finish() } }
    func send(_ audio: Data, packetDescriptions: [VoiceInputPacketDescription]) async throws(ATVError) {}
    func finish() async throws(ATVError) {}
}

private final class FakeKeyboard: KeyboardController, @unchecked Sendable {
    let state: KeyboardFocusState
    private let lock = NSLock()
    private var _calls: [String] = []

    init(state: KeyboardFocusState) {
        self.state = state
    }

    var calls: [String] { lock.withLock { _calls } }
    var textFocusState: KeyboardFocusState { get async { state } }
    var focusStateStream: AsyncStream<KeyboardFocusState> { AsyncStream { $0.finish() } }

    func textGet() async throws(ATVError) -> String? { nil }
    func textClear() async throws(ATVError) { try record("clear") }
    func textAppend(_ text: String) async throws(ATVError) { try record("append \(text)") }
    func textSet(_ text: String) async throws(ATVError) { try record("set \(text)") }

    private func record(_ call: String) throws(ATVError) {
        guard state == .focused else { throw ATVError.invalidState("unfocused") }
        lock.withLock { _calls.append(call) }
    }
}
