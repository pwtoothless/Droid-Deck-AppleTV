import CommonCrypto
import XCTest
@testable import DroidDeckTV

final class RuntimeAndSteamTests: XCTestCase {
    func testVDFTextAndBinaryParsing() {
        let vdfText = """
        "AppInfo"
        {
            "common"
            {
                "name" "Terraria"
                "type" "Game"
            }
            "config"
            {
                "installdir" "Terraria"
            }
        }
        """
        let roots = VDFParser.parseText(vdfText)
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots.first?["common", "name"]?.value, "Terraria")
        XCTAssertEqual(roots.first?["config", "installdir"]?.value, "Terraria")

        // Binary VDF: 0x00 "app" { 0x01 "name" "Terraria" 0x02 "appid" 105600 0x08 } 0x08
        var bin = Data([0x00])
        bin.append(Data("app\0".utf8))
        bin.append(0x01)
        bin.append(Data("name\0Terraria\0".utf8))
        bin.append(0x02)
        bin.append(Data("appid\0".utf8))
        var appIdLE = Int32(105600).littleEndian
        bin.append(Data(bytes: &appIdLE, count: 4))
        bin.append(contentsOf: [0x08, 0x08])

        let parsed = VDFParser.parseBinary(bin)
        XCTAssertEqual(parsed?["name"]?.value, "Terraria")
        XCTAssertEqual(parsed?["appid"]?.uintValue, 105600)
    }

    func testPEInspectorDetectsOpenGLVulkanAndDotNet() {
        let glPE = makeSyntheticPE(imports: ["KERNEL32.dll", "opengl32.dll"], isDotNet: false)
        let glReport = PEInspector.inspect(data: glPE)
        XCTAssertEqual(glReport?.architecture, .x86_64)
        XCTAssertEqual(glReport?.detectedAPI, .openGL)
        XCTAssertEqual(glReport?.recommendedBackend, .openGLAngle)

        let vkPE = makeSyntheticPE(imports: ["KERNEL32.dll", "vulkan-1.dll"], isDotNet: false)
        let vkReport = PEInspector.inspect(data: vkPE)
        XCTAssertEqual(vkReport?.detectedAPI, .vulkan)
        XCTAssertEqual(vkReport?.recommendedBackend, .vulkanMoltenVK)

        let terrariaLikePE = makeSyntheticPE(imports: ["mscoree.dll"], isDotNet: true)
        let clrReport = PEInspector.inspect(data: terrariaLikePE)
        XCTAssertTrue(clrReport?.isDotNetCLR ?? false)
        XCTAssertEqual(clrReport?.recommendedBackend, .openGLAngle)
    }

    func testSteamAuthQRParsingAndJWTSteamID() throws {
        var qrProto = Data()
        ProtoWire.appendVarint(&qrProto, field: 1, value: 987654321)
        ProtoWire.appendString(&qrProto, field: 2, value: "https://s.team/q/1/abc123")
        ProtoWire.appendBytes(&qrProto, field: 3, value: Data([1, 2, 3, 4]))
        ProtoWire.appendFixed32(&qrProto, field: 4, value: Float(3.5).bitPattern)

        let challenge = try SteamAuthService.parseBeginQRResponse(qrProto)
        XCTAssertEqual(challenge.clientID, 987654321)
        XCTAssertEqual(challenge.challengeURL, "https://s.team/q/1/abc123")
        XCTAssertEqual(challenge.pollIntervalSeconds, 3.5, accuracy: 0.01)

        let header = Data(#"{"alg":"EdDSA"}"#.utf8).base64EncodedString()
        let payload = Data(#"{"sub":"76561198000000001"}"#.utf8).base64EncodedString()
        let fakeJWT = "\(header).\(payload).sig"

        var pollProto = Data()
        ProtoWire.appendString(&pollProto, field: 3, value: fakeJWT)
        ProtoWire.appendString(&pollProto, field: 6, value: "terraria_player")

        let pollResult = SteamAuthService.parsePollResponse(pollProto)
        if case .authenticated(let acct, let token) = pollResult {
            XCTAssertEqual(acct.steamID, 76561198000000001)
            XCTAssertEqual(acct.accountName, "terraria_player")
            XCTAssertEqual(token, fakeJWT)
        } else {
            XCTFail("Expected authenticated result")
        }
    }

    func testDepotChunkDecryptionAndSHA1() throws {
        let key = Data((0..<32).map { UInt8($0 + 1) })
        let iv = Data((0..<16).map { UInt8($0 + 0x10) })
        let plaintext = Data("Terraria FNA content chunk payload!".utf8)

        let encIV = try aesEncrypt(iv, key: key, iv: nil, ecb: true)
        let encBody = try aesEncrypt(plaintext, key: key, iv: iv, ecb: false)
        let combined = encIV + encBody

        let decrypted = try SteamCDNDownloader.decryptDepotChunk(combined, depotKey: key)
        XCTAssertEqual(decrypted, plaintext)
        XCTAssertEqual(SteamCDNDownloader.sha1Digest(decrypted), SteamCDNDownloader.sha1Digest(plaintext))
    }

    func testNoJitFEXAndDynamicBackends() throws {
        let bridge = DDRuntimeBridge(sandboxRoot: NSTemporaryDirectory())
        let outcome = bridge.launchPEData(
            AppViewModel.makeX64ExitTestPE(),
            backend: .openGLAngle,
            layer: nil,
            width: 1280,
            height: 720,
            maxInstructions: 5_000
        )
        XCTAssertTrue(outcome.ok, outcome.statusMessage)
        XCTAssertEqual(outcome.exitCode, 42)
        XCTAssertGreaterThan(outcome.instructionsExecuted, 0)
        XCTAssertEqual(bridge.activeGraphicsBackend(), .openGLAngle)

        // Switching to Vulkan must unload OpenGL cleanly and make Vulkan exclusive.
        try bridge.loadGraphicsBackend(.vulkanMoltenVK, layer: nil, width: 1280, height: 720)
        XCTAssertEqual(bridge.activeGraphicsBackend(), .vulkanMoltenVK)

        bridge.unloadGraphicsBackend()
        XCTAssertEqual(bridge.activeGraphicsBackend(), .none)
    }

    func testSteamChunkVSZaDecompressionAndAdler32() throws {
        let payload = Data("HelloTerraria!".utf8)  // 14 bytes
        let expectedAdler = DDRuntimeBridge.steamAdler32(payload)
        XCTAssertNotEqual(expectedAdler, 0)

        var vsza = Data("VSZa".utf8)
        vsza.append(contentsOf: [0x01, 0x00, 0x00, 0x00])
        // Minimal valid Zstd frame with 1 uncompressed raw block of 14 bytes:
        // Magic LE(0xFD2FB528), FHD=0x20, FCS=14, BlockHeader=(14<<3)|1 = 0x71 (24-bit LE)
        vsza.append(contentsOf: [0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x0E, 0x71, 0x00, 0x00])
        vsza.append(payload)

        let decoded = try DDRuntimeBridge.decompressSteamChunk(
            vsza,
            expectedSize: UInt32(payload.count),
            expectedAdler32: expectedAdler
        )
        XCTAssertEqual(decoded, payload)
    }

    func testConnectorRemoteGameMappingAndURLNormalization() throws {
        let remote = ConnectorRemoteGame(
            appID: 105600,
            name: "Terraria",
            installDir: "Terraria",
            executableRelativePath: "Terraria.exe",
            buildID: "14001234",
            totalBytes: 400_000_000,
            fileCount: 1000,
            source: "steam_desktop",
            detectedAPI: "openGL",
            isDotNetCLR: true
        )
        let game = remote.toSteamGame()
        XCTAssertTrue(game.isAvailableOnHost)
        XCTAssertTrue(game.isPlayable)
        XCTAssertEqual(game.remoteHostSource, "steam_desktop")
        XCTAssertEqual(game.effectiveBackend, .openGLAngle)

        XCTAssertEqual(
            AppViewModel.normalizedConnectorURL(from: "192.168.1.42")?.absoluteString,
            "http://192.168.1.42:8765"
        )
        XCTAssertEqual(
            AppViewModel.normalizedConnectorURL(from: "http://192.168.1.42:9000")?.absoluteString,
            "http://192.168.1.42:9000"
        )
    }

    func testOwnedGamesAndPackageAppIDParsing() throws {
        var ownedGame1 = Data()
        ProtoWire.appendVarint(&ownedGame1, field: 1, value: 105600)
        ProtoWire.appendString(&ownedGame1, field: 2, value: "Terraria")
        ProtoWire.appendVarint(&ownedGame1, field: 4, value: 185) // playtime_forever
        ProtoWire.appendVarint(&ownedGame1, field: 11, value: 1700000000) // rtime_last_played

        var ownedGame2 = Data()
        ProtoWire.appendVarint(&ownedGame2, field: 1, value: 413150)
        ProtoWire.appendString(&ownedGame2, field: 2, value: "Stardew Valley")

        var ownedResp = Data()
        ProtoWire.appendVarint(&ownedResp, field: 1, value: 2)
        ProtoWire.appendBytes(&ownedResp, field: 2, value: ownedGame1)
        ProtoWire.appendBytes(&ownedResp, field: 2, value: ownedGame2)

        let ownedGames = SteamCMClient.parseOwnedGamesResponse(ownedResp)
        XCTAssertEqual(ownedGames.count, 2)
        XCTAssertEqual(ownedGames[0].appID, 105600)
        XCTAssertEqual(ownedGames[0].playtimeMinutes, 185)
        XCTAssertNotNil(ownedGames[0].lastPlayed)
        XCTAssertEqual(ownedGames[1].appID, 413150)
        XCTAssertEqual(ownedGames[1].name, "Stardew Valley")

        let pkgVDF = "\"packageinfo\" { \"appids\" { \"0\" \"105600\" \"1\" \"413150\" } }"
        var pkgEntry = Data()
        ProtoWire.appendVarint(&pkgEntry, field: 1, value: 12345)
        ProtoWire.appendString(&pkgEntry, field: 5, value: pkgVDF)
        var pkgResp = Data()
        ProtoWire.appendBytes(&pkgResp, field: 3, value: pkgEntry) // field 3 = packages
        XCTAssertEqual(SteamCMClient.parsePICSPackageAppIDs(pkgResp), [105600, 413150])

        XCTAssertTrue(SteamCMClient.isMacOnlyOSList("macos"))
        XCTAssertTrue(SteamCMClient.isMacOnlyOSList("osx"))
        XCTAssertFalse(SteamCMClient.isMacOnlyOSList("windows,macos"))
        XCTAssertFalse(SteamCMClient.isMacOnlyOSList("linux"))
        XCTAssertFalse(SteamCMClient.isMacOnlyOSList(""))
    }

    // MARK: - Test Helpers

    private func aesEncrypt(_ data: Data, key: Data, iv: Data?, ecb: Bool) throws -> Data {
        let outCap = data.count + kCCBlockSizeAES128
        var out = Data(count: outCap)
        var outLen: size_t = 0
        let opts: CCOptions = ecb ? CCOptions(kCCOptionECBMode) : CCOptions(kCCOptionPKCS7Padding)
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    let ivPtr = iv?.withUnsafeBytes { $0.baseAddress }
                    return CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        opts,
                        keyPtr.baseAddress,
                        key.count,
                        ivPtr,
                        inPtr.baseAddress,
                        data.count,
                        outPtr.baseAddress,
                        outCap,
                        &outLen
                    )
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        out.count = outLen
        return out
    }

    private func makeSyntheticPE(imports: [String], isDotNet: Bool) -> Data {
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
        w32(opt + 112 + 8, 0x1000)  // Import dir RVA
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

        var nameCursor = 0x300
        for (idx, dll) in imports.enumerated() {
            let descOff = 0x200 + idx * 20
            let nameRVA = UInt32(0x1000 + (nameCursor - 0x200))
            w32(descOff + 12, nameRVA)
            w32(descOff + 16, 0x1200)
            let bytes = Data((dll + "\0").utf8)
            data.replaceSubrange(nameCursor..<(nameCursor + bytes.count), with: bytes)
            nameCursor += bytes.count
        }
        return data
    }
}
