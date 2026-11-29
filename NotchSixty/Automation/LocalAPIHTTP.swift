import CryptoKit
import Foundation

// E16 S4 (behind `e16.local-api`): the wire formats of the local API. A small HTTP/1.1 request parser (GET and POST only,
// 16 KB requests, no chunked bodies), the response writer and RFC 6455 websocket framing. Pure value code: no sockets,
// no audio, nothing realtime. Written from RFC 9112 and RFC 6455.

struct LocalAPIRequest: Equatable, Sendable {
    var method: String
    /// The path without the query string.
    var path: String
    var query: String?
    /// Header names are lower-cased.
    var headers: [String: String]
    var body: Data

    var bearerToken: String? {
        guard let value = headers["authorization"] else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1]).trimmingCharacters(in: .whitespaces)
    }

    var wantsClose: Bool { headers["connection"]?.lowercased().contains("close") == true }

    var isWebSocketUpgrade: Bool {
        headers["upgrade"]?.lowercased() == "websocket" && headers["connection"]?.lowercased().contains("upgrade") == true
    }
}

struct LocalAPIHTTPError: Error, Equatable, Sendable {
    var status: Int
    var message: String
}

enum LocalAPIHTTPParser {
    static let maxRequestBytes = 16 * 1024
    static let maxHeaderLines = 40
    static let maxLineBytes = 4096

    enum Result: Equatable {
        case needMore
        /// A full request and how many bytes of the buffer it used.
        case request(LocalAPIRequest, consumed: Int)
        case failure(LocalAPIHTTPError)
    }

    static func parse(_ data: Data) -> Result {
        let terminator = Data([13, 10, 13, 10])
        guard let end = data.range(of: terminator) else {
            return data.count > maxRequestBytes ? .failure(.init(status: 431, message: "Request headers are too large.")) : .needMore
        }
        let headEnd = end.lowerBound - data.startIndex
        if headEnd + 4 > maxRequestBytes { return .failure(.init(status: 431, message: "Request headers are too large.")) }
        guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else {
            return .failure(.init(status: 400, message: "Request headers are not valid text."))
        }
        let lines = head.components(separatedBy: "\r\n")
        if lines.count - 1 > maxHeaderLines { return .failure(.init(status: 431, message: "Too many headers.")) }
        if lines.contains(where: { $0.utf8.count > maxLineBytes }) {
            return .failure(.init(status: 431, message: "A header line is too long."))
        }
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else {
            return .failure(.init(status: 400, message: "Malformed request line."))
        }
        let method = String(requestLine[0])
        guard method == "GET" || method == "POST" else {
            return .failure(.init(status: 405, message: "Only GET and POST are supported."))
        }
        let target = String(requestLine[1])
        guard target.hasPrefix("/") else { return .failure(.init(status: 400, message: "Malformed request target.")) }
        var path = target
        var query: String?
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            query = String(target[target.index(after: mark)...])
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                return .failure(.init(status: 400, message: "Malformed header."))
            }
            let name = line[..<colon].lowercased()
            if name.contains(" ") { return .failure(.init(status: 400, message: "Malformed header.")) }
            if headers[name] != nil, name == "content-length" {
                return .failure(.init(status: 400, message: "Duplicate Content-Length."))
            }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil {
            return .failure(.init(status: 501, message: "Chunked and other transfer encodings are not supported."))
        }
        var length = 0
        if let raw = headers["content-length"] {
            guard let value = Int(raw), value >= 0 else { return .failure(.init(status: 400, message: "Bad Content-Length.")) }
            length = value
        }
        if method == "GET", length > 0 { return .failure(.init(status: 400, message: "GET must not have a body.")) }
        let bodyStart = headEnd + 4
        if bodyStart + length > maxRequestBytes { return .failure(.init(status: 413, message: "Request is larger than 16 KB.")) }
        guard data.count >= bodyStart + length else { return .needMore }
        let body = length == 0 ? Data() : Data(data[(data.startIndex + bodyStart)..<(data.startIndex + bodyStart + length)])
        return .request(
            LocalAPIRequest(method: method, path: path, query: query, headers: headers, body: body),
            consumed: bodyStart + length)
    }
}

struct LocalAPIResponse: Equatable, Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static let versionHeader = "X-NotchSixty-API"
    static let version = "v1"

    static func reason(_ status: Int) -> String {
        switch status {
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }

    /// A JSON body with the API version in it, as every response carries (docs/LOCAL_API.md).
    static func json(_ status: Int, _ fields: [String: Any]) -> LocalAPIResponse {
        var object = fields
        object["api"] = version
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return LocalAPIResponse(status: status, headers: ["Content-Type": "application/json"], body: body)
    }

    static func error(_ status: Int, code: String, message: String, headers: [String: String] = [:]) -> LocalAPIResponse {
        var response = json(status, ["error": ["code": code, "message": message]])
        response.headers.merge(headers) { _, new in new }
        return response
    }

    func serialized(keepAlive: Bool) -> Data {
        var lines = ["HTTP/1.1 \(status) \(Self.reason(status))"]
        var all = headers
        all[Self.versionHeader] = Self.version
        if status != 101 {
            all["Content-Length"] = String(body.count)
            all["Connection"] = keepAlive ? "keep-alive" : "close"
        }
        all["Cache-Control"] = "no-store"
        for key in all.keys.sorted() { lines.append("\(key): \(all[key] ?? "")") }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }
}

// MARK: Websocket

enum LocalAPIWebSocket {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    static let maxPayload = 16 * 1024

    /// `Sec-WebSocket-Accept` for a client key (RFC 6455 section 4.2.2).
    static func acceptKey(for clientKey: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((clientKey + guid).utf8))).base64EncodedString()
    }

    static func handshakeResponse(clientKey: String) -> LocalAPIResponse {
        LocalAPIResponse(
            status: 101,
            headers: ["Upgrade": "websocket", "Connection": "Upgrade", "Sec-WebSocket-Accept": acceptKey(for: clientKey)])
    }

    enum Opcode: UInt8 { case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA }

    struct Frame: Equatable {
        var opcode: Opcode
        var payload: Data
    }

    enum Decoded: Equatable {
        case needMore
        case frame(Frame, consumed: Int)
        /// Close with this status code (1002 protocol error, 1003 unsupported, 1009 too big).
        case violation(UInt16)
    }

    /// A server frame: final, unmasked.
    static func encode(_ opcode: Opcode, _ payload: Data) -> Data {
        var out = Data([0x80 | opcode.rawValue])
        if payload.count < 126 {
            out.append(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            out.append(126)
            out.append(UInt8(payload.count >> 8))
            out.append(UInt8(payload.count & 0xFF))
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    static func closePayload(_ code: UInt16) -> Data { Data([UInt8(code >> 8), UInt8(code & 0xFF)]) }

    /// A client frame: must be masked, final, and no larger than `maxPayload`.
    static func decode(_ data: Data) -> Decoded {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return .needMore }
        let fin = bytes[0] & 0x80 != 0
        guard bytes[0] & 0x70 == 0, let opcode = Opcode(rawValue: bytes[0] & 0x0F) else { return .violation(1002) }
        guard bytes[1] & 0x80 != 0 else { return .violation(1002) }
        var length = Int(bytes[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return .needMore }
            length = Int(bytes[2]) << 8 | Int(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return .needMore }
            var value: UInt64 = 0
            for index in 2..<10 { value = value << 8 | UInt64(bytes[index]) }
            guard value <= UInt64(maxPayload) else { return .violation(1009) }
            length = Int(value)
            offset = 10
        }
        if length > maxPayload { return .violation(1009) }
        let isControl = opcode.rawValue >= 0x8
        if isControl, !fin || length > 125 { return .violation(1002) }
        if !isControl, !fin { return .violation(1003) }  // fragmented messages are not accepted; the API takes none
        guard bytes.count >= offset + 4 + length else { return .needMore }
        let mask = Array(bytes[offset..<offset + 4])
        var payload = Data(capacity: length)
        for index in 0..<length { payload.append(bytes[offset + 4 + index] ^ mask[index % 4]) }
        return .frame(Frame(opcode: opcode, payload: payload), consumed: offset + 4 + length)
    }
}
