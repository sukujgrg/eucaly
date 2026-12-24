import CryptoKit
import Foundation

nonisolated struct HTTP1Request: Equatable, Sendable {
    let method: String
    let rawTarget: String
    let path: String
    let query: String?
    let httpVersion: String
    let headers: [String: String] // lowercased keys
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var wantsKeepAlive: Bool {
        let conn = header("connection")?.lowercased() ?? ""
        if httpVersion == "HTTP/1.0" {
            return conn.contains("keep-alive")
        }
        return !conn.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains("close")
    }

    var isWebSocketUpgrade: Bool {
        guard method == "GET" else { return false }
        let upgrade = header("upgrade")?.lowercased() == "websocket"
        let connTokens = (header("connection") ?? "").lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return upgrade && connTokens.contains("upgrade")
    }

    var bearerToken: String? {
        guard let auth = header("authorization") else { return nil }
        let trimmed = auth.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 7, trimmed.prefix(7).caseInsensitiveCompare("Bearer ") == .orderedSame else {
            return nil
        }
        let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    var hasAuthorizationHeader: Bool {
        header("authorization") != nil
    }
}

nonisolated struct HTTP1Response: Sendable {
    let statusCode: Int
    let reasonPhrase: String
    let headers: [(String, String)]
    let body: Data
    let closeConnection: Bool

    static func json<T: Encodable>(
        statusCode: Int,
        payload: T,
        closeConnection: Bool = false
    ) -> HTTP1Response {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(payload)) ?? Data("{}".utf8)
        return HTTP1Response(
            statusCode: statusCode,
            reasonPhrase: Self.reason(for: statusCode),
            headers: [
                ("Content-Type", "application/json; charset=utf-8"),
                ("Cache-Control", "no-store"),
            ],
            body: data,
            closeConnection: closeConnection
        )
    }

    static func transportError(
        statusCode: Int,
        code: String,
        message: String,
        closeConnection: Bool = false
    ) -> HTTP1Response {
        json(
            statusCode: statusCode,
            payload: TransportErrorEnvelope(code: code, message: message),
            closeConnection: closeConnection
        )
    }

    static func webSocketUpgrade(acceptKey: String) -> HTTP1Response {
        HTTP1Response(
            statusCode: 101,
            reasonPhrase: "Switching Protocols",
            headers: [
                ("Upgrade", "websocket"),
                ("Connection", "Upgrade"),
                ("Sec-WebSocket-Accept", acceptKey),
            ],
            body: Data(),
            closeConnection: false
        )
    }

    func serialize() -> Data {
        var lines = ["HTTP/1.1 \(statusCode) \(reasonPhrase)"]
        var hasConnection = false
        for (k, v) in headers {
            if k.caseInsensitiveCompare("Connection") == .orderedSame { hasConnection = true }
            lines.append("\(k): \(v)")
        }
        if statusCode != 101 {
            lines.append("Content-Length: \(body.count)")
            if !hasConnection {
                lines.append("Connection: \(closeConnection ? "close" : "keep-alive")")
            }
        }
        let headerString = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var data = Data(headerString.utf8)
        data.append(body)
        return data
    }

    static func reason(for code: Int) -> String {
        switch code {
        case 101: "Switching Protocols"
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        case 422: "Unprocessable Entity"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Error"
        }
    }
}

nonisolated enum HTTP1ParseOutcome: Sendable {
    case incomplete
    case request(HTTP1Request, consumedBytes: Int)
    case error(statusCode: Int, code: String, message: String)
}

nonisolated enum ControlHTTP1Codec {
    static let maxHeaderBytes = 16_384
    static let maxBodyBytes = 65_536
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

    static func parseRequest(from buffer: Data) -> HTTP1ParseOutcome {
        guard let delimiterRange = buffer.range(of: headerDelimiter) else {
            if buffer.count > maxHeaderBytes {
                return .error(statusCode: 431, code: "headers_too_large", message: "Request headers exceed 16 KiB limit.")
            }
            return .incomplete
        }

        let headerByteCount = delimiterRange.upperBound - buffer.startIndex
        if headerByteCount > maxHeaderBytes {
            return .error(statusCode: 431, code: "headers_too_large", message: "Request headers exceed 16 KiB limit.")
        }

        let headerData = buffer[buffer.startIndex..<delimiterRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return .error(statusCode: 400, code: "bad_request", message: "Request headers must be valid UTF-8.")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .error(statusCode: 400, code: "bad_request", message: "Missing HTTP request line.")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return .error(statusCode: 400, code: "bad_request", message: "Malformed HTTP request line.")
        }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .error(statusCode: 400, code: "bad_request", message: "Unsupported HTTP version '\(version)'.")
        }

        var headers: [String: String] = [:]
        var contentLengthValues: [Int] = []
        var hasTransferEncoding = false

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .error(statusCode: 400, code: "bad_request", message: "Malformed HTTP header line.")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                return .error(statusCode: 400, code: "bad_request", message: "Empty HTTP header name.")
            }
            if key == "transfer-encoding" {
                hasTransferEncoding = true
            }
            if key == "content-length" {
                guard !value.isEmpty, value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber),
                      let parsed = Int(value), parsed >= 0 else {
                    return .error(statusCode: 400, code: "invalid_content_length", message: "Invalid Content-Length header.")
                }
                contentLengthValues.append(parsed)
            }
            if let existing = headers[key] {
                if key == "host" {
                    return .error(statusCode: 400, code: "bad_request", message: "Duplicate Host header.")
                }
                headers[key] = existing + ", " + value
            } else {
                headers[key] = value
            }
        }

        if version == "HTTP/1.1" && headers["host"] == nil {
            return .error(statusCode: 400, code: "missing_host", message: "HTTP/1.1 requests require a Host header.")
        }
        if hasTransferEncoding {
            return .error(statusCode: 400, code: "unsupported_transfer_encoding", message: "Transfer-Encoding is not supported; use Content-Length.")
        }

        let contentLength: Int
        if contentLengthValues.isEmpty {
            contentLength = 0
        } else {
            let first = contentLengthValues[0]
            if contentLengthValues.contains(where: { $0 != first }) {
                return .error(statusCode: 400, code: "invalid_content_length", message: "Conflicting Content-Length headers.")
            }
            contentLength = first
        }

        if contentLength > maxBodyBytes {
            return .error(statusCode: 413, code: "payload_too_large", message: "Request body exceeds 64 KiB limit.")
        }

        let totalNeeded = headerByteCount + contentLength
        guard buffer.count >= totalNeeded else {
            return .incomplete
        }

        let bodyStart = delimiterRange.upperBound
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])

        let path: String
        let query: String?
        if let qIdx = rawTarget.firstIndex(of: "?") {
            path = String(rawTarget[..<qIdx])
            query = String(rawTarget[rawTarget.index(after: qIdx)...])
        } else {
            path = rawTarget
            query = nil
        }

        let request = HTTP1Request(
            method: method,
            rawTarget: rawTarget,
            path: path,
            query: query,
            httpVersion: version,
            headers: headers,
            body: body
        )
        return .request(request, consumedBytes: totalNeeded)
    }

    static func validateSecurityGuards(
        request: HTTP1Request,
        bindMode: RemoteControlBindMode
    ) -> HTTP1Response? {
        if request.header("origin") != nil {
            return .transportError(
                statusCode: 403,
                code: "forbidden_origin",
                message: "Browser Origin requests are not permitted in v1.",
                closeConnection: true
            )
        }
        if let fetchSite = request.header("sec-fetch-site")?.lowercased(), fetchSite == "cross-site" {
            return .transportError(
                statusCode: 403,
                code: "forbidden_origin",
                message: "Cross-site browser requests are not permitted.",
                closeConnection: true
            )
        }
        if bindMode == .localhostOnly, let hostHeader = request.header("host") {
            let hostOnly = extractHostWithoutPort(hostHeader).lowercased()
            guard hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "[::1]" else {
                return .transportError(
                    statusCode: 403,
                    code: "forbidden_host",
                    message: "Host '\(hostHeader)' is not allowed in This Mac Only mode.",
                    closeConnection: true
                )
            }
        }
        return nil
    }

    static func validateJSONContentType(request: HTTP1Request) -> HTTP1Response? {
        guard request.method == "POST", !request.body.isEmpty else { return nil }
        guard let rawType = request.header("content-type") else {
            return .transportError(
                statusCode: 415,
                code: "unsupported_media_type",
                message: "Content-Type: application/json is required for non-empty POST bodies."
            )
        }
        let mediaType = rawType.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        guard mediaType == "application/json" else {
            return .transportError(
                statusCode: 415,
                code: "unsupported_media_type",
                message: "Content-Type must be application/json."
            )
        }
        return nil
    }

    static func httpStatus(for rejection: ControlPlaneWireRejection) -> Int {
        switch rejection {
        case .unknownCommand, .invalidArgument:
            return 400
        case .unknownWorkspace, .unknownDestination:
            return 404
        case .operationFailed:
            return 422
        case .appearanceEditRejected,
             .idempotencyKeyConflict,
             .recoveryModeActive,
             .emptyCurrent,
             .notPresenting,
             .notVideoSlide,
             .noBackgroundVisual,
             .noBackgroundAudio,
             .noRunningOutputs,
             .destinationTypeMismatch,
             .destinationDisabled,
             .destinationStopping,
             .controlsClosed,
             .editorPreviewOutOfSync,
             .editorHasUnsavedChanges,
             .previewUnavailable:
            return 409
        }
    }

    static func webSocketAcceptKey(for clientKey: String) -> String {
        let combined = clientKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(combined.utf8))
        return Data(digest).base64EncodedString()
    }

    private static func extractHostWithoutPort(_ hostHeader: String) -> String {
        let trimmed = hostHeader.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") {
            if let endBracket = trimmed.firstIndex(of: "]") {
                return String(trimmed[...endBracket])
            }
            return trimmed
        }
        if let colon = trimmed.firstIndex(of: ":") {
            return String(trimmed[..<colon])
        }
        return trimmed
    }
}
