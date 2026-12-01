import CryptoKit
import Foundation
import Security

public enum BetaLeaseError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidInstallationProof
    case malformedToken
    case unsupportedHeader
    case unknownSigningKey
    case invalidSignature
    case unsupportedClaims
    case activationMismatch
    case installationMismatch
    case requestMismatch
    case staleRevision
    case updateRequired(minimumBuild: UInt64)
    case invalidLeaseWindow
    case clockRequiresOnlineValidation
    case notYetValid
    case expired
}

/// A local installation whose private key answered a fresh, local challenge.
public struct BetaLeaseInstallation: Sendable {
    public let thumbprint: String

    private init(thumbprint: String) {
        self.thumbprint = thumbprint
    }

    /// The signing owner returns a raw, 64-byte P-256 signature. In production
    /// the owner should hold the key in the local Keychain or Secure Enclave.
    public static func prove(publicKey: Data, sign: (Data) async throws -> Data) async throws -> Self {
        guard publicKey.count == 65, publicKey.first == 4,
              let key = try? P256.Signing.PublicKey(x963Representation: publicKey)
        else {
            throw BetaLeaseError.invalidInstallationProof
        }
        var nonce = [UInt8](repeating: 0, count: 32)
        let result = nonce.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, baseAddress)
        }
        guard result == errSecSuccess else { throw BetaLeaseError.invalidInstallationProof }

        var challenge = Data("droidally-beta-local-possession-v1\n".utf8)
        challenge.append(contentsOf: nonce)
        let signature = try await sign(challenge)
        guard signature.count == 64,
              let proof = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(proof, for: challenge)
        else {
            throw BetaLeaseError.invalidInstallationProof
        }
        return Self(thumbprint: encodeBase64URL(Data(SHA256.hash(data: publicKey))))
    }
}

public struct BetaLeaseClock: Sendable {
    public struct CurrentBootAnchor: Sendable {
        public let serverTime: UInt64
        public let monotonicAtServerTime: UInt64
        public let monotonicNow: UInt64

        /// Monotonic values are seconds from the same boot and time source.
        public init(serverTime: UInt64, monotonicAtServerTime: UInt64, monotonicNow: UInt64) {
            self.serverTime = serverTime
            self.monotonicAtServerTime = monotonicAtServerTime
            self.monotonicNow = monotonicNow
        }
    }

    public static let rebootRollbackToleranceSeconds: UInt64 = 60
    public let wallTime: UInt64
    public let persistedServerTime: UInt64?
    public let currentBootAnchor: CurrentBootAnchor?

    /// A fresh authenticated server-time anchor can bootstrap the clock.
    /// On subsequent boots an offline caller needs its durable high-water mark.
    public init(wallTime: UInt64, persistedServerTime: UInt64?, currentBootAnchor: CurrentBootAnchor? = nil) {
        self.wallTime = wallTime
        self.persistedServerTime = persistedServerTime
        self.currentBootAnchor = currentBootAnchor
    }

    fileprivate func effectiveTime() throws -> UInt64 {
        let highWater = persistedServerTime ?? 0
        guard highWater <= maximumJSONInteger else { throw BetaLeaseError.clockRequiresOnlineValidation }

        if let anchor = currentBootAnchor {
            guard anchor.serverTime > 0, anchor.monotonicNow >= anchor.monotonicAtServerTime else {
                throw BetaLeaseError.clockRequiresOnlineValidation
            }
            let elapsed = anchor.monotonicNow - anchor.monotonicAtServerTime
            let (projected, overflow) = anchor.serverTime.addingReportingOverflow(elapsed)
            guard !overflow, projected <= maximumJSONInteger else {
                throw BetaLeaseError.clockRequiresOnlineValidation
            }
            return max(projected, highWater)
        }

        guard highWater > 0, wallTime <= maximumJSONInteger else {
            throw BetaLeaseError.clockRequiresOnlineValidation
        }
        if wallTime < highWater, highWater - wallTime > Self.rebootRollbackToleranceSeconds {
            throw BetaLeaseError.clockRequiresOnlineValidation
        }
        return max(wallTime, highWater)
    }
}

public struct VerifiedBetaLease: Sendable {
    public let signingKeyID: String
    public let activationID: String
    public let tokenID: String
    public let installationThumbprint: String
    public let issuedAt: UInt64
    public let expiresAt: UInt64
    public let betaEndsAt: UInt64
    public let revision: UInt64
    public let minimumBuild: UInt64
}

public enum BetaAccessDecision: String, Equatable, Sendable {
    case betaEnded = "beta_ended"
    case revoked
    case updateRequired = "update_required"
}

public struct VerifiedBetaAccessDecision: Sendable {
    public let signingKeyID: String
    public let activationID: String
    public let installationThumbprint: String
    public let requestID: String
    public let decision: BetaAccessDecision
    public let issuedAt: UInt64
    public let revision: UInt64
}

public struct BetaLeaseVerifier: Sendable {
    public static let maximumCompactBytes = 4_096
    public static let maximumLeaseSeconds: UInt64 = 604_800

    private let issuer: String
    private let signingKeys: [String: Curve25519.Signing.PublicKey]
    private static let headerFields: Set<String> = ["typ", "alg", "kid"]
    private static let leaseFields: Set<String> = [
        "v", "iss", "aud", "channel", "sub", "jti", "installation", "iat", "nbf",
        "exp", "beta_ends_at", "revision", "min_build",
    ]
    private static let decisionFields: Set<String> = [
        "v", "iss", "aud", "sub", "installation", "request_id", "decision", "revision", "iat",
    ]

    /// Configure the expected HTTPS origin and a key ring from the signed app.
    /// The token cannot supply a new verification key or verification URL.
    public init(issuer: String, signingKeys: [String: Data]) throws {
        guard let origin = URLComponents(string: issuer), origin.url != nil,
              origin.scheme == "https", let host = origin.host, !host.isEmpty,
              origin.user == nil, origin.password == nil, origin.path.isEmpty,
              origin.query == nil, origin.fragment == nil, !signingKeys.isEmpty
        else {
            throw BetaLeaseError.invalidConfiguration
        }
        var keys: [String: Curve25519.Signing.PublicKey] = [:]
        for (id, rawKey) in signingKeys {
            guard Self.keyIDIsValid(id), rawKey.count == 32,
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
            else {
                throw BetaLeaseError.invalidConfiguration
            }
            keys[id] = key
        }
        self.issuer = issuer
        self.signingKeys = keys
    }

    /// A prior authenticated denial can advance the persisted minimum revision
    /// beyond that of a cached grant. Supply the stored floor on every check.
    public func verify(
        _ compact: String,
        activationID: String,
        installation: BetaLeaseInstallation,
        build: UInt64,
        minimumRevision: UInt64,
        clock: BetaLeaseClock
    ) throws -> VerifiedBetaLease {
        let (lease, keyID) = try verifiedObject(compact, type: "droidally-beta-lease+jwt")
        guard Set(lease.keys) == Self.leaseFields,
              lease["channel"] == .string("beta"),
              case let .string(tokenID)? = lease["jti"], (22...43).contains(tokenID.utf8.count),
              let tokenBytes = decodeBase64URL(tokenID), (16...32).contains(tokenBytes.count),
              case let .integer(notBefore)? = lease["nbf"],
              case let .integer(expiresAt)? = lease["exp"],
              case let .integer(betaEndsAt)? = lease["beta_ends_at"],
              case let .integer(minimumBuild)? = lease["min_build"]
        else {
            throw BetaLeaseError.unsupportedClaims
        }
        let subject = try verifySubject(
            lease, activationID: activationID, installation: installation, minimumRevision: minimumRevision
        )
        guard build >= minimumBuild else { throw BetaLeaseError.updateRequired(minimumBuild: minimumBuild) }
        guard subject.issuedAt == notBefore, subject.issuedAt < expiresAt,
              expiresAt - subject.issuedAt <= Self.maximumLeaseSeconds, expiresAt <= betaEndsAt
        else {
            throw BetaLeaseError.invalidLeaseWindow
        }
        let now = try clock.effectiveTime()
        guard now >= notBefore else { throw BetaLeaseError.notYetValid }
        guard now < expiresAt else { throw BetaLeaseError.expired }
        return VerifiedBetaLease(
            signingKeyID: keyID, activationID: activationID, tokenID: tokenID,
            installationThumbprint: installation.thumbprint, issuedAt: subject.issuedAt, expiresAt: expiresAt,
            betaEndsAt: betaEndsAt, revision: subject.revision, minimumBuild: minimumBuild
        )
    }

    /// A denial is meaningful only for the authenticated request that produced
    /// it. The caller durably records the result before changing admission.
    public func verifyDecision(
        _ compact: String,
        activationID: String,
        installation: BetaLeaseInstallation,
        requestID: String,
        minimumRevision: UInt64,
        clock: BetaLeaseClock
    ) throws -> VerifiedBetaAccessDecision {
        let (claims, keyID) = try verifiedObject(compact, type: "droidally-access-status+jwt")
        guard Set(claims.keys) == Self.decisionFields,
              case let .string(signedRequestID)? = claims["request_id"], isCanonicalBetaRequestID(signedRequestID),
              case let .string(rawDecision)? = claims["decision"],
              let decision = BetaAccessDecision(rawValue: rawDecision)
        else {
            throw BetaLeaseError.unsupportedClaims
        }
        let subject = try verifySubject(
            claims, activationID: activationID, installation: installation, minimumRevision: minimumRevision
        )
        guard signedRequestID == requestID else { throw BetaLeaseError.requestMismatch }
        guard try clock.effectiveTime() >= subject.issuedAt else { throw BetaLeaseError.notYetValid }
        return VerifiedBetaAccessDecision(
            signingKeyID: keyID, activationID: activationID, installationThumbprint: installation.thumbprint,
            requestID: requestID, decision: decision, issuedAt: subject.issuedAt, revision: subject.revision
        )
    }

    private func verifiedObject(
        _ compact: String, type: String
    ) throws -> (claims: [String: BetaAccessJSONObject.Value], keyID: String) {
        guard compact.utf8.prefix(Self.maximumCompactBytes + 1).count <= Self.maximumCompactBytes else {
            throw BetaLeaseError.malformedToken
        }
        let segments = compact.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3,
              let headerBytes = decodeBase64URL(String(segments[0])),
              let payloadBytes = decodeBase64URL(String(segments[1])),
              let signature = decodeBase64URL(String(segments[2])), signature.count == 64
        else {
            throw BetaLeaseError.malformedToken
        }

        let header = try BetaAccessJSONObject.parse(headerBytes)
        guard Set(header.keys) == Self.headerFields,
              header["typ"] == .string(type),
              header["alg"] == .string("Ed25519"),
              case let .string(keyID)? = header["kid"], Self.keyIDIsValid(keyID)
        else {
            throw BetaLeaseError.unsupportedHeader
        }
        guard let signingKey = signingKeys[keyID] else { throw BetaLeaseError.unknownSigningKey }
        let signingInput = Data("\(segments[0]).\(segments[1])".utf8)
        guard signingKey.isValidSignature(signature, for: signingInput) else {
            throw BetaLeaseError.invalidSignature
        }

        return (try BetaAccessJSONObject.parse(payloadBytes), keyID)
    }

    private func verifySubject(
        _ claims: [String: BetaAccessJSONObject.Value], activationID: String,
        installation: BetaLeaseInstallation, minimumRevision: UInt64
    ) throws -> (issuedAt: UInt64, revision: UInt64) {
        guard claims["v"] == .integer(1), claims["iss"] == .string(issuer),
              claims["aud"] == .string("droidally-desktop"),
              case let .string(subject)? = claims["sub"], subject.utf8.count == 22,
              decodeBase64URL(subject)?.count == 16,
              case let .string(thumbprint)? = claims["installation"], thumbprint.utf8.count == 43,
              decodeBase64URL(thumbprint)?.count == 32,
              case let .integer(issuedAt)? = claims["iat"], issuedAt > 0,
              case let .integer(revision)? = claims["revision"]
        else {
            throw BetaLeaseError.unsupportedClaims
        }

        guard subject == activationID else { throw BetaLeaseError.activationMismatch }
        guard thumbprint == installation.thumbprint else { throw BetaLeaseError.installationMismatch }
        guard revision >= minimumRevision else { throw BetaLeaseError.staleRevision }
        return (issuedAt, revision)
    }

    private static func keyIDIsValid(_ value: String) -> Bool {
        let bytes = value.utf8
        return (1...64).contains(bytes.count) && bytes.allSatisfy(isBase64URLCharacter)
    }
}

private let maximumJSONInteger: UInt64 = 9_007_199_254_740_991

private func isBase64URLCharacter(_ byte: UInt8) -> Bool {
    switch byte {
    case 45, 48...57, 65...90, 95, 97...122: return true
    default: return false
    }
}

func encodeBase64URL(_ bytes: Data) -> String {
    bytes.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func decodeBase64URL(_ value: String) -> Data? {
    let bytes = value.utf8
    guard !bytes.isEmpty, bytes.count % 4 != 1, bytes.allSatisfy(isBase64URLCharacter) else {
        return nil
    }
    let padding = String(repeating: "=", count: (4 - bytes.count % 4) % 4)
    let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    guard let decoded = Data(base64Encoded: base64 + padding), encodeBase64URL(decoded) == value else {
        return nil
    }
    return decoded
}

func isCanonicalBetaRequestID(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard bytes.count == 36, bytes[14] == 52, [56, 57, 97, 98].contains(bytes[19]),
          let uuid = UUID(uuidString: value)
    else {
        return false
    }
    return uuid.uuidString.lowercased() == value
}

/// Version 1 contains a flat object with string and unsigned integer values.
/// Foundation handles JSON string decoding. The field walk rejects ambiguity
/// before it can be lost in a dictionary, including duplicate escaped keys.
struct BetaAccessJSONObject {
    enum Value: Encodable, Equatable, Sendable {
        case string(String)
        case integer(UInt64)

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .string(value): try container.encode(value)
            case let .integer(value): try container.encode(value)
            }
        }
    }

    private let bytes: [UInt8]
    private var offset = 0

    static func parse(_ data: Data) throws -> [String: Value] {
        var reader = Self(bytes: Array(data))
        return try reader.object()
    }

    private mutating func object() throws -> [String: Value] {
        guard consume(123) else { throw BetaLeaseError.malformedToken } // {
        var fields: [String: Value] = [:]
        if !consume(125) { // }
            repeat {
                let key = try string()
                guard consume(58) else { throw BetaLeaseError.malformedToken } // :
                let value: Value
                if peek == 34 {
                    value = .string(try string())
                } else {
                    value = .integer(try integer())
                }
                guard fields.updateValue(value, forKey: key) == nil else {
                    throw BetaLeaseError.malformedToken
                }
            } while consume(44) // ,
            guard consume(125) else { throw BetaLeaseError.malformedToken }
        }
        guard peek == nil else { throw BetaLeaseError.malformedToken }
        return fields
    }

    private mutating func string() throws -> String {
        guard peek == 34 else { throw BetaLeaseError.malformedToken }
        let start = offset
        offset += 1
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if byte == 34 {
                guard let value = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<offset])) else {
                    throw BetaLeaseError.malformedToken
                }
                return value
            }
            if byte == 92 { // Backslash escapes the next byte.
                guard offset < bytes.count else { throw BetaLeaseError.malformedToken }
                offset += 1
            }
        }
        throw BetaLeaseError.malformedToken
    }

    private mutating func integer() throws -> UInt64 {
        let start = offset
        while offset < bytes.count, (48...57).contains(bytes[offset]) {
            offset += 1
        }
        guard offset > start, offset - start <= 16,
              bytes[start] != 48 || offset - start == 1,
              let value = UInt64(String(decoding: bytes[start..<offset], as: UTF8.self)),
              value <= maximumJSONInteger
        else {
            throw BetaLeaseError.malformedToken
        }
        return value
    }

    private var peek: UInt8? {
        mutating get {
            while offset < bytes.count {
                switch bytes[offset] {
                case 9, 10, 13, 32: offset += 1
                default: return bytes[offset]
                }
            }
            return nil
        }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        offset += 1
        return true
    }
}
