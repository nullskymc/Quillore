import CryptoKit
import Foundation

/// AWS Signature Version 4. The secret is an argument; this type embeds no credentials.
public enum AWSSigV4 {
    public struct Input: Sendable {
        public var method: String
        public var canonicalURI: String
        public var canonicalQuery: String
        public var headers: [String: String]
        public var payloadHash: String
        public var region: String
        public var service: String
        public var accessKeyID: String
        public var secretAccessKey: String
        public var date: Date

        public init(
            method: String,
            canonicalURI: String,
            canonicalQuery: String,
            headers: [String: String],
            payloadHash: String,
            region: String,
            service: String,
            accessKeyID: String,
            secretAccessKey: String,
            date: Date
        ) {
            self.method = method
            self.canonicalURI = canonicalURI
            self.canonicalQuery = canonicalQuery
            self.headers = headers
            self.payloadHash = payloadHash
            self.region = region
            self.service = service
            self.accessKeyID = accessKeyID
            self.secretAccessKey = secretAccessKey
            self.date = date
        }
    }

    public struct Output: Sendable, Equatable {
        public var canonicalRequest: String
        public var stringToSign: String
        public var signature: String
        public var authorization: String
        public var amzDate: String
        public var credentialScope: String

        public init(
            canonicalRequest: String,
            stringToSign: String,
            signature: String,
            authorization: String,
            amzDate: String,
            credentialScope: String
        ) {
            self.canonicalRequest = canonicalRequest
            self.stringToSign = stringToSign
            self.signature = signature
            self.authorization = authorization
            self.amzDate = amzDate
            self.credentialScope = credentialScope
        }
    }

    public static let emptyPayloadHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    public static func sign(_ input: Input) -> Output {
        let stamp = SyncTime.amzTimestamp(input.date)
        var headers: [String: String] = [:]
        for (name, value) in input.headers {
            headers[name.lowercased()] = collapse(value)
        }
        headers["x-amz-date"] = stamp.full

        let signedNames = headers.keys.sorted()
        var canonicalHeaders = ""
        for name in signedNames {
            canonicalHeaders += "\(name):\(headers[name] ?? "")\n"
        }
        let signedHeaderList = signedNames.joined(separator: ";")
        let canonicalRequest = "\(input.method.uppercased())\n\(input.canonicalURI)\n\(input.canonicalQuery)\n\(canonicalHeaders)\n\(signedHeaderList)\n\(input.payloadHash)"
        let scope = "\(stamp.day)/\(input.region)/\(input.service)/aws4_request"
        let stringToSign = "AWS4-HMAC-SHA256\n\(stamp.full)\n\(scope)\n\(sha256Hex(Data(canonicalRequest.utf8)))"
        let signingKey = derivedKey(
            secret: input.secretAccessKey,
            day: stamp.day,
            region: input.region,
            service: input.service
        )
        let signature = hmacSHA256(key: signingKey, data: Data(stringToSign.utf8)).map { String(format: "%02x", $0) }.joined()
        let authorization = "AWS4-HMAC-SHA256 Credential=\(input.accessKeyID)/\(scope), SignedHeaders=\(signedHeaderList), Signature=\(signature)"
        return Output(
            canonicalRequest: canonicalRequest,
            stringToSign: stringToSign,
            signature: signature,
            authorization: authorization,
            amzDate: stamp.full,
            credentialScope: scope
        )
    }

    public static func encodeURI(_ value: String, encodeSlash: Bool) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        var encoded = ""
        for byte in value.utf8 {
            if unreserved.contains(byte) || (!encodeSlash && byte == UInt8(ascii: "/")) {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append(String(format: "%%%02X", byte))
            }
        }
        return encoded
    }

    public static func canonicalQuery(_ items: [(String, String)]) -> String {
        items
            .map { (encodeURI($0.0, encodeSlash: true), encodeURI($0.1, encodeSlash: true)) }
            .sorted { lhs, rhs in
                if lhs.0 == rhs.0 { return lhs.1 < rhs.1 }
                return lhs.0 < rhs.0
            }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
    }

    private static func collapse(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, data: Data) -> Data {
        let symmetric = SymmetricKey(data: key)
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: symmetric))
    }

    private static func derivedKey(secret: String, day: String, region: String, service: String) -> Data {
        let secretKey = Data("AWS4\(secret)".utf8)
        let dateKey = hmacSHA256(key: secretKey, data: Data(day.utf8))
        let regionKey = hmacSHA256(key: dateKey, data: Data(region.utf8))
        let serviceKey = hmacSHA256(key: regionKey, data: Data(service.utf8))
        return hmacSHA256(key: serviceKey, data: Data("aws4_request".utf8))
    }
}
