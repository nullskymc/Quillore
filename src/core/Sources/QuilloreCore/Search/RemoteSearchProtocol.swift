import Foundation

public enum JSONRPCID: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid JSON-RPC id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }
}

public struct JSONRPCRequest<Params: Codable & Sendable>: Codable, Sendable {
    public var jsonrpc: String
    public var id: JSONRPCID?
    public var method: String
    public var params: Params?

    public init(jsonrpc: String = "2.0", id: JSONRPCID? = nil, method: String, params: Params? = nil) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JSONRPCErrorObject: Codable, Equatable, Sendable {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public struct JSONRPCResponse<Result: Codable & Sendable>: Codable, Sendable {
    public var jsonrpc: String
    public var id: JSONRPCID?
    public var result: Result?
    public var error: JSONRPCErrorObject?

    public init(jsonrpc: String = "2.0", id: JSONRPCID? = nil, result: Result? = nil, error: JSONRPCErrorObject? = nil) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.result = result
        self.error = error
    }
}

public struct RemoteSearchParams: Codable, Equatable, Sendable {
    public var query: String
    public var mode: SearchMode?
    public var top: Int?
    public var collection: String?
    public var tag: String?
    public var year: String?

    public init(
        query: String,
        mode: SearchMode? = nil,
        top: Int? = nil,
        collection: String? = nil,
        tag: String? = nil,
        year: String? = nil
    ) {
        self.query = query
        self.mode = mode
        self.top = top
        self.collection = collection
        self.tag = tag
        self.year = year
    }
}

public struct RemoteSearchResult: Codable, Equatable, Sendable {
    public var query: String
    public var mode: String
    public var tookMs: Int
    public var results: [SearchHit]
    public var warning: String?

    private enum CodingKeys: String, CodingKey {
        case query
        case mode
        case tookMs = "took_ms"
        case results
        case warning
    }

    public init(query: String, mode: String, tookMs: Int, results: [SearchHit], warning: String? = nil) {
        self.query = query
        self.mode = mode
        self.tookMs = tookMs
        self.results = results
        self.warning = warning
    }

    public init(response: SearchResponse, warning: String?) {
        self.query = response.query
        self.mode = response.mode
        self.tookMs = response.tookMs
        self.results = response.results
        self.warning = warning
    }

    public var searchResponse: SearchResponse {
        SearchResponse(query: query, mode: mode, tookMs: tookMs, results: results)
    }
}

public struct RemoteSearchHealthz: Codable, Equatable, Sendable {
    public var status: String
    public var version: String
    public var modelLoaded: Bool
    public var matrixLoaded: Bool
    public var idleSeconds: Int

    private enum CodingKeys: String, CodingKey {
        case status
        case version
        case modelLoaded = "model_loaded"
        case matrixLoaded = "matrix_loaded"
        case idleSeconds = "idle_seconds"
    }

    public init(
        status: String = "ok",
        version: String,
        modelLoaded: Bool,
        matrixLoaded: Bool,
        idleSeconds: Int
    ) {
        self.status = status
        self.version = version
        self.modelLoaded = modelLoaded
        self.matrixLoaded = matrixLoaded
        self.idleSeconds = idleSeconds
    }
}
