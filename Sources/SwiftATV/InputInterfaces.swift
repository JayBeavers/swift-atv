import Foundation

// MARK: - Siri and Voice Input

/// Audio format a client offers when it registers as a Siri voice-input device.
///
/// The wire encoding of this format is unverified; see ``settingsPlistData``.
public struct VoiceInputFormat: Sendable, Hashable {
    /// Core Audio four-character format ID for linear PCM (`lpcm`).
    public static let linearPCMFormatID: UInt32 = 0x6C70_636D
    /// Core Audio four-character format ID for Opus (`opus`).
    public static let opusFormatID: UInt32 = 0x6F70_7573

    /// 16 kHz, mono, 16-bit signed little-endian interleaved linear PCM.
    public static let pcm16kHzMono = VoiceInputFormat(
        formatID: linearPCMFormatID,
        sampleRate: 16_000,
        channelCount: 1,
        bitsPerChannel: 16
    )

    /// 16 kHz mono Opus in 20 ms packets, as the iPhone remote sends Siri audio over Companion.
    public static let opus16kHzMono = VoiceInputFormat(
        formatID: opusFormatID,
        sampleRate: 16_000,
        channelCount: 1,
        framesPerPacket: 320
    )

    /// Core Audio format ID, such as ``linearPCMFormatID``.
    public var formatID: UInt32
    public var sampleRate: Double
    public var channelCount: Int
    /// Bits per sample for linear PCM; `0` for compressed formats.
    public var bitsPerChannel: Int
    /// Frames per packet; `1` for linear PCM.
    public var framesPerPacket: Int
    /// Raw `AudioFormatSettings` plist bytes to send instead of SwiftATV's guessed encoding.
    public var settingsPlistData: Data?

    public init(
        formatID: UInt32,
        sampleRate: Double,
        channelCount: Int,
        bitsPerChannel: Int = 0,
        framesPerPacket: Int = 1,
        settingsPlistData: Data? = nil
    ) {
        self.formatID = formatID
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitsPerChannel = bitsPerChannel
        self.framesPerPacket = framesPerPacket
        self.settingsPlistData = settingsPlistData
    }

    public var isLinearPCM: Bool { formatID == Self.linearPCMFormatID }

    /// Bytes per frame for linear PCM; `0` for compressed formats.
    public var bytesPerFrame: Int {
        isLinearPCM ? channelCount * bitsPerChannel / 8 : 0
    }
}

/// Recording state the Apple TV reports for a Siri voice-input session.
public enum VoiceRecordingState: Int, Sendable, Hashable, CaseIterable, CustomStringConvertible {
    case unknown = 0
    case recording = 1
    case notRecording = 2

    public var description: String {
        switch self {
        case .unknown: return "Unknown"
        case .recording: return "Recording"
        case .notRecording: return "Not recording"
        }
    }
}

/// Packet boundaries within a compressed audio buffer.
public struct VoiceInputPacketDescription: Sendable, Hashable {
    public var startOffset: Int64
    public var variableFramesInPacket: UInt32
    public var dataByteSize: UInt32

    public init(startOffset: Int64, variableFramesInPacket: UInt32 = 0, dataByteSize: UInt32) {
        self.startOffset = startOffset
        self.variableFramesInPacket = variableFramesInPacket
        self.dataByteSize = dataByteSize
    }
}

/// An open Siri session that streams caller-supplied audio to the Apple TV.
public protocol VoiceInputSession: Sendable {
    /// Format the session registered and every buffer must use.
    var format: VoiceInputFormat { get }
    /// Recording-state changes the Apple TV sends while the session is open.
    var recordingStateStream: AsyncStream<VoiceRecordingState> { get }
    /// Send one audio buffer. Compressed formats need one description per packet.
    func send(_ audio: Data, packetDescriptions: [VoiceInputPacketDescription]) async throws(ATVError)
    /// Stop recording and release the Siri button.
    func finish() async throws(ATVError)
}

extension VoiceInputSession {
    public func send(_ audio: Data) async throws(ATVError) {
        try await send(audio, packetDescriptions: [])
    }
}

/// Interface for the Siri button and Siri voice input.
public protocol SiriController: Sendable {
    /// Press the Siri button: `.singleTap`, `.doubleTap`, or `.hold` for one second.
    func siri(action: InputAction) async throws(ATVError)
    /// Hold (`true`) or release (`false`) the Siri button, as the remote does while listening.
    func setSiriButton(pressed: Bool) async throws(ATVError)
    /// Register as a voice-input device, hold the Siri button and start recording.
    func startVoiceInput(format: VoiceInputFormat) async throws(ATVError) -> any VoiceInputSession
}

extension SiriController {
    public func siri() async throws(ATVError) { try await siri(action: .hold) }

    public func startVoiceInput() async throws(ATVError) -> any VoiceInputSession {
        try await startVoiceInput(format: .pcm16kHzMono)
    }
}

// MARK: - Game Controllers

/// Element set a virtual game controller exposes.
public enum GameControllerProfile: Int, Sendable, Hashable, CaseIterable, CustomStringConvertible {
    /// Siri Remote style: d-pad (touch surface), A, X and Menu.
    case microGamepad = 1
    /// Full gamepad: d-pad, ABXY, shoulders, triggers, thumbsticks and Menu.
    case extendedGamepad = 2

    public var description: String {
        switch self {
        case .microGamepad: return "Micro gamepad"
        case .extendedGamepad: return "Extended gamepad"
        }
    }
}

/// Identity and profile of a virtual game controller.
public struct GameControllerDescriptor: Sendable, Hashable {
    public var name: String
    public var vendorName: String
    public var profile: GameControllerProfile

    public init(name: String, vendorName: String = "SwiftATV", profile: GameControllerProfile) {
        self.name = name
        self.vendorName = vendorName
        self.profile = profile
    }
}

/// A touch on a micro gamepad's digitizer, in `-1...1` on each axis.
public struct GameControllerTouch: Sendable, Hashable {
    public var x: Float
    public var y: Float
    public var touchDown: Bool

    public init(x: Float, y: Float, touchDown: Bool) {
        self.x = x
        self.y = y
        self.touchDown = touchDown
    }
}

/// Snapshot of every element of a virtual game controller.
///
/// Axes are `-1...1`; buttons, shoulders and triggers are `0...1` pressure.
/// Micro gamepads may only set the d-pad, A, X, Menu and the digitizer.
public struct GameControllerState: Sendable, Hashable {
    public var dpadX: Float = 0
    public var dpadY: Float = 0
    public var buttonA: Float = 0
    public var buttonB: Float = 0
    public var buttonX: Float = 0
    public var buttonY: Float = 0
    public var buttonMenu: Float = 0
    public var leftShoulder: Float = 0
    public var rightShoulder: Float = 0
    public var leftTrigger: Float = 0
    public var rightTrigger: Float = 0
    public var leftThumbstickX: Float = 0
    public var leftThumbstickY: Float = 0
    public var rightThumbstickX: Float = 0
    public var rightThumbstickY: Float = 0
    public var digitizer: GameControllerTouch?

    public init() {}
}

/// A registered virtual game controller.
public protocol VirtualGameController: Sendable {
    /// Identifier the Apple TV assigned at registration.
    var controllerID: UInt64 { get }
    var descriptor: GameControllerDescriptor { get }
    /// Send the full element state; elements left at zero read as released.
    func send(_ state: GameControllerState) async throws(ATVError)
    func unregister() async throws(ATVError)
}

/// Interface for registering virtual game controllers.
public protocol GameControllerInput: Sendable {
    func register(_ descriptor: GameControllerDescriptor) async throws(ATVError) -> any VirtualGameController
}
