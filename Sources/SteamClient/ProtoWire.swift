import Foundation

/// Minimal deterministic Protobuf wire reader/writer shared by Steam Auth and CM messages.
public enum ProtoWire {
    public enum WireType: UInt64, Sendable {
        case varint = 0
        case fixed64 = 1
        case lengthDelimited = 2
        case fixed32 = 5
    }

    public struct Field: Sendable {
        public let number: Int
        public let wireType: WireType
        public let varint: UInt64
        public let data: Data
        public let fixed32: UInt32
        public let fixed64: UInt64

        public var stringValue: String? {
            String(data: data, encoding: .utf8)
        }

        public var floatValue: Float {
            Float(bitPattern: fixed32)
        }
    }

    public static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    public static func appendVarint(_ data: inout Data, field: Int, value: UInt64) {
        data.append(encodeVarint(UInt64((field << 3) | 0)))
        data.append(encodeVarint(value))
    }

    public static func appendSignedVarint(_ data: inout Data, field: Int, value: Int32) {
        appendVarint(&data, field: field, value: UInt64(bitPattern: Int64(value)))
    }

    public static func appendFixed64(_ data: inout Data, field: Int, value: UInt64) {
        data.append(encodeVarint(UInt64((field << 3) | 1)))
        var le = value.littleEndian
        data.append(Data(bytes: &le, count: 8))
    }

    public static func appendFixed32(_ data: inout Data, field: Int, value: UInt32) {
        data.append(encodeVarint(UInt64((field << 3) | 5)))
        var le = value.littleEndian
        data.append(Data(bytes: &le, count: 4))
    }

    public static func appendBytes(_ data: inout Data, field: Int, value: Data) {
        data.append(encodeVarint(UInt64((field << 3) | 2)))
        data.append(encodeVarint(UInt64(value.count)))
        data.append(value)
    }

    public static func appendString(_ data: inout Data, field: Int, value: String) {
        appendBytes(&data, field: field, value: Data(value.utf8))
    }

    public static func decodeFields(_ data: Data) -> [Field] {
        var fields: [Field] = []
        var offset = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < data.count && shift < 64 {
                let byte = data[offset]
                offset += 1
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return result
                }
                shift += 7
            }
            return nil
        }

        while offset < data.count {
            guard let tag = readVarint() else { break }
            let number = Int(tag >> 3)
            guard let wire = WireType(rawValue: tag & 0x7) else { break }

            switch wire {
            case .varint:
                guard let v = readVarint() else { return fields }
                fields.append(Field(number: number, wireType: wire, varint: v, data: Data(), fixed32: 0, fixed64: 0))
            case .fixed64:
                guard offset + 8 <= data.count else { return fields }
                let v = data.subdata(in: offset..<(offset + 8)).withUnsafeBytes {
                    $0.loadUnaligned(as: UInt64.self).littleEndian
                }
                offset += 8
                fields.append(Field(number: number, wireType: wire, varint: v, data: Data(), fixed32: 0, fixed64: v))
            case .lengthDelimited:
                guard let len = readVarint() else { return fields }
                let count = Int(len)
                guard count >= 0, offset + count <= data.count else { return fields }
                let slice = data.subdata(in: offset..<(offset + count))
                offset += count
                fields.append(Field(number: number, wireType: wire, varint: 0, data: slice, fixed32: 0, fixed64: 0))
            case .fixed32:
                guard offset + 4 <= data.count else { return fields }
                let v = data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
                    $0.loadUnaligned(as: UInt32.self).littleEndian
                }
                offset += 4
                fields.append(Field(number: number, wireType: wire, varint: UInt64(v), data: Data(), fixed32: v, fixed64: 0))
            }
        }
        return fields
    }
}
