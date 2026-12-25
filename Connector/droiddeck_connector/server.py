"""Cross-platform HTTP + UDP LAN discovery server for DroidDeck Connector."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import shutil
import socket
import threading
import urllib.parse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Optional

from . import __version__
from .crypto_and_chunks import HAS_FAST_AES, has_zstd_support
from .downloader import DownloadManager
from .steam_discovery import (
    DiscoveredGame,
    default_connector_library_dir,
    discover_all_games,
    discover_steam_library_folders,
)

DISCOVERY_PORT = 8766
DISCOVERY_MAGIC = b"DROIDDECK_DISCOVER_V1"


def get_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 80))
            return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"


def _safe_relpath(raw: str) -> Optional[Path]:
    decoded = urllib.parse.unquote(raw).lstrip("/")
    if not decoded:
        return None
    parts = [p for p in decoded.replace("\\", "/").split("/") if p]
    if not parts or any(p in (".", "..") for p in parts):
        return None
    return Path(*parts)


class ConnectorState:
    def __init__(
        self,
        library_dir: Path,
        http_port: int = 8765,
        extra_steam_roots: Optional[list[Path]] = None,
        include_default_steam_roots: bool = True,
    ) -> None:
        self.library_dir = library_dir.resolve()
        self.library_dir.mkdir(parents=True, exist_ok=True)
        (self.library_dir / "steamapps" / "common").mkdir(parents=True, exist_ok=True)
        self.http_port = http_port
        self.extra_steam_roots = extra_steam_roots
        self.include_default_steam_roots = include_default_steam_roots
        self.downloads = DownloadManager(self.library_dir)
        self.host_name = socket.gethostname() or "DroidDeck-Host"
        self.platform_name = platform.system()

    def games(self) -> list[DiscoveredGame]:
        return discover_all_games(
            connector_library_dir=self.library_dir,
            extra_steam_roots=self.extra_steam_roots,
            include_default_steam_roots=self.include_default_steam_roots,
        )

    def find_game(self, app_id: int) -> Optional[DiscoveredGame]:
        for g in self.games():
            if g.appID == app_id:
                return g
        return None

    def saves_dir(self, app_id: int) -> Path:
        d = self.library_dir / "DroidDeckSaves" / str(app_id)
        d.mkdir(parents=True, exist_ok=True)
        return d

    def health_payload(self) -> dict[str, Any]:
        games = self.games()
        steam_dirs = discover_steam_library_folders(
            extra_steam_roots=self.extra_steam_roots,
            include_default_steam_roots=self.include_default_steam_roots,
        )
        return {
            "service": "droiddeck-connector",
            "version": __version__,
            "hostName": self.host_name,
            "platform": self.platform_name,
            "httpPort": self.http_port,
            "lanIP": get_lan_ip(),
            "libraryDir": str(self.library_dir),
            "steamLibraryCount": len(steam_dirs),
            "gameCount": len(games),
            "capabilities": {
                "zstd": has_zstd_support(),
                "fastAes": HAS_FAST_AES,
                "purePythonAesFallback": True,
                "rangeStreaming": True,
                "saveSync": True,
                "httpKeepAlive": True,
            },
        }


class ConnectorRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = f"DroidDeckConnector/{__version__}"

    @property
    def state(self) -> ConnectorState:
        return self.server.connector_state  # type: ignore[attr-defined]

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return

    def _send_json(self, code: int, obj: Any) -> None:
        raw = json.dumps(obj, indent=2).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _send_html(self, html: str) -> None:
        raw = html.encode("utf-8")
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/":
            self._handle_dashboard()
            return
        if path == "/api/v1/health":
            self._send_json(HTTPStatus.OK, self.state.health_payload())
            return
        if path == "/api/v1/games":
            games = [g.to_api_dict() for g in self.state.games()]
            self._send_json(HTTPStatus.OK, {"games": games})
            return
        if path == "/api/v1/jobs":
            self._send_json(HTTPStatus.OK, {"jobs": [j.to_dict() for j in self.state.downloads.list_jobs()]})
            return

        parts = [p for p in path.split("/") if p]
        if len(parts) == 4 and parts[:3] == ["api", "v1", "jobs"]:
            try:
                app_id = int(parts[3])
            except ValueError:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid appID"})
                return
            job = self.state.downloads.get_job(app_id)
            if not job:
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "No job for appID"})
                return
            self._send_json(HTTPStatus.OK, job.to_dict())
            return

        if len(parts) >= 4 and parts[:3] == ["api", "v1", "games"]:
            try:
                app_id = int(parts[3])
            except ValueError:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid appID"})
                return
            game = self.state.find_game(app_id)
            if not game:
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "Game not found on host"})
                return
            if len(parts) == 5 and parts[4] == "manifest":
                self._handle_manifest(game)
                return
            if len(parts) >= 6 and parts[4] == "files":
                rel = _safe_relpath("/".join(parts[5:]))
                if not rel:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid file path"})
                    return
                self._serve_file((Path(game.installPath) / rel).resolve(), Path(game.installPath).resolve())
                return
            if len(parts) >= 6 and parts[4] == "saves":
                rel = _safe_relpath("/".join(parts[5:]))
                if not rel:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid save path"})
                    return
                saves_root = self.state.saves_dir(app_id).resolve()
                self._serve_file((saves_root / rel).resolve(), saves_root)
                return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})

    def do_POST(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(length) if length > 0 else b""

        if path == "/api/v1/install":
            try:
                payload = json.loads(body.decode("utf-8"))
                job = self.state.downloads.start_install(payload)
                self._send_json(HTTPStatus.ACCEPTED, job.to_dict())
            except Exception as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return

        parts = [p for p in path.split("/") if p]
        if len(parts) >= 6 and parts[:3] == ["api", "v1", "games"] and parts[4] == "saves":
            try:
                app_id = int(parts[3])
            except ValueError:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid appID"})
                return
            rel = _safe_relpath("/".join(parts[5:]))
            if not rel:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid save path"})
                return
            saves_root = self.state.saves_dir(app_id).resolve()
            target = (saves_root / rel).resolve()
            if not str(target).startswith(str(saves_root)):
                self._send_json(HTTPStatus.FORBIDDEN, {"error": "Forbidden path"})
                return
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(body)
            self._send_json(HTTPStatus.OK, {"saved": str(rel).replace("\\", "/"), "bytes": len(body)})
            return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})

    def do_DELETE(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        parts = [p for p in parsed.path.split("/") if p]
        if len(parts) == 4 and parts[:3] == ["api", "v1", "games"]:
            try:
                app_id = int(parts[3])
            except ValueError:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid appID"})
                return
            game = self.state.find_game(app_id)
            if not game:
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "Game not found on host"})
                return
            if game.source != "connector_library":
                self._send_json(
                    HTTPStatus.FORBIDDEN,
                    {"error": "Refusing to delete games from your desktop Steam library. Uninstall them via Steam instead."},
                )
                return
            allowed_common = (self.state.library_dir / "steamapps" / "common").resolve()
            target = Path(game.installPath).resolve()
            if not str(target).startswith(str(allowed_common) + os.sep):
                self._send_json(HTTPStatus.FORBIDDEN, {"error": "Refusing to delete path outside Connector library"})
                return
            if target.is_dir():
                shutil.rmtree(target)
            acf = self.state.library_dir / "steamapps" / f"appmanifest_{app_id}.acf"
            if acf.is_file():
                acf.unlink()
            self._send_json(HTTPStatus.OK, {"uninstalled": app_id, "name": game.name})
            return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})

    def _handle_manifest(self, game: DiscoveredGame) -> None:
        game_root = Path(game.installPath).resolve()
        files: list[dict[str, Any]] = []
        for root, dirs, names in os.walk(game_root):
            dirs[:] = sorted(d for d in dirs if d != ".droiddeck_saves")
            for fname in sorted(names):
                if fname == ".droiddeck_app.json":
                    continue
                p = Path(root) / fname
                try:
                    st = p.stat()
                except OSError:
                    continue
                rel = str(p.relative_to(game_root)).replace("\\", "/")
                files.append({
                    "path": rel,
                    "size": st.st_size,
                    "mtime": int(st.st_mtime),
                })

        saves: list[dict[str, Any]] = []
        saves_root = self.state.saves_dir(game.appID)
        for root, _, names in os.walk(saves_root):
            for fname in sorted(names):
                p = Path(root) / fname
                try:
                    st = p.stat()
                except OSError:
                    continue
                rel = str(p.relative_to(saves_root)).replace("\\", "/")
                saves.append({
                    "path": rel,
                    "size": st.st_size,
                    "mtime": int(st.st_mtime),
                })

        self._send_json(HTTPStatus.OK, {
            "game": game.to_api_dict(),
            "files": files,
            "saves": saves,
        })

    def _serve_file(self, target: Path, allowed_root: Path) -> None:
        if not str(target).startswith(str(allowed_root)) or not target.is_file():
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "File not found"})
            return

        file_size = target.stat().st_size
        range_hdr = self.headers.get("Range")
        start = 0
        end = file_size - 1
        status = HTTPStatus.OK

        if range_hdr and range_hdr.startswith("bytes="):
            spec = range_hdr[len("bytes="):].split(",")[0].strip()
            if "-" in spec:
                s_part, e_part = spec.split("-", 1)
                if s_part:
                    start = max(0, int(s_part))
                    end = int(e_part) if e_part else file_size - 1
                elif e_part:
                    suffix = int(e_part)
                    start = max(0, file_size - suffix)
                    end = file_size - 1
                end = min(end, file_size - 1)
                if start > end or start >= file_size:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{file_size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                status = HTTPStatus.PARTIAL_CONTENT

        to_send = max(0, end - start + 1) if file_size > 0 else 0
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(to_send))
        if status == HTTPStatus.PARTIAL_CONTENT:
            self.send_header("Content-Range", f"bytes {start}-{end}/{file_size}")
        self.end_headers()

        if to_send == 0:
            return
        with open(target, "rb") as fp:
            fp.seek(start)
            remaining = to_send
            while remaining > 0:
                chunk = fp.read(min(262_144, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)

    def _handle_dashboard(self) -> None:
        health = self.state.health_payload()
        games = self.state.games()
        jobs = self.state.downloads.list_jobs()
        rows = "".join(
            f"<tr><td>{g.appID}</td><td>{g.name}</td><td>{g.source}</td>"
            f"<td>{g.executableRelativePath or '—'}</td>"
            f"<td>{g.totalBytes / (1024 * 1024):.1f} MB</td></tr>"
            for g in games
        ) or "<tr><td colspan='5'>No games found yet. Install via Steam or DroidDeck Apple TV.</td></tr>"
        job_rows = "".join(
            f"<li>App {j.appID} ({j.name}): {j.state} — {j.phase}</li>" for j in jobs
        ) or "<li>No active downloads</li>"
        html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>DroidDeck Connector</title>
<style>
body {{ font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; background:#0b0e14; color:#e6edf3; margin:40px; }}
.card {{ background:#141a24; border:1px solid #263244; border-radius:12px; padding:20px; margin-bottom:20px; }}
table {{ width:100%; border-collapse:collapse; }}
th, td {{ text-align:left; padding:10px; border-bottom:1px solid #263244; }}
code {{ background:#1f2937; padding:3px 7px; border-radius:6px; }}
</style></head><body>
<h1>DroidDeck Connector</h1>
<div class="card">
  <p><b>Host:</b> {health['hostName']} ({health['platform']})</p>
  <p><b>Apple TV Connect Address:</b> <code>http://{health['lanIP']}:{health['httpPort']}</code></p>
  <p><b>Connector Library:</b> <code>{health['libraryDir']}</code></p>
  <p><b>Steam Libraries Found:</b> {health['steamLibraryCount']} | <b>Playable Games:</b> {health['gameCount']}</p>
</div>
<div class="card"><h2>Playable Games</h2>
<table><thead><tr><th>AppID</th><th>Title</th><th>Source</th><th>Executable</th><th>Size</th></tr></thead>
<tbody>{rows}</tbody></table></div>
<div class="card"><h2>Download Jobs</h2><ul>{job_rows}</ul></div>
</body></html>"""
        self._send_html(html)


class UDPDiscoveryResponder(threading.Thread):
    def __init__(self, state: ConnectorState, discovery_port: int = DISCOVERY_PORT) -> None:
        super().__init__(daemon=True)
        self.state = state
        self.discovery_port = discovery_port
        self._stop = threading.Event()
        self._sock: Optional[socket.socket] = None

    def run(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("", self.discovery_port))
        except OSError:
            sock.close()
            return
        sock.settimeout(0.5)
        self._sock = sock
        while not self._stop.is_set():
            try:
                data, addr = sock.recvfrom(1024)
            except socket.timeout:
                continue
            except OSError:
                break
            if data.strip() == DISCOVERY_MAGIC:
                payload = json.dumps({
                    "service": "droiddeck-connector",
                    "version": __version__,
                    "hostName": self.state.host_name,
                    "platform": self.state.platform_name,
                    "httpPort": self.state.http_port,
                    "gameCount": len(self.state.games()),
                }).encode("utf-8")
                try:
                    sock.sendto(payload, addr)
                except OSError:
                    pass

    def stop(self) -> None:
        self._stop.set()
        if self._sock:
            try:
                self._sock.close()
            except OSError:
                pass


class ConnectorServer:
    def __init__(
        self,
        host: str = "0.0.0.0",
        port: int = 8765,
        discovery_port: int = DISCOVERY_PORT,
        library_dir: Optional[Path] = None,
        extra_steam_roots: Optional[list[Path]] = None,
        include_default_steam_roots: bool = True,
    ) -> None:
        lib = library_dir or default_connector_library_dir()
        self.httpd = ThreadingHTTPServer((host, port), ConnectorRequestHandler)
        self.httpd.daemon_threads = True
        actual_port = self.httpd.server_address[1]
        self.state = ConnectorState(
            library_dir=lib,
            http_port=actual_port,
            extra_steam_roots=extra_steam_roots,
            include_default_steam_roots=include_default_steam_roots,
        )
        self.httpd.connector_state = self.state  # type: ignore[attr-defined]
        self.discovery = UDPDiscoveryResponder(self.state, discovery_port=discovery_port)

    @property
    def port(self) -> int:
        return self.httpd.server_address[1]

    def start_background(self) -> None:
        self.discovery.start()
        t = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        t.start()

    def serve_forever(self) -> None:
        self.discovery.start()
        try:
            self.httpd.serve_forever()
        finally:
            self.stop()

    def stop(self) -> None:
        self.discovery.stop()
        self.httpd.shutdown()
        self.httpd.server_close()
