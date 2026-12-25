"""Cross-platform Steam library discovery and PE32+ executable inspection."""

from __future__ import annotations

import json
import os
import platform
import struct
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Any, Optional

from .vdf import get_ci, parse_vdf


@dataclass
class DiscoveredGame:
    appID: int
    name: str
    installDir: str
    executableRelativePath: Optional[str]
    buildID: Optional[str]
    totalBytes: int
    fileCount: int
    source: str  # "steam_desktop" or "connector_library"
    detectedAPI: str  # "openGL", "vulkan", "directX9WithWineD3D", "directXUnsupported", "unknown"
    isDotNetCLR: bool
    installPath: str

    def to_api_dict(self) -> dict[str, Any]:
        d = asdict(self)
        d.pop("installPath", None)
        return d


def default_connector_library_dir() -> Path:
    env = os.environ.get("DROIDDECK_LIBRARY_DIR")
    if env:
        return Path(env).expanduser().resolve()
    return (Path.home() / "DroidDeckLibrary").resolve()


def _windows_steam_roots() -> list[Path]:
    roots: list[Path] = []
    if platform.system() == "Windows":
        try:
            import winreg  # type: ignore

            for hive, subkey, name in (
                (winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam", "SteamPath"),
                (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Valve\Steam", "InstallPath"),
                (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Valve\Steam", "InstallPath"),
            ):
                try:
                    with winreg.OpenKey(hive, subkey) as k:
                        val, _ = winreg.QueryValueEx(k, name)
                        if val:
                            roots.append(Path(str(val)))
                except OSError:
                    pass
        except ImportError:
            pass
    for fallback in (
        Path(os.environ.get("PROGRAMFILES(X86)", r"C:\Program Files (x86)")) / "Steam",
        Path(os.environ.get("PROGRAMFILES", r"C:\Program Files")) / "Steam",
    ):
        roots.append(fallback)
    return roots


def discover_steam_library_folders(
    extra_steam_roots: Optional[list[Path]] = None,
    include_default_steam_roots: bool = True,
) -> list[Path]:
    """Return all Steam `steamapps` folders found on Windows, macOS, or Linux."""
    candidates: list[Path] = []
    if extra_steam_roots:
        candidates.extend(extra_steam_roots)

    if include_default_steam_roots:
        sys_name = platform.system()
        home = Path.home()
        if sys_name == "Windows":
            candidates.extend(_windows_steam_roots())
        elif sys_name == "Darwin":
            candidates.append(home / "Library" / "Application Support" / "Steam")
        else:
            candidates.extend([
                home / ".local" / "share" / "Steam",
                home / ".steam" / "steam",
                home / ".steam" / "root",
                home / ".var" / "app" / "com.valvesoftware.Steam" / ".local" / "share" / "Steam",
            ])

    steamapps_dirs: list[Path] = []
    seen: set[Path] = set()

    def add_steamapps(p: Path) -> None:
        sa = p if p.name.lower() == "steamapps" else p / "steamapps"
        try:
            resolved = sa.resolve()
        except OSError:
            resolved = sa
        if resolved not in seen and resolved.is_dir():
            seen.add(resolved)
            steamapps_dirs.append(resolved)

    for root in candidates:
        add_steamapps(root)
        lib_vdf = (root if root.name.lower() == "steamapps" else root / "steamapps") / "libraryfolders.vdf"
        if lib_vdf.is_file():
            try:
                parsed = parse_vdf(lib_vdf.read_text(encoding="utf-8", errors="replace"))
                folders_node = get_ci(parsed, "libraryfolders") or parsed
                if isinstance(folders_node, dict):
                    for val in folders_node.values():
                        if isinstance(val, dict):
                            p = get_ci(val, "path")
                            if isinstance(p, str) and p:
                                add_steamapps(Path(p))
                        elif isinstance(val, str) and os.path.sep in val:
                            add_steamapps(Path(val))
            except OSError:
                pass

    return steamapps_dirs


def inspect_pe_executable(exe_path: Path) -> tuple[str, bool]:
    """Inspect a Windows PE32/PE32+ file for graphics API imports and .NET CLR header.

    Returns (detected_api, is_dotnet_clr).
    """
    try:
        data = exe_path.read_bytes()
    except OSError:
        return "unknown", False

    if len(data) < 0x100 or data[:2] != b"MZ":
        return "unknown", False
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off:pe_off + 4] != b"PE\x00\x00":
        return "unknown", False

    num_sections = struct.unpack_from("<H", data, pe_off + 6)[0]
    opt_size = struct.unpack_from("<H", data, pe_off + 20)[0]
    opt_off = pe_off + 24
    if opt_off + 2 > len(data):
        return "unknown", False

    opt_magic = struct.unpack_from("<H", data, opt_off)[0]
    is_pe32_plus = opt_magic == 0x020B
    dd_base = opt_off + (112 if is_pe32_plus else 96)
    num_dd_off = opt_off + (108 if is_pe32_plus else 92)
    if num_dd_off + 4 > len(data):
        return "unknown", False
    num_dd = min(16, struct.unpack_from("<I", data, num_dd_off)[0])

    is_clr = False
    if num_dd > 14 and dd_base + 15 * 8 <= len(data):
        clr_rva, clr_sz = struct.unpack_from("<II", data, dd_base + 14 * 8)
        if clr_rva != 0 and clr_sz != 0:
            is_clr = True

    import_rva = 0
    if num_dd > 1 and dd_base + 16 <= len(data):
        import_rva, _ = struct.unpack_from("<II", data, dd_base + 8)

    sections: list[tuple[int, int, int, int]] = []
    sec_off = opt_off + opt_size
    for i in range(num_sections):
        off = sec_off + i * 40
        if off + 40 > len(data):
            break
        vsize, vaddr, raw_sz, raw_ptr = struct.unpack_from("<IIII", data, off + 8)
        sections.append((vaddr, max(vsize, raw_sz), raw_ptr, raw_sz))

    def rva_to_off(rva: int) -> Optional[int]:
        for vaddr, span, raw_ptr, _ in sections:
            if vaddr <= rva < vaddr + span:
                return raw_ptr + (rva - vaddr)
        return None

    imports: set[str] = set()
    if import_rva != 0:
        imp_off = rva_to_off(import_rva)
        if imp_off is not None:
            while imp_off + 20 <= len(data):
                orig_thunk, _, _, name_rva, first_thunk = struct.unpack_from("<IIIII", data, imp_off)
                if orig_thunk == 0 and name_rva == 0 and first_thunk == 0:
                    break
                name_off = rva_to_off(name_rva)
                if name_off is not None:
                    end = data.find(b"\x00", name_off, min(len(data), name_off + 256))
                    if end != -1:
                        imports.add(data[name_off:end].decode("ascii", errors="ignore").lower())
                imp_off += 20

    if any("vulkan" in dll for dll in imports):
        api = "vulkan"
    elif any("opengl32" in dll or "libgl" in dll for dll in imports):
        api = "openGL"
    elif any("d3d11" in dll or "d3d12" in dll or "dxgi" in dll for dll in imports):
        api = "directXUnsupported"
    elif any("d3d9" in dll for dll in imports):
        api = "directX9WithWineD3D"
    elif is_clr:
        api = "openGL"
    else:
        api = "unknown"

    return api, is_clr


def _find_best_executable(game_dir: Path, install_dir_name: str, preferred_exe: Optional[str] = None) -> Optional[str]:
    if preferred_exe:
        cand = game_dir / preferred_exe
        if cand.is_file():
            return preferred_exe.replace("\\", "/")

    for direct in (f"{install_dir_name}.exe", "Terraria.exe"):
        if (game_dir / direct).is_file():
            return direct

    top_exes = sorted(p for p in game_dir.iterdir() if p.is_file() and p.suffix.lower() == ".exe")
    if top_exes:
        return top_exes[0].name

    for root, _, files in os.walk(game_dir):
        for fname in sorted(files):
            if fname.lower().endswith(".exe"):
                rel = (Path(root) / fname).relative_to(game_dir)
                return str(rel).replace("\\", "/")
    return None


def _dir_stats(game_dir: Path) -> tuple[int, int]:
    total_bytes = 0
    file_count = 0
    for root, dirs, files in os.walk(game_dir):
        dirs[:] = [d for d in dirs if d != ".droiddeck_saves"]
        for fname in files:
            if fname == ".droiddeck_app.json":
                continue
            p = Path(root) / fname
            try:
                total_bytes += p.stat().st_size
                file_count += 1
            except OSError:
                pass
    return total_bytes, file_count


def _scan_steamapps_folder(steamapps_dir: Path, source: str) -> list[DiscoveredGame]:
    games: list[DiscoveredGame] = []
    common_dir = steamapps_dir / "common"
    if not common_dir.is_dir():
        return games

    for acf_path in sorted(steamapps_dir.glob("appmanifest_*.acf")):
        try:
            parsed = parse_vdf(acf_path.read_text(encoding="utf-8", errors="replace"))
        except OSError:
            continue
        state = get_ci(parsed, "AppState") or parsed
        if not isinstance(state, dict):
            continue
        appid_str = get_ci(state, "appid")
        install_dir = get_ci(state, "installdir")
        if not appid_str or not install_dir:
            continue
        try:
            appid = int(appid_str)
        except ValueError:
            continue

        # StateFlags bit 2 (4) = Fully Installed in Steam ACF format; also accept connector metadata.
        state_flags = get_ci(state, "StateFlags", default="4")
        try:
            if (int(state_flags) & 4) == 0:
                continue
        except ValueError:
            pass

        game_dir = common_dir / install_dir
        if not game_dir.is_dir():
            continue

        meta_file = game_dir / ".droiddeck_app.json"
        meta: dict[str, Any] = {}
        if meta_file.is_file():
            try:
                meta = json.loads(meta_file.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                meta = {}

        name = str(get_ci(state, "name") or meta.get("name") or install_dir)
        build_id = str(get_ci(state, "buildid") or meta.get("buildID") or "") or None
        preferred_exe = meta.get("executableRelativePath")
        exe_rel = _find_best_executable(game_dir, install_dir, preferred_exe=preferred_exe)
        if exe_rel and (game_dir / exe_rel).is_file():
            api, is_clr = inspect_pe_executable(game_dir / exe_rel)
        else:
            api, is_clr = ("openGL" if appid == 105600 else "unknown"), (appid == 105600)

        total_bytes, file_count = _dir_stats(game_dir)
        if file_count == 0:
            continue

        games.append(DiscoveredGame(
            appID=appid,
            name=name,
            installDir=install_dir,
            executableRelativePath=exe_rel,
            buildID=build_id,
            totalBytes=total_bytes,
            fileCount=file_count,
            source=meta.get("source", source),
            detectedAPI=api,
            isDotNetCLR=is_clr,
            installPath=str(game_dir),
        ))

    # Also pick up folders in connector_library that have .droiddeck_app.json without an .acf
    if source == "connector_library":
        known_dirs = {g.installDir for g in games}
        for sub in sorted(common_dir.iterdir()):
            if not sub.is_dir() or sub.name in known_dirs:
                continue
            meta_file = sub / ".droiddeck_app.json"
            if not meta_file.is_file():
                continue
            try:
                meta = json.loads(meta_file.read_text(encoding="utf-8"))
                appid = int(meta["appID"])
            except (OSError, ValueError, KeyError, json.JSONDecodeError):
                continue
            exe_rel = _find_best_executable(sub, sub.name, preferred_exe=meta.get("executableRelativePath"))
            if exe_rel and (sub / exe_rel).is_file():
                api, is_clr = inspect_pe_executable(sub / exe_rel)
            else:
                api, is_clr = ("openGL" if appid == 105600 else "unknown"), (appid == 105600)
            total_bytes, file_count = _dir_stats(sub)
            if file_count == 0:
                continue
            games.append(DiscoveredGame(
                appID=appid,
                name=str(meta.get("name", sub.name)),
                installDir=sub.name,
                executableRelativePath=exe_rel,
                buildID=meta.get("buildID"),
                totalBytes=total_bytes,
                fileCount=file_count,
                source="connector_library",
                detectedAPI=api,
                isDotNetCLR=is_clr,
                installPath=str(sub),
            ))

    return games


def discover_all_games(
    connector_library_dir: Optional[Path] = None,
    extra_steam_roots: Optional[list[Path]] = None,
    include_default_steam_roots: bool = True,
) -> list[DiscoveredGame]:
    """Scan the Connector's own library plus all local Steam desktop libraries."""
    lib_dir = (connector_library_dir or default_connector_library_dir()).resolve()
    connector_steamapps = lib_dir / "steamapps"
    by_appid: dict[int, DiscoveredGame] = {}

    if connector_steamapps.is_dir():
        for game in _scan_steamapps_folder(connector_steamapps, source="connector_library"):
            by_appid[game.appID] = game

    for steamapps in discover_steam_library_folders(
        extra_steam_roots=extra_steam_roots,
        include_default_steam_roots=include_default_steam_roots,
    ):
        if steamapps.resolve() == connector_steamapps.resolve():
            continue
        for game in _scan_steamapps_folder(steamapps, source="steam_desktop"):
            # Prefer an entry that actually has a Windows .exe (for Wine/Mono on Apple TV).
            existing = by_appid.get(game.appID)
            if existing is None:
                by_appid[game.appID] = game
            elif (not existing.executableRelativePath or not existing.executableRelativePath.lower().endswith(".exe")) and (
                game.executableRelativePath and game.executableRelativePath.lower().endswith(".exe")
            ):
                by_appid[game.appID] = game

    return sorted(by_appid.values(), key=lambda g: g.name.lower())
