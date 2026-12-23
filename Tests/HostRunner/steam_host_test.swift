import CommonCrypto
import Foundation

@main
struct SwiftHostTests {
    static func main() throws {
        try testVDF()
        try testPEInspector()
        try testAuthAndJWT()
        try testDepotCrypto()
        print("[PASS] All Swift SteamClient & PEInspector host tests passed")
    }

    static func assertTrue(_ cond: Bool, _ msg: String) {
        if !cond {
            fatalError("ASSERTION FAILED: \(msg)")
        }
    }

    static func testVDF() throws {
        let text = """
        "AppInfo"
        {
            "common" { "name" "Terraria" "type" "Game" }
            "config" { "installdir" "Terraria" }
        }
        """
        let roots = VDFParser.parseText(text)
        assertTrue(roots.first?["common", "name"]?.value == "Terraria", "VDF text name")

        var bin = Data([0x00])
        bin.append(Data("app\0".utf8))
        bin.append(0x01)
        bin.append(Data("name\0Terraria\0".utf8))
        bin.append(0x02)
        bin.append(Data("appid\0".utf8))
        var appId = Int32(105600).littleEndian
        bin.append(Data(bytes: &appId, count: 4))
        bin.append(contentsOf: [0x08, 0x08])
        let parsed = VDFParser.parseBinary(bin)
        assertTrue(parsed?["appid"]?.uintValue == 105600, "VDF binary appid")
    }

    static func testPEInspector() throws {
        func makePE(imports: [String], isDotNet: Bool) -> Data {
            var data = Data(count: 0x600)
            func w16(_ off: Int, _ v: UInt16) {
                var le = v.littleEndian
                data.replaceSubrange(off..<(off + 2), with: Data(bytes: &le, count: 2))
            }
            func w32(_ off: Int, _ v: UInt32) {
                var le = v.littleEndian
                data.replaceSubrange(off..<(off + 4), with: Data(bytes: &le, count: 4))
            }
            w16(0x00, 0x5A4D)
            w32(0x3C, 0x80)
            w32(0x80, 0x00004550)
            w16(0x84, 0x8664)
            w16(0x86, 1)
            w16(0x94, 0xF0)
            let opt = 0x98
            w16(opt, 0x020B)
            w32(opt + 56, 0x2000)
            w32(opt + 60, 0x200)
            w32(opt + 108, 16)
            w32(opt + 112 + 8, 0x1000)
            w32(opt + 112 + 12, 0x100)
            if isDotNet {
                w32(opt + 112 + 14 * 8, 0x1300)
                w32(opt + 112 + 14 * 8 + 4, 0x48)
            }
            let sec = opt + 0xF0
            data.replaceSubrange(sec..<(sec + 6), with: Data(".rdata".utf8))
            w32(sec + 8, 0x400)
            w32(sec + 12, 0x1000)
            w32(sec + 16, 0x400)
            w32(sec + 20, 0x200)
            var cursor = 0x300
            for (idx, dll) in imports.enumerated() {
                let off = 0x200 + idx * 20
                w32(off + 12, UInt32(0x1000 + (cursor - 0x200)))
                w32(off + 16, 0x1200)
                let b = Data((dll + "\0").utf8)
                data.replaceSubrange(cursor..<(cursor + b.count), with: b)
                cursor += b.count
            }
            return data
        }

        let gl = PEInspector.inspect(data: makePE(imports: ["opengl32.dll"], isDotNet: false))
        assertTrue(gl?.recommendedBackend == .openGLAngle, "OpenGL PE -> GL4ES+ANGLE")

        let vk = PEInspector.inspect(data: makePE(imports: ["vulkan-1.dll"], isDotNet: false))
        assertTrue(vk?.recommendedBackend == .vulkanMoltenVK, "Vulkan PE -> MoltenVK")

        let clr = PEInspector.inspect(data: makePE(imports: ["mscoree.dll"], isDotNet: true))
        assertTrue(clr?.isDotNetCLR == true, "Terraria .NET CLR detection")
    }

    static func testAuthAndJWT() throws {
        var qr = Data()
        ProtoWire.appendVarint(&qr, field: 1, value: 42)
        ProtoWire.appendString(&qr, field: 2, value: "https://s.team/q/1/test")
        ProtoWire.appendBytes(&qr, field: 3, value: Data([9, 8, 7]))
        let c = try SteamAuthService.parseBeginQRResponse(qr)
        assertTrue(c.clientID == 42 && c.challengeURL == "https://s.team/q/1/test", "QR parse")
    }

    static func testDepotCrypto() throws {
        let key = Data((0..<32).map { UInt8($0 + 1) })
        let iv = Data((0..<16).map { UInt8($0 + 0x10) })
        let pt = Data("Terraria chunk".utf8)
        func enc(_ d: Data, _ ivData: Data?, _ ecb: Bool) -> Data {
            let cap = d.count + kCCBlockSizeAES128
            var out = Data(count: cap)
            var outLen: size_t = 0
            _ = out.withUnsafeMutableBytes { op in
                d.withUnsafeBytes { ip in
                    key.withUnsafeBytes { kp in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(ecb ? kCCOptionECBMode : kCCOptionPKCS7Padding),
                                kp.baseAddress, key.count, ivData?.withUnsafeBytes { $0.baseAddress },
                                ip.baseAddress, d.count, op.baseAddress, cap, &outLen)
                    }
                }
            }
            out.count = outLen
            return out
        }
        let decrypted = try SteamCDNDownloader.decryptDepotChunk(enc(iv, nil, true) + enc(pt, iv, false), depotKey: key)
        assertTrue(decrypted == pt, "Depot AES-256-ECB+CBC decrypt")
    }
}
