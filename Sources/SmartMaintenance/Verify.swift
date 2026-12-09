// Checking a command before it runs (CLIENT-API.md §7): known key, valid Ed25519 signature, matching params hash,
// this installation, not expired. Same rules and reasons as the other SDKs.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public struct SmCheck {
    public let ok: Bool
    /// UNKNOWN_KEY, BAD_SIGNATURE, BAD_PARAMS_HASH, WRONG_INSTALLATION, EXPIRED, BAD_PARAMS
    public let reason: String?
    public let params: [String: JSON]
}

public final class SmVerifier {
    /// keyId → raw 32-byte Ed25519 public key
    private var keys: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return keys.isEmpty }

    /// From `GET /keys`: `[{keyId, alg: "Ed25519", publicKey: base64 SPKI DER, use}]`.
    public func load(_ list: [JSON]) {
        lock.lock(); defer { lock.unlock() }
        keys = [:]
        for k in list {
            guard k["alg"]?.string == "Ed25519", let id = k["keyId"]?.string, let pk = k["publicKey"]?.string,
                  let der = Data(base64Encoded: pk), der.count >= 32 else { continue }
            keys[id] = der.suffix(32) // SPKI: the key is the last 32 bytes
        }
    }

    public static func canonical(_ c: [String: JSON]) -> String {
        JSON.array(["commandId", "installationId", "sessionId", "type", "paramsHash", "issuedAt", "expiresAt", "nonce", "keyId"]
            .map { c[$0] ?? .null }).stringify()
    }

    public func check(_ c: [String: JSON], installationId: String, now: Date = Date()) -> SmCheck {
        lock.lock()
        let key = c["keyId"]?.string.flatMap { keys[$0] }
        lock.unlock()
        guard let raw = key else { return SmCheck(ok: false, reason: "UNKNOWN_KEY", params: [:]) }
        guard let sig = base64url(c["signature"]?.string ?? ""), sig.count == 64,
              let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              pub.isValidSignature(sig, for: Data(SmVerifier.canonical(c).utf8)) else {
            return SmCheck(ok: false, reason: "BAD_SIGNATURE", params: [:])
        }
        let paramsJson = c["paramsJson"]?.string ?? ""
        if sha256Hex(Data(paramsJson.utf8)) != c["paramsHash"]?.string { return SmCheck(ok: false, reason: "BAD_PARAMS_HASH", params: [:]) }
        if c["installationId"]?.string != installationId { return SmCheck(ok: false, reason: "WRONG_INSTALLATION", params: [:]) }
        guard let exp = parseIso(c["expiresAt"]?.string), exp > now else { return SmCheck(ok: false, reason: "EXPIRED", params: [:]) }
        if paramsJson.isEmpty { return SmCheck(ok: true, reason: nil, params: [:]) }
        guard let p = try? JSON.parse(paramsJson), let o = p.object else { return SmCheck(ok: false, reason: "BAD_PARAMS", params: [:]) }
        return SmCheck(ok: true, reason: nil, params: o)
    }
}

func base64url(_ s: String) -> Data? {
    var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while t.hasSuffix("=") { t.removeLast() }
    while t.count % 4 != 0 { t += "=" }
    return Data(base64Encoded: t)
}

func sha256Hex(_ d: Data) -> String {
    SHA256.hash(data: d).map { b in
        let h = String(b, radix: 16)
        return h.count == 1 ? "0" + h : h
    }.joined()
}
