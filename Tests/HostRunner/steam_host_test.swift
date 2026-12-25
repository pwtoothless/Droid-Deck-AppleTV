import CommonCrypto
import Compression
import Foundation

@main
struct SwiftHostTests {
    static func main() throws {
        try testVDF()
        try testPEInspector()
        try testAuthAndJWT()
        try testDepotCrypto()
        try testCMProtobufParsing()
        try testLargeManifestUnzipAndDecrypt()
        try testConnectorModelsAndSerialization()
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

    static func testCMProtobufParsing() throws {
        var srv = Data()
        ProtoWire.appendString(&srv, field: 8, value: "cache.steamcontent.com")
        ProtoWire.appendString(&srv, field: 9, value: "edge.steamcontent.com")
        ProtoWire.appendString(&srv, field: 12, value: "mandatory")
        var dirResp = Data()
        ProtoWire.appendBytes(&dirResp, field: 1, value: srv)
        let servers = SteamCMClient.parseCDNServersResponse(dirResp)
        assertTrue(servers == ["https://edge.steamcontent.com"], "CDN server vhost/https fields")

        let vdf = "\"appinfo\" { \"common\" { \"name\" \"Terraria\" } }"
        var appEntry = Data()
        ProtoWire.appendVarint(&appEntry, field: 1, value: 105600)
        ProtoWire.appendBytes(&appEntry, field: 4, value: Data(repeating: 0xAA, count: 20))
        ProtoWire.appendString(&appEntry, field: 5, value: vdf)
        var picsResp = Data()
        ProtoWire.appendBytes(&picsResp, field: 1, value: appEntry)
        let apps = SteamCMClient.parseRawPICSApps(picsResp)
        assertTrue(apps[105600]?["common", "name"]?.value == "Terraria", "PICS buffer field 5 parse")

        // Test Player.GetOwnedGames#1 protobuf parsing
        var ownedGame1 = Data()
        ProtoWire.appendVarint(&ownedGame1, field: 1, value: 105600)
        ProtoWire.appendString(&ownedGame1, field: 2, value: "Terraria")
        ProtoWire.appendVarint(&ownedGame1, field: 4, value: 120) // playtime_forever
        ProtoWire.appendVarint(&ownedGame1, field: 11, value: 1700000000) // rtime_last_played

        var ownedGame2 = Data()
        ProtoWire.appendVarint(&ownedGame2, field: 1, value: 413150)
        ProtoWire.appendString(&ownedGame2, field: 2, value: "Stardew Valley")
        ProtoWire.appendVarint(&ownedGame2, field: 4, value: 600) // playtime_forever

        var ownedResp = Data()
        ProtoWire.appendVarint(&ownedResp, field: 1, value: 2)
        ProtoWire.appendBytes(&ownedResp, field: 2, value: ownedGame1)
        ProtoWire.appendBytes(&ownedResp, field: 2, value: ownedGame2)

        let ownedGames = SteamCMClient.parseOwnedGamesResponse(ownedResp)
        assertTrue(ownedGames.count == 2, "Parsed 2 owned games")
        assertTrue(ownedGames[0].appID == 105600 && ownedGames[0].name == "Terraria" && ownedGames[0].playtimeMinutes == 120, "Owned game 1 fields")
        assertTrue(ownedGames[1].appID == 413150 && ownedGames[1].name == "Stardew Valley" && ownedGames[1].playtimeMinutes == 600, "Owned game 2 fields")
        assertTrue(ownedGames[0].lastPlayed != nil, "Owned game 1 lastPlayed")

        // Test PICS package appids parsing (text VDF)
        let pkgVDF = "\"packageinfo\" { \"appids\" { \"0\" \"105600\" \"1\" \"413150\" } }"
        var pkgEntry = Data()
        ProtoWire.appendVarint(&pkgEntry, field: 1, value: 12345)
        ProtoWire.appendString(&pkgEntry, field: 5, value: pkgVDF)
        var pkgResp = Data()
        ProtoWire.appendBytes(&pkgResp, field: 3, value: pkgEntry) // field 3 = packages
        let pkgAppIDs = SteamCMClient.parsePICSPackageAppIDs(pkgResp)
        assertTrue(pkgAppIDs == [105600, 413150], "Parsed PICS package appIDs")

        // Also test Binary VDF PackageInfo with 4-byte prefix header
        var binPkg = Data([0x01, 0x00, 0x00, 0x00]) // 4-byte prefix
        binPkg.append(0x00)
        binPkg.append(Data("12345\0".utf8))
        binPkg.append(0x00)
        binPkg.append(Data("appids\0".utf8))
        binPkg.append(0x02)
        binPkg.append(Data("0\0".utf8))
        var terrariaLE = Int32(105600).littleEndian
        binPkg.append(Data(bytes: &terrariaLE, count: 4))
        binPkg.append(contentsOf: [0x08, 0x08])
        var binEntry = Data()
        ProtoWire.appendVarint(&binEntry, field: 1, value: 12345)
        ProtoWire.appendBytes(&binEntry, field: 5, value: binPkg)
        var binResp = Data()
        ProtoWire.appendBytes(&binResp, field: 3, value: binEntry)
        assertTrue(SteamCMClient.parsePICSPackageAppIDs(binResp) == [105600], "Parsed 4-byte-prefixed Binary KV package appIDs")

        assertTrue(SteamCMClient.isMacOnlyOSList("macos"), "macos is mac-only")
        assertTrue(SteamCMClient.isMacOnlyOSList("osx"), "osx is mac-only")
        assertTrue(!SteamCMClient.isMacOnlyOSList("windows,macos"), "windows+macos is supported")
        assertTrue(!SteamCMClient.isMacOnlyOSList("linux"), "linux is supported")
        assertTrue(!SteamCMClient.isMacOnlyOSList(""), "empty oslist is shared/supported")
    }

    static func testLargeManifestUnzipAndDecrypt() throws {
        // Build a >128 KB synthetic manifest to exercise multi-chunk PKZIP deflate streaming.
        var payload = Data()
        let key = Data((0..<32).map { UInt8($0 + 3) })
        let iv = Data((0..<16).map { UInt8($0 + 0x20) })
        let fname = Data("Content/Terraria_Asset_0001.xnb\0".utf8)

        func aesBlock(_ data: Data, _ ivData: Data?, _ ecb: Bool) -> Data {
            let cap = data.count + kCCBlockSizeAES128
            var out = Data(count: cap)
            var outLen: size_t = 0
            _ = out.withUnsafeMutableBytes { op in
                data.withUnsafeBytes { ip in
                    key.withUnsafeBytes { kp in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(ecb ? kCCOptionECBMode : kCCOptionPKCS7Padding),
                                kp.baseAddress, key.count, ivData?.withUnsafeBytes { $0.baseAddress },
                                ip.baseAddress, data.count, op.baseAddress, cap, &outLen)
                    }
                }
            }
            out.count = outLen
            return out
        }

        let encB64 = (aesBlock(iv, nil, true) + aesBlock(fname, iv, false)).base64EncodedString()
        var fileMsg = Data()
        ProtoWire.appendString(&fileMsg, field: 1, value: encB64)
        ProtoWire.appendVarint(&fileMsg, field: 2, value: 1234)
        ProtoWire.appendVarint(&fileMsg, field: 3, value: 0)
        for _ in 0..<1800 {
            ProtoWire.appendBytes(&payload, field: 1, value: fileMsg)
        }
        var meta = Data()
        ProtoWire.appendVarint(&meta, field: 1, value: 105602)
        ProtoWire.appendVarint(&meta, field: 2, value: 999)
        ProtoWire.appendVarint(&meta, field: 4, value: 1)

        var rawManifest = Data()
        func appendSec(_ magic: UInt32, _ body: Data) {
            var m = magic.littleEndian
            var l = UInt32(body.count).littleEndian
            rawManifest.append(Data(bytes: &m, count: 4))
            rawManifest.append(Data(bytes: &l, count: 4))
            rawManifest.append(body)
        }
        appendSec(0x71F6_17D0, payload)
        appendSec(0x1F48_12BE, meta)
        var endM = UInt32(0x32C4_15AB).littleEndian
        rawManifest.append(Data(bytes: &endM, count: 4))
        assertTrue(rawManifest.count > 100_000, "Large synthetic manifest >100KB")

        let compCap = rawManifest.count + 4096
        var comp = Data(count: compCap)
        let compLen = comp.withUnsafeMutableBytes { dp in
            rawManifest.withUnsafeBytes { sp in
                compression_encode_buffer(
                    dp.bindMemory(to: UInt8.self).baseAddress!, compCap,
                    sp.bindMemory(to: UInt8.self).baseAddress!, rawManifest.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        assertTrue(compLen > 0, "Compressed manifest > 0")
        comp.count = compLen

        var zip = Data([0x50, 0x4B, 0x03, 0x04, 20, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        var csz = UInt32(compLen).littleEndian
        var usz = UInt32(rawManifest.count).littleEndian
        zip.append(Data(bytes: &csz, count: 4))
        zip.append(Data(bytes: &usz, count: 4))
        zip.append(contentsOf: [1, 0, 0, 0])  // nameLen=1, extraLen=0
        zip.append(Data("z".utf8))
        zip.append(comp)

        let parsed = try SteamContentManifest.parseDownloadedOrThrow(zip, depotKey: key)
        assertTrue(parsed.files.count == 1800, "Parsed all 1800 files")
        assertTrue(parsed.files[0].filename == "Content/Terraria_Asset_0001.xnb", "Decrypted filename")
    }

    static func testConnectorModelsAndSerialization() throws {
        let json = """
        {
          "games": [
            {
              "appID": 105600,
              "name": "Terraria",
              "installDir": "Terraria",
              "executableRelativePath": "Terraria.exe",
              "buildID": "14001234",
              "totalBytes": 420000000,
              "fileCount": 1200,
              "source": "steam_desktop",
              "detectedAPI": "openGL",
              "isDotNetCLR": true
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(ConnectorGamesResponse.self, from: Data(json.utf8))
        assertTrue(decoded.games.count == 1, "Decoded connector games")
        let mapped = decoded.games[0].toSteamGame()
        assertTrue(mapped.isAvailableOnHost, "Mapped host availability")
        assertTrue(mapped.isPlayable, "Mapped playable")
        assertTrue(mapped.isDotNetCLR, "Mapped CLR flag")
        assertTrue(mapped.effectiveBackend == .openGLAngle, "Mapped OpenGL backend")
    }
}
