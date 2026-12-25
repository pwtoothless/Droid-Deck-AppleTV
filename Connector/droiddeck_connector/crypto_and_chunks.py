"""Cryptographic, Steam content manifest, and chunk decompression helpers.

Uses `cryptography` / `zstandard` when installed, OS native OpenSSL/CommonCrypto/BCrypt
or `compression.zstd` (Python 3.14+) when available, and includes a pure-Python AES-256
fallback so Windows, Linux, and macOS all work without mandatory third-party packages.
"""

from __future__ import annotations

import base64
import ctypes
import ctypes.util
import io
import lzma
import os
import platform
import shutil
import struct
import subprocess
import tempfile
import zipfile
import zlib
from dataclasses import dataclass, field
from typing import Optional

try:
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    from cryptography.hazmat.primitives import padding as sym_padding
    HAS_CRYPTOGRAPHY = True
except ImportError:
    HAS_CRYPTOGRAPHY = False


# ---------------------------------------------------------------------------
# OS-native C/hardware AES-256 accelerator (CommonCrypto / OpenSSL / BCrypt)
# ---------------------------------------------------------------------------

def _init_native_aes():
    sys_name = platform.system()
    if sys_name == "Darwin":
        for path in ("/usr/lib/system/libcommonCrypto.dylib", "/usr/lib/libSystem.B.dylib"):
            try:
                lib = ctypes.CDLL(path)
                fn = lib.CCCrypt
                fn.argtypes = [
                    ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
                    ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p,
                    ctypes.c_void_p, ctypes.c_size_t,
                    ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
                ]
                fn.restype = ctypes.c_int32

                def _darwin_decrypt(encrypted: bytes, depot_key: bytes) -> bytes:
                    iv_buf = (ctypes.c_ubyte * 16)()
                    iv_written = ctypes.c_size_t(0)
                    st1 = fn(1, 0, 2, depot_key, 32, None, encrypted[:16], 16, iv_buf, 16, ctypes.byref(iv_written))
                    if st1 != 0:
                        raise ValueError(f"CCCrypt IV decrypt failed ({st1})")
                    body = encrypted[16:]
                    out_cap = len(body) + 16
                    out_buf = (ctypes.c_ubyte * out_cap)()
                    out_written = ctypes.c_size_t(0)
                    st2 = fn(1, 0, 1, depot_key, 32, bytes(iv_buf), body, len(body), out_buf, out_cap, ctypes.byref(out_written))
                    if st2 != 0:
                        raise ValueError(f"CCCrypt CBC decrypt failed ({st2})")
                    return bytes(out_buf[:out_written.value])

                return _darwin_decrypt
            except OSError:
                continue

    if sys_name == "Linux":
        for name in ("libcrypto.so.3", "libcrypto.so.1.1", ctypes.util.find_library("crypto")):
            if not name:
                continue
            try:
                lib = ctypes.CDLL(name)
                ctx_new = lib.EVP_CIPHER_CTX_new
                ctx_new.restype = ctypes.c_void_p
                ctx_free = lib.EVP_CIPHER_CTX_free
                ctx_free.argtypes = [ctypes.c_void_p]
                aes_ecb = lib.EVP_aes_256_ecb
                aes_ecb.restype = ctypes.c_void_p
                aes_cbc = lib.EVP_aes_256_cbc
                aes_cbc.restype = ctypes.c_void_p
                dec_init = lib.EVP_DecryptInit_ex
                dec_init.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
                dec_init.restype = ctypes.c_int
                set_pad = lib.EVP_CIPHER_CTX_set_padding
                set_pad.argtypes = [ctypes.c_void_p, ctypes.c_int]
                set_pad.restype = ctypes.c_int
                dec_upd = lib.EVP_DecryptUpdate
                dec_upd.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.c_void_p, ctypes.c_int]
                dec_upd.restype = ctypes.c_int
                dec_fin = lib.EVP_DecryptFinal_ex
                dec_fin.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
                dec_fin.restype = ctypes.c_int

                def _openssl_decrypt(encrypted: bytes, depot_key: bytes) -> bytes:
                    ctx = ctx_new()
                    if not ctx:
                        raise RuntimeError("EVP_CIPHER_CTX_new failed")
                    try:
                        if dec_init(ctx, aes_ecb(), None, depot_key, None) != 1:
                            raise ValueError("EVP ECB init failed")
                        set_pad(ctx, 0)
                        iv_buf = (ctypes.c_ubyte * 32)()
                        l1 = ctypes.c_int(0)
                        if dec_upd(ctx, iv_buf, ctypes.byref(l1), encrypted[:16], 16) != 1:
                            raise ValueError("EVP ECB update failed")
                        iv = bytes(iv_buf[:16])

                        body = encrypted[16:]
                        if dec_init(ctx, aes_cbc(), None, depot_key, iv) != 1:
                            raise ValueError("EVP CBC init failed")
                        set_pad(ctx, 1)
                        out_buf = (ctypes.c_ubyte * (len(body) + 32))()
                        l2 = ctypes.c_int(0)
                        l3 = ctypes.c_int(0)
                        if dec_upd(ctx, out_buf, ctypes.byref(l2), body, len(body)) != 1:
                            raise ValueError("EVP CBC update failed")
                        tail_ptr = ctypes.byref(out_buf, l2.value)
                        if dec_fin(ctx, tail_ptr, ctypes.byref(l3)) != 1:
                            raise ValueError("EVP CBC final failed")
                        return bytes(out_buf[:l2.value + l3.value])
                    finally:
                        ctx_free(ctx)

                return _openssl_decrypt
            except (OSError, AttributeError):
                continue

    return None


_NATIVE_AES_DECRYPT = _init_native_aes()
HAS_FAST_AES = bool(HAS_CRYPTOGRAPHY or _NATIVE_AES_DECRYPT)

try:
    from compression import zstd as stdlib_zstd  # Python 3.14+
except ImportError:
    stdlib_zstd = None

try:
    import zstandard as thirdparty_zstd  # type: ignore
except ImportError:
    thirdparty_zstd = None


# ---------------------------------------------------------------------------
# Pure-Python AES-256 fallback (FIPS-197) so decryption works with zero deps
# ---------------------------------------------------------------------------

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
_INV_SBOX = tuple(_SBOX.index(i) for i in range(256))
_RCON = (0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36)


def _xtime(a: int) -> int:
    return ((a << 1) ^ 0x1B) & 0xFF if (a & 0x80) else (a << 1)


def _gmul(a: int, b: int) -> int:
    p = 0
    for _ in range(8):
        if b & 1:
            p ^= a
        hi = a & 0x80
        a = (a << 1) & 0xFF
        if hi:
            a ^= 0x1B
        b >>= 1
    return p


def _expand_key_256(key: bytes) -> list[list[int]]:
    if len(key) != 32:
        raise ValueError("AES-256 key must be 32 bytes")
    w = [list(key[i:i + 4]) for i in range(0, 32, 4)]
    for i in range(8, 60):
        temp = list(w[i - 1])
        if i % 8 == 0:
            temp = [_SBOX[temp[1]] ^ _RCON[(i // 8) - 1], _SBOX[temp[2]], _SBOX[temp[3]], _SBOX[temp[0]]]
        elif i % 8 == 4:
            temp = [_SBOX[b] for b in temp]
        prev = w[i - 8]
        w.append([prev[j] ^ temp[j] for j in range(4)])
    return [sum(w[r * 4:(r + 1) * 4], []) for r in range(15)]


def _aes256_decrypt_block(block: bytes, round_keys: list[list[int]]) -> bytes:
    s = list(block)

    def add_rk(rk: list[int]) -> None:
        for i in range(16):
            s[i] ^= rk[i]

    add_rk(round_keys[14])
    for r in range(13, 0, -1):
        # InvShiftRows (column-major 4x4)
        s[1], s[5], s[9], s[13] = s[13], s[1], s[5], s[9]
        s[2], s[6], s[10], s[14] = s[10], s[14], s[2], s[6]
        s[3], s[7], s[11], s[15] = s[7], s[11], s[15], s[3]
        for i in range(16):
            s[i] = _INV_SBOX[s[i]]
        add_rk(round_keys[r])
        # InvMixColumns
        for c in range(0, 16, 4):
            a0, a1, a2, a3 = s[c], s[c + 1], s[c + 2], s[c + 3]
            s[c] = _gmul(a0, 14) ^ _gmul(a1, 11) ^ _gmul(a2, 13) ^ _gmul(a3, 9)
            s[c + 1] = _gmul(a0, 9) ^ _gmul(a1, 14) ^ _gmul(a2, 11) ^ _gmul(a3, 13)
            s[c + 2] = _gmul(a0, 13) ^ _gmul(a1, 9) ^ _gmul(a2, 14) ^ _gmul(a3, 11)
            s[c + 3] = _gmul(a0, 11) ^ _gmul(a1, 13) ^ _gmul(a2, 9) ^ _gmul(a3, 14)

    s[1], s[5], s[9], s[13] = s[13], s[1], s[5], s[9]
    s[2], s[6], s[10], s[14] = s[10], s[14], s[2], s[6]
    s[3], s[7], s[11], s[15] = s[7], s[11], s[15], s[3]
    for i in range(16):
        s[i] = _INV_SBOX[s[i]]
    add_rk(round_keys[0])
    return bytes(s)


def _pkcs7_unpad(data: bytes) -> bytes:
    if not data or len(data) % 16 != 0:
        raise ValueError("Invalid PKCS7 block length")
    pad = data[-1]
    if pad < 1 or pad > 16 or any(b != pad for b in data[-pad:]):
        raise ValueError("Invalid PKCS7 padding")
    return data[:-pad]


def decrypt_steam_blob(encrypted: bytes, depot_key: bytes) -> bytes:
    """Decrypt Steam's 16-byte AES-256-ECB(IV) + AES-256-CBC(PKCS7) payload."""
    if len(depot_key) != 32 or len(encrypted) <= 16 or (len(encrypted) - 16) % 16 != 0:
        raise ValueError("Invalid encrypted Steam depot chunk or key")

    iv_cipher = encrypted[:16]
    body_cipher = encrypted[16:]

    if HAS_CRYPTOGRAPHY:
        dec_ecb = Cipher(algorithms.AES(depot_key), modes.ECB()).decryptor()
        iv = dec_ecb.update(iv_cipher) + dec_ecb.finalize()
        dec_cbc = Cipher(algorithms.AES(depot_key), modes.CBC(iv)).decryptor()
        padded = dec_cbc.update(body_cipher) + dec_cbc.finalize()
        unpadder = sym_padding.PKCS7(128).unpadder()
        return unpadder.update(padded) + unpadder.finalize()

    if _NATIVE_AES_DECRYPT is not None:
        return _NATIVE_AES_DECRYPT(encrypted, depot_key)

    rks = _expand_key_256(depot_key)
    iv = _aes256_decrypt_block(iv_cipher, rks)
    prev = iv
    out = bytearray()
    for off in range(0, len(body_cipher), 16):
        blk = body_cipher[off:off + 16]
        dec = _aes256_decrypt_block(blk, rks)
        out.extend(dec[j] ^ prev[j] for j in range(16))
        prev = blk
    return _pkcs7_unpad(bytes(out))


def steam_adler32(data: bytes) -> int:
    """Steam's modified Adler-32 (initial state a=0, b=0) matching dd_steam_adler32."""
    if not data:
        return 0
    return zlib.adler32(data, 0) & 0xFFFFFFFF


def has_zstd_support() -> bool:
    return bool(stdlib_zstd or thirdparty_zstd or shutil.which("zstd"))


def decompress_zstd(payload: bytes) -> bytes:
    """Decompress a Zstandard frame (ignoring optional trailing Steam footer bytes)."""
    if stdlib_zstd is not None:
        decomp = stdlib_zstd.ZstdDecompressor()
        return decomp.decompress(payload)
    if thirdparty_zstd is not None:
        dctx = thirdparty_zstd.ZstdDecompressor()
        with dctx.stream_reader(io.BytesIO(payload)) as reader:
            return reader.read()
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        with tempfile.NamedTemporaryFile(delete=False) as tf:
            tf.write(payload)
            in_path = tf.name
        try:
            proc = subprocess.run([zstd_bin, "-d", "-c", in_path], capture_output=True, check=True)
            return proc.stdout
        finally:
            try:
                os.unlink(in_path)
            except OSError:
                pass
    raise RuntimeError(
        "Zstandard support is required for VSZa Steam chunks on Python < 3.14. "
        "Install `zstandard` (`pip install zstandard`) or the `zstd` CLI."
    )


def decompress_steam_chunk(decrypted: bytes, expected_size: int) -> bytes:
    """Decompress a decrypted Steam CDN chunk (PKzip, VSZa Zstd, VZa LZMA1, or raw)."""
    if decrypted.startswith(b"PK\x03\x04"):
        with zipfile.ZipFile(io.BytesIO(decrypted)) as zf:
            names = zf.namelist()
            if not names:
                raise ValueError("Empty zip chunk")
            return zf.read(names[0])

    if len(decrypted) > 8 and decrypted[:4] == b"VSZa":
        out = decompress_zstd(decrypted[8:])
        if len(out) != expected_size:
            raise ValueError(f"VSZa decompressed size mismatch ({len(out)} != {expected_size})")
        return out

    if len(decrypted) > 22 and decrypted[:3] == b"VZa" and decrypted[-2:] == b"zv":
        props = decrypted[7:12]
        comp = decrypted[12:-10]
        alone_hdr = props + struct.pack("<Q", expected_size)
        out = lzma.decompress(alone_hdr + comp, format=lzma.FORMAT_ALONE)
        if len(out) != expected_size:
            raise ValueError(f"VZa decompressed size mismatch ({len(out)} != {expected_size})")
        return out

    if len(decrypted) == expected_size:
        return decrypted

    raise ValueError("Unsupported Steam chunk compression header")


# ---------------------------------------------------------------------------
# Steam Content Manifest protobuf parser (matching SteamContentManifest.swift)
# ---------------------------------------------------------------------------

_PAYLOAD_MAGIC = 0x71F617D0
_METADATA_MAGIC = 0x1F4812BE
_SIGNATURE_MAGIC = 0x1B81B817
_END_MAGIC = 0x32C415AB


@dataclass
class DepotChunkInfo:
    sha1: bytes
    crc32: int
    offset: int
    original_size: int
    compressed_size: int

    @property
    def sha_hex(self) -> str:
        return self.sha1.hex()


@dataclass
class DepotFileEntry:
    filename: str
    size: int
    flags: int
    chunks: list[DepotChunkInfo] = field(default_factory=list)
    link_target: str = ""

    @property
    def is_directory(self) -> bool:
        return (self.flags & 64) != 0


@dataclass
class SteamContentManifest:
    depot_id: int = 0
    manifest_gid: int = 0
    filenames_encrypted: bool = False
    files: list[DepotFileEntry] = field(default_factory=list)


def _decode_proto_fields(data: bytes) -> list[tuple[int, int, int, bytes]]:
    fields: list[tuple[int, int, int, bytes]] = []
    pos = 0
    n = len(data)

    def read_varint(p: int) -> tuple[int, int]:
        val = 0
        shift = 0
        while p < n:
            b = data[p]
            p += 1
            val |= (b & 0x7F) << shift
            if not (b & 0x80):
                return val, p
            shift += 7
        raise ValueError("Truncated varint")

    while pos < n:
        tag, pos = read_varint(pos)
        field_num = tag >> 3
        wire_type = tag & 0x7
        if wire_type == 0:
            v, pos = read_varint(pos)
            fields.append((field_num, wire_type, v, b""))
        elif wire_type == 1:
            v = struct.unpack_from("<Q", data, pos)[0]
            pos += 8
            fields.append((field_num, wire_type, v, b""))
        elif wire_type == 2:
            ln, pos = read_varint(pos)
            blob = data[pos:pos + ln]
            pos += ln
            fields.append((field_num, wire_type, 0, blob))
        elif wire_type == 5:
            v = struct.unpack_from("<I", data, pos)[0]
            pos += 4
            fields.append((field_num, wire_type, v, b""))
        else:
            break
    return fields


def parse_content_manifest(raw_or_zip: bytes, depot_key: Optional[bytes]) -> SteamContentManifest:
    if raw_or_zip.startswith(b"PK\x03\x04"):
        with zipfile.ZipFile(io.BytesIO(raw_or_zip)) as zf:
            names = zf.namelist()
            if not names:
                raise ValueError("Empty manifest zip")
            raw = zf.read(names[0])
    else:
        raw = raw_or_zip

    manifest = SteamContentManifest()
    have_payload = False
    have_meta = False
    pos = 0
    while pos + 4 <= len(raw):
        magic = struct.unpack_from("<I", raw, pos)[0]
        pos += 4
        if magic == _END_MAGIC:
            break
        if pos + 4 > len(raw):
            raise ValueError("Truncated manifest section length")
        ln = struct.unpack_from("<I", raw, pos)[0]
        pos += 4
        sec = raw[pos:pos + ln]
        pos += ln
        if magic == _PAYLOAD_MAGIC:
            have_payload = True
            for fnum, _, _, blob in _decode_proto_fields(sec):
                if fnum == 1:
                    manifest.files.append(_parse_file_mapping(blob))
        elif magic == _METADATA_MAGIC:
            have_meta = True
            for fnum, _, val, _ in _decode_proto_fields(sec):
                if fnum == 1:
                    manifest.depot_id = val
                elif fnum == 2:
                    manifest.manifest_gid = val
                elif fnum == 4:
                    manifest.filenames_encrypted = val != 0
        elif magic == _SIGNATURE_MAGIC:
            continue
        else:
            raise ValueError(f"Unknown manifest section magic: 0x{magic:08x}")

    if not (have_payload and have_meta):
        raise ValueError("Incomplete Steam content manifest")

    if manifest.filenames_encrypted:
        if not depot_key or len(depot_key) != 32:
            raise ValueError("Depot key required to decrypt manifest filenames")
        for f in manifest.files:
            plain = decrypt_steam_blob(base64.b64decode(f.filename.strip()), depot_key)
            f.filename = plain.rstrip(b"\x00").decode("utf-8", errors="replace").replace("\\", "/")
            if f.link_target:
                plain_link = decrypt_steam_blob(base64.b64decode(f.link_target.strip()), depot_key)
                f.link_target = plain_link.rstrip(b"\x00").decode("utf-8", errors="replace").replace("\\", "/")
        manifest.filenames_encrypted = False

    return manifest


def _parse_file_mapping(blob: bytes) -> DepotFileEntry:
    filename = ""
    size = 0
    flags = 0
    chunks: list[DepotChunkInfo] = []
    link_target = ""
    for fnum, _, val, sub in _decode_proto_fields(blob):
        if fnum == 1:
            filename = sub.decode("utf-8", errors="replace").replace("\\", "/")
        elif fnum == 2:
            size = val
        elif fnum == 3:
            flags = val
        elif fnum == 6:
            chunks.append(_parse_chunk(sub))
        elif fnum == 7:
            link_target = sub.decode("utf-8", errors="replace").replace("\\", "/")
    return DepotFileEntry(filename=filename, size=size, flags=flags, chunks=chunks, link_target=link_target)


def _parse_chunk(blob: bytes) -> DepotChunkInfo:
    sha = b""
    crc = 0
    offset = 0
    orig = 0
    comp = 0
    for fnum, _, val, sub in _decode_proto_fields(blob):
        if fnum == 1:
            sha = sub
        elif fnum == 2:
            crc = val
        elif fnum == 3:
            offset = val
        elif fnum == 4:
            orig = val
        elif fnum == 5:
            comp = val
    return DepotChunkInfo(sha1=sha, crc32=crc, offset=offset, original_size=orig, compressed_size=comp)
