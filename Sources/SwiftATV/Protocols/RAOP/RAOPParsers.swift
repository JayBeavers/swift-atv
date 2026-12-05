import Foundation

/// Parses `_raop._tcp` service names, which have the form `AABBCCDDEEFF@Name`.
internal enum RAOPServiceName {
    static func displayName(from serviceName: String) -> String {
        let parts = serviceName.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 ? String(parts[1]) : serviceName
    }

    /// The MAC prefix as `AA:BB:CC:DD:EE:FF`, matching AirPlay's `deviceid`.
    static func identifier(from serviceName: String) -> String? {
        let parts = serviceName.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let raw = parts[0].uppercased()
        guard raw.count == 12, raw.allSatisfy(\.isHexDigit) else { return nil }
        var pairs: [String] = []
        var index = raw.startIndex
        while index < raw.endIndex {
            let next = raw.index(index, offsetBy: 2)
            pairs.append(String(raw[index..<next]))
            index = next
        }
        return pairs.joined(separator: ":")
    }
}

/// Encryption types a RAOP receiver advertises in its `et` TXT property.
internal struct RAOPEncryptionTypes: OptionSet, Sendable, Hashable {
    let rawValue: Int

    static let unknown: RAOPEncryptionTypes = []
    static let unencrypted = RAOPEncryptionTypes(rawValue: 1)
    static let rsa = RAOPEncryptionTypes(rawValue: 2)
    static let fairPlay = RAOPEncryptionTypes(rawValue: 4)
    static let mfiSAP = RAOPEncryptionTypes(rawValue: 8)
    static let fairPlaySAPv25 = RAOPEncryptionTypes(rawValue: 16)

    static func parse(_ properties: [String: String]) -> RAOPEncryptionTypes {
        let mapping: [Int: RAOPEncryptionTypes] = [
            0: .unencrypted, 1: .rsa, 3: .fairPlay, 4: .mfiSAP, 5: .fairPlaySAPv25,
        ]
        return parseList(properties["et"]).reduce(into: []) { result, value in
            result.formUnion(mapping[value] ?? [])
        }
    }
}

/// Metadata types a RAOP receiver advertises in its `md` TXT property.
internal struct RAOPMetadataTypes: OptionSet, Sendable, Hashable {
    let rawValue: Int

    static let notSupported: RAOPMetadataTypes = []
    static let text = RAOPMetadataTypes(rawValue: 1)
    static let artwork = RAOPMetadataTypes(rawValue: 2)
    static let progress = RAOPMetadataTypes(rawValue: 4)

    static func parse(_ properties: [String: String]) -> RAOPMetadataTypes {
        let mapping: [Int: RAOPMetadataTypes] = [0: .text, 1: .artwork, 2: .progress]
        return parseList(properties["md"]).reduce(into: []) { result, value in
            result.formUnion(mapping[value] ?? [])
        }
    }
}

/// Returns an empty list when any element is not an integer, as pyatv does.
private func parseList(_ raw: String?) -> [Int] {
    guard let raw else { return [] }
    var values: [Int] = []
    for part in raw.split(separator: ",", omittingEmptySubsequences: false) {
        guard let value = Int(part.trimmingCharacters(in: .whitespaces)) else { return [] }
        values.append(value)
    }
    return values
}

/// Sample format of a PCM audio stream.
public struct PCMAudioFormat: Sendable, Hashable, CustomStringConvertible {
    public var sampleRate: Int
    public var channels: Int
    /// Bytes per sample per channel (2 for 16-bit audio).
    public var bytesPerChannel: Int

    public init(sampleRate: Int = 44100, channels: Int = 2, bytesPerChannel: Int = 2) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bytesPerChannel = bytesPerChannel
    }

    /// CD-quality 44.1 kHz, stereo, 16-bit; what AirPlay receivers expect by default.
    public static let cdQuality = PCMAudioFormat()

    public var frameSize: Int { channels * bytesPerChannel }

    public var description: String {
        "\(sampleRate)/\(channels)/\(bytesPerChannel * 8)bit"
    }

    /// Audio format a receiver advertises in its `sr`, `ch` and `ss` TXT properties.
    static func receiverFormat(_ properties: [String: String]) throws(ATVError) -> PCMAudioFormat {
        func value(_ key: String, default fallback: Int) throws(ATVError) -> Int {
            guard let raw = properties[key] else { return fallback }
            guard let parsed = Int(raw) else {
                throw ATVError.invalidData("Invalid RAOP audio property \(key)=\(raw)")
            }
            return parsed
        }
        return PCMAudioFormat(
            sampleRate: try value("sr", default: 44100),
            channels: try value("ch", default: 2),
            bytesPerChannel: try value("ss", default: 16) / 8
        )
    }
}

/// Volume conversions between percent (0–100) and AirPlay's dBFS scale.
internal enum AirPlayVolume {
    static let dbfsMin = -30.0
    static let dbfsMax = 0.0
    static let muted = -144.0

    static func dbfs(fromPercent level: Double) -> Double {
        if abs(level) < 1e-9 { return muted }
        return dbfsMin + (level / 100.0) * (dbfsMax - dbfsMin)
    }

    static func percent(fromDBFS level: Double) -> Double {
        if level < dbfsMin { return 0 }
        return (level - dbfsMin) / (dbfsMax - dbfsMin) * 100.0
    }
}

/// DMAP tag encoding used by RAOP text metadata.
internal enum DMAPTag {
    static func string(_ name: String, _ value: String) -> Data {
        raw(name, Data(value.utf8))
    }

    static func container(_ name: String, _ payload: Data) -> Data {
        raw(name, payload)
    }

    static func raw(_ name: String, _ payload: Data) -> Data {
        var data = Data(name.utf8)
        data.appendUInt32BE(UInt32(payload.count))
        data.append(payload)
        return data
    }

    static func metadata(_ metadata: MediaMetadata) -> Data {
        var payload = Data()
        if let title = metadata.title { payload.append(string("minm", title)) }
        if let album = metadata.album { payload.append(string("asal", album)) }
        if let artist = metadata.artist { payload.append(string("asar", artist)) }
        return container("mlit", payload)
    }
}

extension Data {
    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        appendUInt16BE(UInt16(value >> 16))
        appendUInt16BE(UInt16(value & 0xFFFF))
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) << 8 | UInt16(self[base + 1])
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        UInt32(readUInt16BE(at: offset)) << 16 | UInt32(readUInt16BE(at: offset + 2))
    }
}
