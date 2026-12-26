import Foundation

nonisolated enum WebSocketCloseCode: UInt16, Sendable {
    case normalClosure = 1000
    case goingAway = 1001
    case protocolError = 1002
    case unsupportedData = 1003
    case invalidPayloadData = 1007
    case policyViolation = 1008
    case messageTooBig = 1009
    case unauthorized = 4001
}

nonisolated enum WebSocketInboundEvent: Equatable, Sendable {
    case text(String)
    case ping(Data)
    case pong(Data)
    case close(code: UInt16?, reason: String)
}

nonisolated enum WebSocketDecodeFailure: Error, Equatable, Sendable {
    case protocolError(String)
    case unsupportedData(String)
    case invalidUTF8(String)
    case messageTooBig(String)

    var closeCode: WebSocketCloseCode {
        switch self {
        case .protocolError: .protocolError
        case .unsupportedData: .unsupportedData
        case .invalidUTF8: .invalidPayloadData
        case .messageTooBig: .messageTooBig
        }
    }
}

nonisolated final class ControlWebSocketDecoder {
    static let maxPayloadLength = 65_536

    private var buffer = Data()
    private var fragmentedTextBuffer: Data?

    func append(_ data: Data) {
        buffer.append(data)
    }

    func nextEvent() throws(WebSocketDecodeFailure) -> WebSocketInboundEvent? {
        while true {
            guard buffer.count >= 2 else { return nil }
            let byte0 = buffer[buffer.startIndex]
            let byte1 = buffer[buffer.startIndex + 1]

            let fin = (byte0 & 0x80) != 0
            let rsv = byte0 & 0x70
            let opcode = byte0 & 0x0F
            let masked = (byte1 & 0x80) != 0
            let len7 = UInt64(byte1 & 0x7F)

            if rsv != 0 {
                throw .protocolError("Non-zero RSV bits are not negotiated.")
            }
            if !masked {
                throw .protocolError("Client-to-server WebSocket frames must be masked.")
            }

            let isControl = (opcode & 0x08) != 0
            if isControl && !fin {
                throw .protocolError("Control frames must not be fragmented.")
            }

            var headerLen = 2
            let payloadLen: UInt64
            if len7 <= 125 {
                payloadLen = len7
            } else if len7 == 126 {
                if isControl {
                    throw .protocolError("Control frame payload must be <= 125 bytes.")
                }
                guard buffer.count >= 4 else { return nil }
                let b2 = UInt64(buffer[buffer.startIndex + 2])
                let b3 = UInt64(buffer[buffer.startIndex + 3])
                payloadLen = (b2 << 8) | b3
                headerLen = 4
            } else {
                if isControl {
                    throw .protocolError("Control frame payload must be <= 125 bytes.")
                }
                guard buffer.count >= 10 else { return nil }
                let b2 = UInt64(buffer[buffer.startIndex + 2])
                if (b2 & 0x80) != 0 {
                    throw .protocolError("64-bit payload length must have MSB = 0.")
                }
                var len: UInt64 = 0
                for i in 0..<8 {
                    len = (len << 8) | UInt64(buffer[buffer.startIndex + 2 + i])
                }
                payloadLen = len
                headerLen = 10
            }

            // Pre-allocation bounds check before copying/allocating payload
            if payloadLen > UInt64(Self.maxPayloadLength) {
                throw .messageTooBig("WebSocket frame exceeds 64 KiB limit.")
            }
            let payloadInt = Int(payloadLen)
            let maskOffset = headerLen
            let totalFrameLen = headerLen + 4 + payloadInt
            guard buffer.count >= totalFrameLen else { return nil }

            let mask0 = buffer[buffer.startIndex + maskOffset]
            let mask1 = buffer[buffer.startIndex + maskOffset + 1]
            let mask2 = buffer[buffer.startIndex + maskOffset + 2]
            let mask3 = buffer[buffer.startIndex + maskOffset + 3]
            let mask = [mask0, mask1, mask2, mask3]

            var payload = Data(count: payloadInt)
            let payloadStart = buffer.startIndex + maskOffset + 4
            for i in 0..<payloadInt {
                payload[i] = buffer[payloadStart + i] ^ mask[i & 3]
            }

            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + totalFrameLen))

            switch opcode {
            case 0x0: // Continuation
                guard var assembled = fragmentedTextBuffer else {
                    throw .protocolError("Unexpected continuation frame.")
                }
                if assembled.count + payload.count > Self.maxPayloadLength {
                    fragmentedTextBuffer = nil
                    throw .messageTooBig("Fragmented text message exceeds 64 KiB limit.")
                }
                assembled.append(payload)
                if fin {
                    fragmentedTextBuffer = nil
                    guard let text = String(data: assembled, encoding: .utf8) else {
                        throw .invalidUTF8("Text frame is not valid UTF-8.")
                    }
                    return .text(text)
                } else {
                    fragmentedTextBuffer = assembled
                    continue
                }

            case 0x1: // Text
                if fragmentedTextBuffer != nil {
                    throw .protocolError("Interleaved data frame during fragmented message.")
                }
                if fin {
                    guard let text = String(data: payload, encoding: .utf8) else {
                        throw .invalidUTF8("Text frame is not valid UTF-8.")
                    }
                    return .text(text)
                } else {
                    fragmentedTextBuffer = payload
                    continue
                }

            case 0x2: // Binary
                throw .unsupportedData("Binary WebSocket frames are not supported.")

            case 0x8: // Close
                if payload.isEmpty {
                    return .close(code: nil, reason: "")
                }
                if payload.count == 1 {
                    throw .protocolError("Close frame payload cannot be 1 byte.")
                }
                let code = (UInt16(payload[0]) << 8) | UInt16(payload[1])
                guard Self.isValidCloseCode(code) else {
                    throw .protocolError("Invalid WebSocket close code \(code).")
                }
                let reasonData = payload.dropFirst(2)
                guard let reason = String(data: reasonData, encoding: .utf8) else {
                    throw .invalidUTF8("Close frame reason is not valid UTF-8.")
                }
                return .close(code: code, reason: reason)

            case 0x9: // Ping
                return .ping(payload)

            case 0xA: // Pong
                return .pong(payload)

            default:
                throw .protocolError("Unknown WebSocket opcode \(opcode).")
            }
        }
    }

    private static func isValidCloseCode(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1011, 3000...4999:
            return true
        default:
            return false
        }
    }
}

nonisolated enum ControlWebSocketEncoder {
    static func encodeText(_ text: String) -> Data {
        encodeFrame(opcode: 0x1, payload: Data(text.utf8))
    }

    static func encodeJSON<T: Encodable>(_ payload: T) -> Data {
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
        return encodeFrame(opcode: 0x1, payload: data)
    }

    static func encodePing(_ payload: Data = Data()) -> Data {
        encodeFrame(opcode: 0x9, payload: payload.prefix(125))
    }

    static func encodePong(_ payload: Data = Data()) -> Data {
        encodeFrame(opcode: 0xA, payload: payload.prefix(125))
    }

    static func encodeClose(code: WebSocketCloseCode, reason: String = "") -> Data {
        var payload = Data()
        payload.append(UInt8((code.rawValue >> 8) & 0xFF))
        payload.append(UInt8(code.rawValue & 0xFF))
        let reasonData = Data(reason.utf8).prefix(123)
        payload.append(reasonData)
        return encodeFrame(opcode: 0x8, payload: payload)
    }

    private static func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let len = payload.count
        if len <= 125 {
            frame.append(UInt8(len))
        } else if len <= 65_535 {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }
}
