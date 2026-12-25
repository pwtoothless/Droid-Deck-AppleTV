"""Unit and integration tests for DroidDeck Connector."""

from __future__ import annotations

import base64
import io
import json
import lzma
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from droiddeck_connector.crypto_and_chunks import (
    _aes256_decrypt_block,
    _expand_key_256,
    _pkcs7_unpad,
    decompress_steam_chunk,
    decrypt_steam_blob,
    parse_content_manifest,
    steam_adler32,
)
from droiddeck_connector.downloader import DownloadManager
from droiddeck_connector.server import ConnectorServer, DISCOVERY_MAGIC
from droiddeck_connector.steam_discovery import discover_all_games, inspect_pe_executable
from droiddeck_connector.vdf import get_ci, parse_vdf


# Pure-Python AES-256 encrypt helper for test vector generation (mirrors FIPS-197).
_SBOX = (
    0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
    0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
    0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
    0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
    0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
    0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
    0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
    0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
    0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
    0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
    0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
    0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
    0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
    0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
    0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
    0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
)


def _xtime(a: int) -> int:
    return ((a << 1) ^ 0x1B) & 0xFF if (a & 0x80) else (a << 1)


def _aes256_encrypt_block(block: bytes, rks: list[list[int]]) -> bytes:
    s = [block[i] ^ rks[0][i] for i in range(16)]
    for r in range(1, 14):
        s = [_SBOX[b] for b in s]
        s[1], s[5], s[9], s[13] = s[5], s[9], s[13], s[1]
        s[2], s[6], s[10], s[14] = s[10], s[14], s[2], s[6]
        s[3], s[7], s[11], s[15] = s[15], s[3], s[7], s[11]
        for c in range(0, 16, 4):
            a0, a1, a2, a3 = s[c], s[c + 1], s[c + 2], s[c + 3]
            t = a0 ^ a1 ^ a2 ^ a3
            s[c] ^= t ^ _xtime(a0 ^ a1)
            s[c + 1] ^= t ^ _xtime(a1 ^ a2)
            s[c + 2] ^= t ^ _xtime(a2 ^ a3)
            s[c + 3] ^= t ^ _xtime(a3 ^ a0)
        for i in range(16):
            s[i] ^= rks[r][i]
    s = [_SBOX[b] for b in s]
    s[1], s[5], s[9], s[13] = s[5], s[9], s[13], s[1]
    s[2], s[6], s[10], s[14] = s[10], s[14], s[2], s[6]
    s[3], s[7], s[11], s[15] = s[15], s[3], s[7], s[11]
    return bytes(s[i] ^ rks[14][i] for i in range(16))


def _encrypt_steam_blob(plain: bytes, key: bytes, iv: bytes) -> bytes:
    rks = _expand_key_256(key)
    iv_cipher = _aes256_encrypt_block(iv, rks)
    pad = 16 - (len(plain) % 16)
    padded = plain + bytes([pad] * pad)
    prev = iv
    body = bytearray()
    for off in range(0, len(padded), 16):
        xored = bytes(padded[off + j] ^ prev[j] for j in range(16))
        enc = _aes256_encrypt_block(xored, rks)
        body.extend(enc)
        prev = enc
    return iv_cipher + bytes(body)


def _varint(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def _proto_bytes(fnum: int, b: bytes) -> bytes:
    return _varint((fnum << 3) | 2) + _varint(len(b)) + b


def _proto_varint(fnum: int, v: int) -> bytes:
    return _varint((fnum << 3) | 0) + _varint(v)


def _proto_fixed32(fnum: int, v: int) -> bytes:
    return _varint((fnum << 3) | 5) + struct.pack("<I", v)


def _make_synthetic_pe_clr(path: Path) -> None:
    buf = bytearray(0x600)
    struct.pack_into("<H", buf, 0x00, 0x5A4D)
    struct.pack_into("<I", buf, 0x3C, 0x80)
    struct.pack_into("<I", buf, 0x80, 0x00004550)
    struct.pack_into("<H", buf, 0x84, 0x8664)
    struct.pack_into("<H", buf, 0x86, 1)
    struct.pack_into("<H", buf, 0x94, 0xF0)
    opt = 0x98
    struct.pack_into("<H", buf, opt, 0x020B)
    struct.pack_into("<I", buf, opt + 56, 0x2000)
    struct.pack_into("<I", buf, opt + 60, 0x200)
    struct.pack_into("<I", buf, opt + 108, 16)
    struct.pack_into("<II", buf, opt + 112 + 14 * 8, 0x1300, 0x48)
    path.write_bytes(bytes(buf))


class ConnectorTests(unittest.TestCase):
    def test_vdf_parsing_and_steam_discovery(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            steam_root = root / "Steam"
            sa = steam_root / "steamapps"
            ext_lib = root / "ExternalLibrary"
            ext_sa = ext_lib / "steamapps"
            (sa).mkdir(parents=True)
            (ext_sa / "common" / "Terraria").mkdir(parents=True)

            (sa / "libraryfolders.vdf").write_text(
                f'''"libraryfolders"
{{
    "0"
    {{
        "path" "{steam_root}"
    }}
    "1"
    {{
        "path" "{ext_lib}"
    }}
}}
''',
                encoding="utf-8",
            )
            (ext_sa / "appmanifest_105600.acf").write_text(
                '''"AppState"
{
    "appid" "105600"
    "name" "Terraria"
    "StateFlags" "4"
    "installdir" "Terraria"
    "buildid" "14001234"
}
''',
                encoding="utf-8",
            )
            _make_synthetic_pe_clr(ext_sa / "common" / "Terraria" / "Terraria.exe")
            (ext_sa / "common" / "Terraria" / "Content.xnb").write_bytes(b"XNBDATA")

            games = discover_all_games(
                connector_library_dir=root / "ConnLib",
                extra_steam_roots=[steam_root],
                include_default_steam_roots=False,
            )
            self.assertEqual(len(games), 1)
            g = games[0]
            self.assertEqual(g.appID, 105600)
            self.assertEqual(g.name, "Terraria")
            self.assertEqual(g.source, "steam_desktop")
            self.assertEqual(g.executableRelativePath, "Terraria.exe")
            self.assertTrue(g.isDotNetCLR)
            self.assertEqual(g.detectedAPI, "openGL")

            api, is_clr = inspect_pe_executable(ext_sa / "common" / "Terraria" / "Terraria.exe")
            self.assertEqual((api, is_clr), ("openGL", True))

            parsed = parse_vdf('"AppState" { "Name" "Terraria" }')
            self.assertEqual(get_ci(parsed, "appstate", "name"), "Terraria")

    def test_pure_python_aes_and_chunk_decompression(self) -> None:
        key = bytes(range(1, 33))
        iv = bytes(range(0x10, 0x20))
        plaintext = b"HelloTerraria!"
        blob = _encrypt_steam_blob(plaintext, key, iv)

        # Direct pure-Python block check
        rks = _expand_key_256(key)
        dec_iv = _aes256_decrypt_block(blob[:16], rks)
        self.assertEqual(dec_iv, iv)

        # Full Steam ECB+CBC blob decrypt
        self.assertEqual(decrypt_steam_blob(blob, key), plaintext)

        # Steam Adler32 (initial a=0, b=0)
        sample = b"HelloTerraria!"
        a = sum(sample) % 65521
        b = 0
        run = 0
        for byte in sample:
            run = (run + byte) % 65521
            b = (b + run) % 65521
        self.assertEqual(steam_adler32(sample), a | (b << 16))

        # VSZa Zstd frame with trailing footer bytes
        vsza = bytearray(b"VSZa\x01\x00\x00\x00")
        vsza.extend([0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x0E, 0x71, 0x00, 0x00])
        vsza.extend(plaintext)
        self.assertEqual(decompress_steam_chunk(bytes(vsza), len(plaintext)), plaintext)

        # VZa LZMA1 chunk (7-byte header + 5-byte props + raw LZMA1 + 8-byte trailer + 'zv')
        alone = lzma.compress(plaintext, format=lzma.FORMAT_ALONE)
        vza = b"VZa\x01\x02\x03\x04" + alone[:5] + alone[13:] + (b"\x00" * 8) + b"zv"
        self.assertEqual(decompress_steam_chunk(vza, len(plaintext)), plaintext)

    def test_remote_install_manifest_and_http_streaming(self) -> None:
        key = bytes(range(10, 42))
        iv = bytes(range(0x20, 0x30))
        exe_payload = b"MZ" + b"\x00" * 254 + b"TERRARIA_FAKE_EXE"
        sha = b"\xAA" * 20
        crc = steam_adler32(exe_payload)

        # Wrap exe_payload inside PKZIP chunk then encrypt
        zbuf = io.BytesIO()
        with zipfile.ZipFile(zbuf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("chunk", exe_payload)
        enc_chunk = _encrypt_steam_blob(zbuf.getvalue(), key, iv)

        enc_name = base64.b64encode(_encrypt_steam_blob(b"Terraria.exe\x00", key, iv)).decode("ascii")
        chunk_msg = (
            _proto_bytes(1, sha)
            + _proto_fixed32(2, crc)
            + _proto_varint(3, 0)
            + _proto_varint(4, len(exe_payload))
            + _proto_varint(5, len(enc_chunk))
        )
        file_msg = (
            _proto_bytes(1, enc_name.encode("utf-8"))
            + _proto_varint(2, len(exe_payload))
            + _proto_varint(3, 0)
            + _proto_bytes(6, chunk_msg)
        )
        payload_sec = _proto_bytes(1, file_msg)
        meta_sec = _proto_varint(1, 105601) + _proto_varint(2, 777) + _proto_varint(4, 1)
        raw_manifest = (
            struct.pack("<II", 0x71F617D0, len(payload_sec)) + payload_sec
            + struct.pack("<II", 0x1F4812BE, len(meta_sec)) + meta_sec
            + struct.pack("<I", 0x32C415AB)
        )

        # Verify manifest parse directly
        parsed_m = parse_content_manifest(raw_manifest, key)
        self.assertEqual(parsed_m.files[0].filename, "Terraria.exe")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            srv = ConnectorServer(
                host="127.0.0.1",
                port=0,
                discovery_port=0,
                library_dir=root / "ConnectorLib",
                extra_steam_roots=[],
                include_default_steam_roots=False,
            )
            # Inject mock fetcher into DownloadManager
            manifest_url = "https://mock.cdn/depot/105601/manifest/777/5"
            chunk_url = f"https://mock.cdn/depot/105601/chunk/{sha.hex()}"
            srv.state.downloads = DownloadManager(
                srv.state.library_dir,
                fetch_fn=lambda url: raw_manifest if url == manifest_url else enc_chunk,
            )
            srv.start_background()
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            try:
                base = f"http://127.0.0.1:{srv.port}"

                # 1. Health check
                with opener.open(f"{base}/api/v1/health") as r:
                    health = json.loads(r.read().decode("utf-8"))
                self.assertEqual(health["service"], "droiddeck-connector")

                # 2. Trigger remote install via POST /api/v1/install
                req_payload = {
                    "appID": 105600,
                    "name": "Terraria",
                    "installDir": "Terraria",
                    "executable": "Terraria.exe",
                    "buildID": "999",
                    "cdnServers": ["https://mock.cdn"],
                    "depots": [{
                        "depotID": 105601,
                        "manifestID": 777,
                        "manifestRequestCode": 0,
                        "depotKeyBase64": base64.b64encode(key).decode("ascii"),
                    }],
                }
                req = urllib.request.Request(
                    f"{base}/api/v1/install",
                    data=json.dumps(req_payload).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with opener.open(req) as r:
                    self.assertEqual(r.status, 202)

                # Poll job until complete
                deadline = time.time() + 5.0
                job = None
                while time.time() < deadline:
                    with opener.open(f"{base}/api/v1/jobs/105600") as r:
                        job = json.loads(r.read().decode("utf-8"))
                    if job["state"] in ("complete", "failed"):
                        break
                    time.sleep(0.05)
                self.assertIsNotNone(job)
                self.assertEqual(job["state"], "complete", job)

                # 3. Verify game shows up in /api/v1/games & /manifest
                with opener.open(f"{base}/api/v1/games") as r:
                    games = json.loads(r.read().decode("utf-8"))["games"]
                self.assertEqual(len(games), 1)
                self.assertEqual(games[0]["appID"], 105600)

                # 4. Verify HTTP Range streaming of Terraria.exe
                range_req = urllib.request.Request(
                    f"{base}/api/v1/games/105600/files/Terraria.exe",
                    headers={"Range": "bytes=256-272"},
                )
                with opener.open(range_req) as r:
                    self.assertEqual(r.status, 206)
                    self.assertEqual(r.read(), b"TERRARIA_FAKE_EXE")

                # 5. Save upload + download roundtrip
                save_req = urllib.request.Request(
                    f"{base}/api/v1/games/105600/saves/Worlds/world1.wld",
                    data=b"WORLD_SAVE_DATA",
                    method="POST",
                )
                with opener.open(save_req) as r:
                    self.assertEqual(r.status, 200)
                with opener.open(f"{base}/api/v1/games/105600/saves/Worlds/world1.wld") as r:
                    self.assertEqual(r.read(), b"WORLD_SAVE_DATA")
            finally:
                srv.stop()

    def test_udp_discovery_responder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # Pick a free UDP port
            probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            probe.bind(("127.0.0.1", 0))
            udp_port = probe.getsockname()[1]
            probe.close()

            srv = ConnectorServer(
                host="127.0.0.1",
                port=0,
                discovery_port=udp_port,
                library_dir=Path(tmp) / "Lib",
                extra_steam_roots=[],
                include_default_steam_roots=False,
            )
            srv.start_background()
            try:
                time.sleep(0.1)
                cli = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                cli.settimeout(2.0)
                cli.sendto(DISCOVERY_MAGIC, ("127.0.0.1", udp_port))
                data, _ = cli.recvfrom(4096)
                cli.close()
                info = json.loads(data.decode("utf-8"))
                self.assertEqual(info["service"], "droiddeck-connector")
                self.assertEqual(info["httpPort"], srv.port)
            finally:
                srv.stop()


if __name__ == "__main__":
    unittest.main()
