import Foundation

public enum PEArchitecture: String, Equatable, Sendable {
    case x86_64 = "x86-64"
    case arm64 = "ARM64"
    case x86 = "x86 (32-bit)"
    case unknown = "Unknown"
}

public struct PEInspectionReport: Equatable, Sendable {
    public let architecture: PEArchitecture
    public let importedDLLs: [String]
    public let isDotNetCLR: Bool
    public let detectedAPI: DetectedGraphicsAPI
    public let recommendedBackend: GraphicsBackendChoice
    public let compatibilitySummary: String
}

public enum PEInspector {
    private struct Section {
        let virtualAddress: UInt32
        let virtualSize: UInt32
        let rawSize: UInt32
        let rawOffset: UInt32
    }

    public static func inspect(data: Data) -> PEInspectionReport? {
        guard data.count >= 0x100 else { return nil }
        guard readUInt16(data, 0) == 0x5A4D else { return nil }  // "MZ"
        let peOffset = Int(readUInt32(data, 0x3C))
        guard peOffset > 0, peOffset + 24 <= data.count else { return nil }
        guard readUInt32(data, peOffset) == 0x00004550 else { return nil }  // "PE\0\0"

        let fileHeaderOff = peOffset + 4
        let machine = readUInt16(data, fileHeaderOff)
        let numSections = Int(readUInt16(data, fileHeaderOff + 2))
        let optHeaderSize = Int(readUInt16(data, fileHeaderOff + 16))

        let arch: PEArchitecture = switch machine {
        case 0x8664: .x86_64
        case 0xAA64: .arm64
        case 0x014C: .x86
        default: .unknown
        }

        let optOff = fileHeaderOff + 20
        guard optOff + optHeaderSize <= data.count, optOff + 96 <= data.count else { return nil }
        let optMagic = readUInt16(data, optOff)
        let isPE32Plus = (optMagic == 0x020B)
        guard isPE32Plus || optMagic == 0x010B else { return nil }

        let sizeOfHeaders = readUInt32(data, optOff + 60)
        let numDataDirsOffset = isPE32Plus ? (optOff + 108) : (optOff + 92)
        let dataDirBase = numDataDirsOffset + 4
        guard numDataDirsOffset + 4 <= data.count else { return nil }
        let numDataDirs = min(Int(readUInt32(data, numDataDirsOffset)), 16)

        var importDirRVA: UInt32 = 0
        var clrDirRVA: UInt32 = 0
        if numDataDirs > 1, dataDirBase + 16 <= data.count {
            importDirRVA = readUInt32(data, dataDirBase + 8)
        }
        if numDataDirs > 14, dataDirBase + 15 * 8 <= data.count {
            clrDirRVA = readUInt32(data, dataDirBase + 14 * 8)
        }

        let secBase = optOff + optHeaderSize
        var sections: [Section] = []
        for idx in 0..<numSections {
            let sOff = secBase + idx * 40
            guard sOff + 40 <= data.count else { break }
            sections.append(Section(
                virtualAddress: readUInt32(data, sOff + 12),
                virtualSize: readUInt32(data, sOff + 8),
                rawSize: readUInt32(data, sOff + 16),
                rawOffset: readUInt32(data, sOff + 20)
            ))
        }

        var importedDLLs: [String] = []
        if importDirRVA != 0 {
            var descRVA = importDirRVA
            while let descFileOff = rvaToFileOffset(descRVA, sections: sections, sizeOfHeaders: sizeOfHeaders),
                  descFileOff + 20 <= data.count {
                let nameRVA = readUInt32(data, descFileOff + 12)
                let firstThunk = readUInt32(data, descFileOff + 16)
                if nameRVA == 0 && firstThunk == 0 {
                    break
                }
                if let nameOff = rvaToFileOffset(nameRVA, sections: sections, sizeOfHeaders: sizeOfHeaders) {
                    let dll = readCString(data, offset: nameOff)
                    if !dll.isEmpty {
                        importedDLLs.append(dll)
                    }
                }
                descRVA += 20
            }
        }

        let lowerImports = Set(importedDLLs.map { $0.lowercased() })
        let isDotNet = clrDirRVA != 0 || lowerImports.contains("mscoree.dll")
        let hasVulkan = lowerImports.contains("vulkan-1.dll")
        let hasOpenGL = lowerImports.contains("opengl32.dll") || lowerImports.contains("fna3d.dll")
        let hasD3D9 = lowerImports.contains("d3d9.dll")
        let hasD3D11Or12 = lowerImports.contains("d3d11.dll") || lowerImports.contains("d3d12.dll")

        let api: DetectedGraphicsAPI
        if hasVulkan {
            api = .vulkan
        } else if hasOpenGL {
            api = .openGL
        } else if hasD3D9 || isDotNet {
            api = isDotNet ? .openGL : .directX9WithWineD3D
        } else if hasD3D11Or12 {
            api = .directXUnsupported
        } else {
            api = .unknown
        }

        let summary: String
        if isDotNet {
            summary = "\(arch.rawValue) .NET CLR assembly — route via Mono/FNA + \(api.resolvedBackend.displayName)"
        } else {
            summary = "\(arch.rawValue) binary — detected \(api.label) (\(api.resolvedBackend.displayName))"
        }

        return PEInspectionReport(
            architecture: arch,
            importedDLLs: importedDLLs,
            isDotNetCLR: isDotNet,
            detectedAPI: api,
            recommendedBackend: api.resolvedBackend,
            compatibilitySummary: summary
        )
    }

    private static func rvaToFileOffset(_ rva: UInt32, sections: [Section], sizeOfHeaders: UInt32) -> Int? {
        if rva < sizeOfHeaders {
            return Int(rva)
        }
        for s in sections {
            let span = max(s.virtualSize, s.rawSize)
            if rva >= s.virtualAddress && rva < s.virtualAddress + span {
                return Int(s.rawOffset + (rva - s.virtualAddress))
            }
        }
        return nil
    }

    private static func readUInt16(_ data: Data, _ offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return data.subdata(in: offset..<(offset + 2)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt16.self).littleEndian
        }
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
    }

    private static func readCString(_ data: Data, offset: Int) -> String {
        var end = offset
        while end < data.count && data[end] != 0 && (end - offset) < 256 {
            end += 1
        }
        return String(data: data.subdata(in: offset..<end), encoding: .utf8) ?? ""
    }
}
