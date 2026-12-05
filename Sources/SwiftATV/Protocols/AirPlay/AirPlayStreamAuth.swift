import Foundation

/// Source of HAP-derived session keys after AirPlay pair-verify.
internal protocol AirPlayKeyDeriver: Sendable {
    func deriveKeys(salt: String, outputInfo: String, inputInfo: String) throws(ATVError) -> (
        outputKey: Data, inputKey: Data
    )
}

extension HAPPairVerifyHandler: AirPlayKeyDeriver {}

/// Pair-verify for streaming sessions, after pyatv's `protocols/airplay/auth`.
internal enum AirPlayStreamAuth {
    static let transientPIN = "3939"
    static let transientFlag: UInt8 = 0x10

    /// Credentials pyatv's `extract_credentials` would choose, then AirPlay and Companion HAP
    /// credentials as the MRP tunnel uses them: tvOS accepts a Companion pairing for AirPlay.
    static func credentials(for service: ServiceInfo, settings: ATVSettings) throws(ATVError) -> HAPCredentials {
        let serialized =
            settings.credentials(for: service.protocol) ?? service.credentials
            ?? settings.credentials(for: .airPlay) ?? settings.credentials(for: .companion)
        if let serialized, !serialized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                return try HAPCredentials.parse(serialized)
            } catch {
                throw ATVError.invalidCredentials("Invalid \(service.protocol) credentials: \(error)")
            }
        }
        let features = AirPlaySupport.property(service.properties, keys: ["features", "ft"])
        let flags = (try? AirPlayFeatureFlags.parse(features)) ?? []
        if flags.contains(.supportsSystemPairing) || flags.contains(.supportsCoreUtilsPairingAndEncryption) {
            return .transient
        }
        return .none
    }

    /// Runs pair-verify and returns a key deriver, or `nil` when the receiver needs no verification.
    static func verify(
        _ credentials: HAPCredentials,
        rtsp: RTSPSession
    ) async throws(ATVError) -> (any AirPlayKeyDeriver)? {
        switch credentials.authenticationType {
        case .null:
            return nil
        case nil:
            throw ATVError.invalidCredentials("Unrecognized AirPlay credential layout")
        case .legacy:
            throw ATVError.notSupported("Legacy AirPlay credentials are not supported for streaming")
        case .hap:
            return try await hapVerify(credentials, rtsp: rtsp)
        case .transient:
            return try await transientVerify(rtsp: rtsp)
        }
    }

    /// Pair-verify, then switch the connection to the HAP control-channel encryption.
    static func verifyConnection(
        _ credentials: HAPCredentials,
        rtsp: RTSPSession
    ) async throws(ATVError) -> (any AirPlayKeyDeriver)? {
        guard let verifier = try await verify(credentials, rtsp: rtsp) else {
            return nil
        }
        let keys = try verifier.deriveKeys(
            salt: "Control-Salt",
            outputInfo: "Control-Write-Encryption-Key",
            inputInfo: "Control-Read-Encryption-Key"
        )
        rtsp.enableEncryption(outputKey: keys.outputKey, inputKey: keys.inputKey)
        return verifier
    }

    static func authHeaders(hkp: Int) -> [String: String] {
        [
            "Connection": "keep-alive",
            "X-Apple-HKP": "\(hkp)",
            "Content-Type": "application/octet-stream",
        ]
    }

    static func transientM1() -> Data {
        TLV8.encode([
            TLV8.Entry(tag: .method, value: 0),
            TLV8.Entry(tag: .state, value: 1),
            TLV8.Entry(tag: .flags, value: transientFlag),
        ])
    }

    private static func hapVerify(
        _ credentials: HAPCredentials,
        rtsp: RTSPSession
    ) async throws(ATVError) -> HAPPairVerifyHandler {
        let verifier = HAPPairVerifyHandler(credentials: credentials)
        let headers = authHeaders(hkp: 3)
        let first = try await rtsp.http("POST", path: "/pair-verify", headers: headers, body: try verifier.step1())
        let second = try await rtsp.http(
            "POST",
            path: "/pair-verify",
            headers: headers,
            body: try verifier.step2(first.body)
        )
        if !second.body.isEmpty {
            try MRPProtocolHandler.validatePairVerifyFinalResponse(second.body)
        }
        return verifier
    }

    private static func transientVerify(rtsp: RTSPSession) async throws(ATVError) -> AirPlayTransientKeys {
        let headers = authHeaders(hkp: 4)
        _ = try await rtsp.http("POST", path: "/pair-pin-start", headers: headers)
        let m2 = try await rtsp.http("POST", path: "/pair-setup", headers: headers, body: transientM1())
        let tlv = try TLV8.decodeStrict(m2.body)
        guard let salt = tlv[TLVTag.salt.rawValue], let serverKey = tlv[TLVTag.publicKey.rawValue] else {
            throw ATVError.authenticationFailed("Transient pair-setup M2 is missing salt or public key")
        }
        var client = SRPClient()
        let (proof, sessionK) = try client.processChallenge(salt: salt, serverPublicB: serverKey, pin: transientPIN)
        let m3 = TLV8.encode([
            TLV8.Entry(tag: .state, value: 3),
            TLV8.Entry(tag: .publicKey, data: client.publicKeyA),
            TLV8.Entry(tag: .proof, data: proof),
        ])
        let m4 = try await rtsp.http("POST", path: "/pair-setup", headers: headers, body: m3)
        if let serverProof = TLV8.decode(m4.body)[TLVTag.proof.rawValue] {
            try client.verifyServerProof(serverProof)
        }
        return AirPlayTransientKeys(sharedSecret: sessionK)
    }
}

/// Keys derived from the SRP session key of a transient (PIN 3939) pair-setup.
internal struct AirPlayTransientKeys: AirPlayKeyDeriver {
    let sharedSecret: Data

    func deriveKeys(salt: String, outputInfo: String, inputInfo: String) throws(ATVError) -> (
        outputKey: Data, inputKey: Data
    ) {
        (
            hkdfExpand(salt: salt, info: outputInfo, sharedSecret: sharedSecret),
            hkdfExpand(salt: salt, info: inputInfo, sharedSecret: sharedSecret)
        )
    }
}
