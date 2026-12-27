import ApelinCore
import CryptoKit
import Foundation

/// A profile's approval fingerprint, shared by the agent and privileged host.
/// Approval events retain this digest, never the profile's environment values.
public enum ExternalProfileDigest {
    public static func digest(_ external: JSONValue) throws -> String {
        let object = try JSONSerialization.jsonObject(with: JSONCoding.encode(external))
        return try digest(object: object)
    }

    /// Also accepts the dictionary returned by Foundation's manifest reader.
    public static func digest(object: Any) throws -> String {
        guard object is [String: Any], JSONSerialization.isValidJSONObject(object) else {
            throw ApelinError(.badRequest, "an external build profile must be a JSON object")
        }
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
