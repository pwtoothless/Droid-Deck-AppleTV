import Foundation

public struct VDFNode: Equatable, Sendable {
    public var name: String
    public var value: String?
    public var children: [VDFNode]

    public init(name: String, value: String? = nil, children: [VDFNode] = []) {
        self.name = name
        self.value = value
        self.children = children
    }

    public func child(_ key: String) -> VDFNode? {
        children.first { $0.name.caseInsensitiveCompare(key) == .orderedSame }
    }

    public subscript(path: String...) -> VDFNode? {
        var current: VDFNode? = self
        for segment in path {
            current = current?.child(segment)
        }
        return current
    }

    public var uintValue: UInt64? {
        value.flatMap { UInt64($0) }
    }
}

public enum VDFParser {
    // MARK: - Text KeyValues

    public static func parseText(_ text: String) -> [VDFNode] {
        var tokens: [String] = []
        tokens.reserveCapacity(256)

        let chars = Array(text.unicodeScalars)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if CharacterSet.whitespacesAndNewlines.contains(c) {
                i += 1
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" {
                    i += 1
                }
                continue
            }
            if c == "{" || c == "}" {
                tokens.append(String(c))
                i += 1
                continue
            }
            if c == "\"" {
                i += 1
                var out = ""
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count {
                        let next = chars[i + 1]
                        switch next {
                        case "n": out.append("\n")
                        case "t": out.append("\t")
                        case "\\": out.append("\\")
                        case "\"": out.append("\"")
                        default: out.append(Character(next))
                        }
                        i += 2
                    } else {
                        out.append(Character(chars[i]))
                        i += 1
                    }
                }
                i += 1
                tokens.append(out)
                continue
            }
            var bare = ""
            while i < chars.count {
                let u = chars[i]
                if CharacterSet.whitespacesAndNewlines.contains(u) || u == "{" || u == "}" || u == "\"" {
                    break
                }
                bare.append(Character(u))
                i += 1
            }
            if !bare.isEmpty {
                tokens.append(bare)
            }
        }

        var idx = 0
        return parseTextGroup(tokens: tokens, index: &idx)
    }

    private static func parseTextGroup(tokens: [String], index: inout Int) -> [VDFNode] {
        var nodes: [VDFNode] = []
        while index < tokens.count {
            let key = tokens[index]
            if key == "}" {
                index += 1
                return nodes
            }
            index += 1
            guard index < tokens.count else { break }
            let next = tokens[index]
            if next == "{" {
                index += 1
                let children = parseTextGroup(tokens: tokens, index: &index)
                nodes.append(VDFNode(name: key, value: nil, children: children))
            } else {
                index += 1
                nodes.append(VDFNode(name: key, value: next, children: []))
            }
        }
        return nodes
    }

    // MARK: - Binary KeyValues (PICS appinfo / packageinfo)

    public static func parseBinary(_ data: Data) -> VDFNode? {
        var offset = 0
        let children = parseBinaryObject(data: data, offset: &offset)
        return children.first
    }

    private static func parseBinaryObject(data: Data, offset: inout Int) -> [VDFNode] {
        var nodes: [VDFNode] = []
        while offset < data.count {
            let type = data[offset]
            offset += 1
            if type == 0x08 {
                break
            }
            let key = readCString(data: data, offset: &offset)
            switch type {
            case 0x00:
                let children = parseBinaryObject(data: data, offset: &offset)
                nodes.append(VDFNode(name: key, value: nil, children: children))
            case 0x01:
                let val = readCString(data: data, offset: &offset)
                nodes.append(VDFNode(name: key, value: val))
            case 0x02:
                guard offset + 4 <= data.count else { return nodes }
                let val = data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
                    $0.loadUnaligned(as: Int32.self).littleEndian
                }
                offset += 4
                nodes.append(VDFNode(name: key, value: String(val)))
            case 0x03:
                guard offset + 4 <= data.count else { return nodes }
                let bits = data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
                    $0.loadUnaligned(as: UInt32.self).littleEndian
                }
                offset += 4
                nodes.append(VDFNode(name: key, value: String(Float(bitPattern: bits))))
            case 0x07:
                guard offset + 8 <= data.count else { return nodes }
                let val = data.subdata(in: offset..<(offset + 8)).withUnsafeBytes {
                    $0.loadUnaligned(as: UInt64.self).littleEndian
                }
                offset += 8
                nodes.append(VDFNode(name: key, value: String(val)))
            default:
                return nodes
            }
        }
        return nodes
    }

    private static func readCString(data: Data, offset: inout Int) -> String {
        let start = offset
        while offset < data.count && data[offset] != 0 {
            offset += 1
        }
        let slice = data.subdata(in: start..<offset)
        if offset < data.count {
            offset += 1
        }
        return String(data: slice, encoding: .utf8) ?? ""
    }
}
