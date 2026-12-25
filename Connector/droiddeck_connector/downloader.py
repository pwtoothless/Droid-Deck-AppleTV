"""High-throughput parallel SteamPipe depot downloader driven by DroidDeck Apple TV."""

from __future__ import annotations

import base64
import http.client
import json
import os
import ssl
import threading
import urllib.parse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Any, Callable, Optional

from .crypto_and_chunks import (
    decompress_steam_chunk,
    decrypt_steam_blob,
    parse_content_manifest,
    steam_adler32,
)


@dataclass
class DownloadJobStatus:
    appID: int
    name: str
    phase: str
    state: str  # "queued", "downloading", "complete", "failed"
    downloadedBytes: int = 0
    totalBytes: int = 0
    isComplete: bool = False
    errorMessage: Optional[str] = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


class _KeepAliveHTTPPool:
    """Thread-local HTTP/HTTPS keep-alive connection cache for SteamPipe CDNs."""

    def __init__(self, timeout: float = 30.0) -> None:
        self.timeout = timeout
        self._local = threading.local()
        self._ssl_ctx = ssl.create_default_context()

    def _get_conn(self, scheme: str, netloc: str) -> http.client.HTTPConnection:
        conns: dict[tuple[str, str], http.client.HTTPConnection] = getattr(self._local, "conns", None)
        if conns is None:
            conns = {}
            self._local.conns = conns
        key = (scheme, netloc)
        conn = conns.get(key)
        if conn is None:
            if scheme == "https":
                conn = http.client.HTTPSConnection(netloc, timeout=self.timeout, context=self._ssl_ctx)
            else:
                conn = http.client.HTTPConnection(netloc, timeout=self.timeout)
            conns[key] = conn
        return conn

    def _drop_conn(self, scheme: str, netloc: str) -> None:
        conns = getattr(self._local, "conns", None)
        if conns:
            conn = conns.pop((scheme, netloc), None)
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass

    def fetch_bytes(self, url: str) -> bytes:
        parsed = urllib.parse.urlsplit(url)
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        headers = {"User-Agent": "DroidDeckConnector/0.1", "Connection": "keep-alive"}

        for attempt in range(2):
            conn = self._get_conn(parsed.scheme, parsed.netloc)
            try:
                conn.request("GET", path, headers=headers)
                resp = conn.getresponse()
                data = resp.read()
                if 200 <= resp.status < 300:
                    return data
                if resp.status in (301, 302, 307, 308):
                    loc = resp.getheader("Location")
                    if loc:
                        return self.fetch_bytes(urllib.parse.urljoin(url, loc))
                raise RuntimeError(f"HTTP {resp.status} for {url}")
            except (http.client.HTTPException, OSError, ssl.SSLError):
                self._drop_conn(parsed.scheme, parsed.netloc)
                if attempt == 1:
                    raise
        raise RuntimeError(f"Failed to fetch {url}")


class DownloadManager:
    """Executes parallel SteamPipe depot downloads onto the host disk."""

    def __init__(
        self,
        library_dir: Path,
        fetch_fn: Optional[Callable[[str], bytes]] = None,
        max_workers: int = 16,
    ) -> None:
        self.library_dir = library_dir.resolve()
        self._pool = _KeepAliveHTTPPool()
        self.fetch_fn = fetch_fn or self._pool.fetch_bytes
        self.max_workers = max(1, max_workers)
        self._lock = threading.Lock()
        self._jobs: dict[int, DownloadJobStatus] = {}

    def get_job(self, app_id: int) -> Optional[DownloadJobStatus]:
        with self._lock:
            return self._jobs.get(app_id)

    def list_jobs(self) -> list[DownloadJobStatus]:
        with self._lock:
            return list(self._jobs.values())

    def start_install(self, payload: dict[str, Any]) -> DownloadJobStatus:
        app_id = int(payload["appID"])
        name = str(payload.get("name") or f"App {app_id}")
        install_dir = str(payload.get("installDir") or name).strip("/\\")
        if not install_dir or ".." in install_dir:
            raise ValueError("Invalid installDir")

        with self._lock:
            existing = self._jobs.get(app_id)
            if existing and existing.state in ("queued", "downloading"):
                return existing
            status = DownloadJobStatus(
                appID=app_id,
                name=name,
                phase=f"Queued {name} download on host...",
                state="queued",
            )
            self._jobs[app_id] = status

        t = threading.Thread(target=self._run_job, args=(payload,), daemon=True)
        t.start()
        return status

    def _update_job(self, app_id: int, **kwargs: Any) -> None:
        with self._lock:
            job = self._jobs.get(app_id)
            if not job:
                return
            for k, v in kwargs.items():
                setattr(job, k, v)

    def _run_job(self, payload: dict[str, Any]) -> None:
        app_id = int(payload["appID"])
        name = str(payload.get("name") or f"App {app_id}")
        install_dir = str(payload.get("installDir") or name).strip("/\\")
        executable = payload.get("executable")
        build_id = str(payload.get("buildID") or "0")
        cdn_servers = [s.rstrip("/") for s in payload.get("cdnServers", []) if isinstance(s, str) and s]
        depots = payload.get("depots", [])

        try:
            if not cdn_servers:
                raise ValueError("No SteamPipe CDN servers provided")
            if not depots:
                raise ValueError("No depots provided in install request")

            steamapps_dir = self.library_dir / "steamapps"
            target_dir = (steamapps_dir / "common" / install_dir).resolve()
            if not str(target_dir).startswith(str((steamapps_dir / "common").resolve())):
                raise ValueError("Unsafe installDir path")
            target_dir.mkdir(parents=True, exist_ok=True)

            parsed_depots = []
            total_bytes = 0
            for depot in depots:
                depot_id = int(depot["depotID"])
                manifest_id = int(depot["manifestID"])
                req_code = int(depot.get("manifestRequestCode") or 0)
                depot_key = base64.b64decode(depot["depotKeyBase64"])
                self._update_job(
                    app_id,
                    state="downloading",
                    phase=f"Downloading manifest for depot {depot_id}...",
                )
                req_suffix = "" if req_code == 0 else f"/{req_code}"
                raw_manifest: Optional[bytes] = None
                for cdn in cdn_servers[:4]:
                    url = f"{cdn}/depot/{depot_id}/manifest/{manifest_id}/5{req_suffix}"
                    try:
                        data = self.fetch_fn(url)
                        if data:
                            raw_manifest = data
                            break
                    except Exception:
                        continue
                if raw_manifest is None:
                    raise RuntimeError(f"Failed to download manifest for depot {depot_id}")
                manifest = parse_content_manifest(raw_manifest, depot_key)
                total_bytes += sum(0 if f.is_directory else f.size for f in manifest.files)
                parsed_depots.append((depot_id, depot_key, manifest))

            self._update_job(app_id, totalBytes=total_bytes)

            # Prepare directories and pre-allocated files before parallel chunk streaming.
            file_locks: dict[Path, threading.Lock] = {}
            tasks: list[tuple[int, bytes, str, Path, Any, int]] = []
            num_cdns = len(cdn_servers)

            for depot_id, depot_key, manifest in parsed_depots:
                for entry in manifest.files:
                    rel_path = entry.filename.strip("/\\")
                    if not rel_path or ".." in rel_path.split("/"):
                        continue
                    dest = (target_dir / rel_path).resolve()
                    if not str(dest).startswith(str(target_dir)):
                        continue
                    if entry.is_directory:
                        dest.mkdir(parents=True, exist_ok=True)
                        continue
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    with open(dest, "wb") as fp:
                        if entry.size > 0:
                            fp.truncate(entry.size)
                    file_locks[dest] = threading.Lock()
                    for idx, chunk in enumerate(entry.chunks):
                        tasks.append((depot_id, depot_key, rel_path, dest, chunk, idx))

            progress_lock = threading.Lock()
            downloaded_bytes = 0

            def process_chunk(item: tuple[int, bytes, str, Path, Any, int]) -> tuple[str, int]:
                depot_id, depot_key, rel_path, dest, chunk, idx = item
                enc_chunk: Optional[bytes] = None
                for attempt in range(min(4, num_cdns)):
                    cdn = cdn_servers[(idx + attempt) % num_cdns]
                    chunk_url = f"{cdn}/depot/{depot_id}/chunk/{chunk.sha_hex}"
                    try:
                        data = self.fetch_fn(chunk_url)
                        if data:
                            enc_chunk = data
                            break
                    except Exception:
                        continue
                if enc_chunk is None:
                    raise RuntimeError(f"Failed to fetch chunk {chunk.sha_hex} for {rel_path}")
                decrypted = decrypt_steam_blob(enc_chunk, depot_key)
                plain = decompress_steam_chunk(decrypted, chunk.original_size)
                if steam_adler32(plain) != chunk.crc32:
                    raise RuntimeError(f"Checksum mismatch for {rel_path}")
                with file_locks[dest]:
                    with open(dest, "r+b") as fp:
                        fp.seek(chunk.offset)
                        fp.write(plain)
                return rel_path, len(plain)

            if tasks:
                workers = min(self.max_workers, len(tasks))
                with ThreadPoolExecutor(max_workers=workers) as ex:
                    futures = [ex.submit(process_chunk, t) for t in tasks]
                    for fut in as_completed(futures):
                        rel_path, count = fut.result()
                        with progress_lock:
                            downloaded_bytes += count
                            cur = downloaded_bytes
                        self._update_job(
                            app_id,
                            phase=f"Downloading {rel_path}",
                            downloadedBytes=cur,
                            totalBytes=total_bytes,
                        )

            meta = {
                "appID": app_id,
                "name": name,
                "installDir": install_dir,
                "executableRelativePath": executable,
                "buildID": build_id,
                "source": "connector_library",
            }
            (target_dir / ".droiddeck_app.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")

            acf_text = (
                '"AppState"\n'
                '{\n'
                f'\t"appid"\t\t"{app_id}"\n'
                '\t"Universe"\t\t"1"\n'
                f'\t"name"\t\t"{name}"\n'
                '\t"StateFlags"\t\t"4"\n'
                f'\t"installdir"\t\t"{install_dir}"\n'
                f'\t"buildid"\t\t"{build_id}"\n'
                '}\n'
            )
            (steamapps_dir / f"appmanifest_{app_id}.acf").write_text(acf_text, encoding="utf-8")

            self._update_job(
                app_id,
                state="complete",
                phase=f"Installed {name} on host",
                downloadedBytes=total_bytes,
                totalBytes=total_bytes,
                isComplete=True,
                errorMessage=None,
            )
        except Exception as exc:
            self._update_job(
                app_id,
                state="failed",
                phase="Install Failed",
                isComplete=False,
                errorMessage=str(exc),
            )
